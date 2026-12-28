import CryptoKit
import Foundation

public enum FriendStoreError: Error { case notInitialized, incompleteState, alreadyExists, notLoaded, conflict, invalidKey, invalidStorage, readback }
public protocol FriendStateKeyStorage: AnyObject {
    func read() throws -> SymmetricKey?
    func createIfAbsent(_ key: SymmetricKey) throws
}
public protocol FriendStateBlobStorage: AnyObject {
    func read() throws -> Data?
    // Exact baseline check for a single cooperating writer, not cross-process CAS.
    func commit(new: Data, expected: Data?) throws
}

public final class FriendStateRepository {
    private let keys: FriendStateKeyStorage
    private let blobs: FriendStateBlobStorage
    private let node: String
    private let fingerprint: String
    private let lock = NSLock()
    private var loadedKey: SymmetricKey?
    private var baseline: Data?
    // A cancelled and re-created record can be byte-for-byte identical.
    private var revision = UUID()
    private var published: FriendState? { didSet { revision = UUID() } }
    public var state: FriendState? { lock.lock(); defer { lock.unlock() }; return published }

    public init(keys: FriendStateKeyStorage, blobs: FriendStateBlobStorage, localNodeId: String, ownFingerprint: String) {
        self.keys = keys; self.blobs = blobs; node = localNodeId; fingerprint = ownFingerprint
    }
    private func invalidate() { loadedKey = nil; baseline = nil; published = nil }

    @discardableResult
    public func load() throws -> FriendState {
        lock.lock(); defer { lock.unlock() }
        invalidate()
        let key = try keys.read(), blob = try blobs.read()
        guard key != nil || blob != nil else { throw FriendStoreError.notInitialized }
        guard let key, let blob else { throw FriendStoreError.incompleteState }
        guard key.bitCount == 256 else { throw FriendStoreError.invalidKey }
        let state = try EncryptedFriendState.open(blob, key: key, localNodeId: node, ownFingerprint: fingerprint)
        loadedKey = key; baseline = blob; published = state
        return state
    }

    @discardableResult
    public func initializeNew() throws -> FriendState {
        lock.lock(); defer { lock.unlock() }
        invalidate()
        do {
            guard try keys.read() == nil, try blobs.read() == nil else { throw FriendStoreError.alreadyExists }
            let key = SymmetricKey(size: .bits256), state = try FriendState()
            let blob = try EncryptedFriendState.seal(state, key: key, localNodeId: node, ownFingerprint: fingerprint)
            try keys.createIfAbsent(key)
            guard try keys.read() == key else { throw FriendStoreError.readback }
            try blobs.commit(new: blob, expected: nil)
            return try publishReadback(state, key: key, blob: blob)
        } catch { invalidate(); throw error }
    }

    @discardableResult
    public func save(_ state: FriendState, basedOn expectedState: FriendState) throws -> FriendState {
        lock.lock(); defer { lock.unlock() }
        return try saveLocked(state, basedOn: expectedState)
    }

    private func saveLocked(_ state: FriendState, basedOn expectedState: FriendState) throws -> FriendState {
        do {
            guard let key = loadedKey, let baseline, published != nil else { throw FriendStoreError.notLoaded }
            guard published == expectedState else { throw FriendStoreError.conflict }
            guard try keys.read() == key else { throw FriendStoreError.invalidKey }
            guard try blobs.read() == baseline else { throw FriendStoreError.conflict }
            let blob = try EncryptedFriendState.seal(state, key: key, localNodeId: node, ownFingerprint: fingerprint)
            try blobs.commit(new: blob, expected: baseline)
            return try publishReadback(state, key: key, blob: blob)
        } catch { invalidate(); throw error }
    }

    // Keep the pure transition, baseline check and verified publication under one lock.
    private func mutate(_ transition: (FriendState) throws -> FriendState.Transition) throws -> FriendState.Transition {
        lock.lock(); defer { lock.unlock() }
        guard let current = published else { throw FriendStoreError.notLoaded }
        return try commitTransition(transition(current), basedOn: current)
    }

    private func commitTransition(_ result: FriendState.Transition, basedOn current: FriendState) throws -> FriendState.Transition {
        guard result.outcome == .changed else { return result }
        let saved = try saveLocked(result.state, basedOn: current)
        return FriendState.Transition(state: saved, outcome: .changed)
    }

    private func updating(_ transform: (FriendState) throws -> FriendState) throws -> FriendState.Transition {
        try mutate { current in
            let next = try transform(current)
            return FriendState.Transition(state: next, outcome: next == current ? .ignored : .changed)
        }
    }

    public func setDiscoverable(_ value: Bool) throws -> FriendState.Transition {
        try updating { $0.settingDiscoverable(value) }
    }

    public func issueInvite(token: String = UUID().uuidString.lowercased(), now: Int64) throws -> FriendState.Transition {
        try updating { try $0.issuingInvite(token: token, now: now) }
    }

    /// Confirmation covers creating a new invitation and replacing any previous one.
    public func issueInviteCode(identity: LocalIdentity, alias: String, ownerConfirmed: Bool, now: Int64) throws -> String {
        guard ownerConfirmed else { throw ConsentError.unauthorized }
        lock.lock(); defer { lock.unlock() }
        let current = try checkedCurrent(identity: identity)
        let next = try current.issuingInvite(now: now)
        // Signing must not retire the old invitation on failure. Only release the
        // new code once the encrypted state has been committed and read back.
        let code = try FriendInviteCodec.make(identity: identity, token: next.inviteToken,
                                              alias: alias, createdAtMs: now)
        _ = try saveLocked(next, basedOn: current)
        return code
    }

    public func revokeInvite() throws -> FriendState.Transition {
        try updating { $0.revokingInvite() }
    }

    public func receive(_ verified: AuthenticatedPayload, nearby: Bool, now: Int64) throws -> FriendState.Transition {
        try mutate { try $0.receive(verified, nearby: nearby, now: now) }
    }

    public func request(peer: ConfirmedContact, peerAlias: String, peerDiscoverable: Bool, nearby: Bool,
                        inviteToken: String = "", requestId: String = UUID().uuidString.lowercased(), now: Int64) throws -> FriendState.Transition {
        try mutate { try $0.ownerRequest(peer: peer, localNodeId: node, peerAlias: peerAlias,
            peerDiscoverable: peerDiscoverable, nearby: nearby, inviteToken: inviteToken, requestId: requestId, now: now) }
    }

    /// Record a local request only. An invitation is not a nearby observation or permission to send.
    public func requestFromInvite(_ code: String, prompt: FriendInviteRequestPrompt, ownerConfirmed: Bool,
                                  identity: LocalIdentity, contacts: any ContactPinStorage,
                                  now: Int64) throws -> FriendState.Transition {
        try prompt.consume(code, identity: identity, ownerConfirmed: ownerConfirmed, now: now)
        let pins = try ContactPins.load(from: contacts)
        let invitation = try FriendInviteCodec.parse(code, localNodeId: node, pins: pins, now: now)
        guard let peer = pins.contacts.first(where: { $0.nodeId == invitation.originNodeId }),
              peer.fingerprint == prompt.preview.fingerprint else { throw MeshProtocolError.untrustedPeer }

        lock.lock(); defer { lock.unlock() }
        let current = try checkedCurrent(identity: identity)
        // An existing incoming request has its own acceptance flow and expiry.
        if current.records.contains(where: { $0.nodeId == peer.nodeId && $0.incomingId != nil }) {
            return FriendState.Transition(state: current, outcome: .rejected)
        }
        let result = try current.ownerRequest(peer: peer, localNodeId: node, peerAlias: invitation.alias,
            peerDiscoverable: false, nearby: false, inviteToken: invitation.frameId, now: now)
        return try commitTransition(result, basedOn: current)
    }

    /// Cancel only the displayed local intent. This neither blocks the contact nor sends a withdrawal.
    public func cancelLocalRequest(_ expected: FriendRecord, identity: LocalIdentity,
                                   ownerConfirmed: Bool) throws -> FriendState.Transition {
        guard ownerConfirmed else { throw ConsentError.unauthorized }
        lock.lock(); defer { lock.unlock() }
        let current = try checkedCurrent(identity: identity)
        return try commitTransition(current.ownerCancelLocalRequest(expected), basedOn: current)
    }

    // The screen can be stale even when the node and fingerprint still match.
    private func mutateDisplayedRecord(_ expected: FriendRecord, identity: LocalIdentity,
                                       _ transition: (FriendState) throws -> FriendState.Transition) throws -> FriendState.Transition {
        lock.lock(); defer { lock.unlock() }
        let current = try checkedCurrent(identity: identity)
        guard !expected.blocked, current.records.contains(expected) else {
            return FriendState.Transition(state: current, outcome: .rejected)
        }
        return try commitTransition(transition(current), basedOn: current)
    }

    public func accept(_ expected: FriendRecord, identity: LocalIdentity, contacts: any ContactPinStorage,
                       ownerConfirmed: Bool, now: Int64) throws -> FriendState.Transition {
        guard ownerConfirmed else { throw ConsentError.unauthorized }
        // Read external contact storage before taking the state lock; then recheck the full record.
        let pins = try ContactPins.load(from: contacts)
        guard let peer = pins.contacts.first(where: {
            $0.nodeId == expected.nodeId && $0.fingerprint == expected.fingerprint
        }) else { throw MeshProtocolError.untrustedPeer }
        return try mutateDisplayedRecord(expected, identity: identity) { current in
            try current.ownerAccept(peer: peer, now: now)
        }
    }

    public func block(_ expected: FriendRecord, identity: LocalIdentity,
                      ownerConfirmed: Bool) throws -> FriendState.Transition {
        guard ownerConfirmed else { throw ConsentError.unauthorized }
        return try mutateDisplayedRecord(expected, identity: identity) { $0.ownerBlock(expected.nodeId) }
    }

    // Low-level transitions are not confirmation entry points for the app.
    func accept(peer: ConfirmedContact, now: Int64) throws -> FriendState.Transition {
        try mutate { try $0.ownerAccept(peer: peer, now: now) }
    }

    func block(_ nodeId: String) throws -> FriendState.Transition {
        try mutate { $0.ownerBlock(nodeId) }
    }

    /// Read the live link each time, not a captured gate. Preparation does not authorize transmission.
    public func prepareFriendship(_ action: FriendPacket.Action, expected: FriendRecord, identity: LocalIdentity,
                                  candidate: ContactConfirmationGate.Candidate, contacts: any ContactPinStorage,
                                  ownAlias: String, ownAvatarData: String = "", now: () -> Int64,
                                  activeGate: () -> ContactConfirmationGate?) throws -> PreparedFriendshipPacket {
        guard candidate.nodeId == expected.nodeId, candidate.fingerprint == expected.fingerprint else {
            throw ConsentError.unauthorized
        }
        func greeting(at time: Int64) throws -> HelloPacket {
            guard let gate = activeGate() else { throw ContactPinError.staleConfirmation }
            return try gate.friendshipHello(for: candidate, nowMs: time)
        }
        // Never invoke the scanner or contact storage while holding the repository lock.
        _ = try greeting(at: now())
        let pins = try ContactPins.load(from: contacts)
        let timestamp = now()
        let recipient = try greeting(at: timestamp)
        let packet = try prepareLocked(action, expected: expected, identity: identity, recipient: recipient,
            candidate: candidate, pins: pins, ownAlias: ownAlias, ownAvatarData: ownAvatarData, now: timestamp)
        _ = try greeting(at: now())
        guard state?.records.contains(expected) == true else { throw ConsentError.unauthorized }
        return packet
    }

    private func prepareLocked(_ action: FriendPacket.Action, expected: FriendRecord, identity: LocalIdentity,
                               recipient: HelloPacket, candidate: ContactConfirmationGate.Candidate,
                               pins: ContactBook, ownAlias: String,
                               ownAvatarData: String, now: Int64) throws -> PreparedFriendshipPacket {
        lock.lock(); defer { lock.unlock() }
        let current = try checkedCurrent(identity: identity)
        guard expected.nodeId == recipient.originNodeId, current.records.contains(expected) else {
            throw ConsentError.unauthorized
        }
        return try PreparedFriendshipPacket.make(action, state: current, identity: identity, recipient: recipient,
            candidate: candidate, pins: pins, ownAlias: ownAlias, ownAvatarData: ownAvatarData, now: now)
    }

    /// Begin a single attempt. The queue retains neither the owner's identity nor the displayed record.
    public func prepareFriendshipTransfer(_ action: FriendPacket.Action, expected: FriendRecord, identity: LocalIdentity,
                                          candidate: ContactConfirmationGate.Candidate, contacts: any ContactPinStorage,
                                          ownAlias: String, ownAvatarData: String = "", frameKey: UInt32,
                                          maximumWriteLength: Int, now: () -> Int64,
                                          activeGate: () -> ContactConfirmationGate?) throws -> FriendshipWriteQueue {
        let version = currentRevision()
        let packet = try prepareFriendship(action, expected: expected, identity: identity, candidate: candidate,
            contacts: contacts, ownAlias: ownAlias, ownAvatarData: ownAvatarData, now: now, activeGate: activeGate)
        guard currentRevision() == version else { throw ConsentError.unauthorized }
        let updatedAt = expected.updatedAtMs
        return try FriendshipWriteQueue(packet: packet, frameKey: frameKey, maximumWriteLength: maximumWriteLength,
            now: ProcessInfo.processInfo.systemUptime) { [weak self] clock, active in
                guard let self else { throw FriendStoreError.notLoaded }
                // External calls can cancel a request, change pins or disconnect. Keep them outside the lock.
                let pins = try ContactPins.load(from: contacts)
                try self.checkStorage(version: version)
                let timestamp = clock()
                guard let gate = active() else { throw ContactPinError.staleConfirmation }
                let hello = try gate.friendshipHello(for: candidate, nowMs: timestamp)
                try PreparedFriendshipPacket.checkRecipient(hello, candidate: candidate, pins: pins)
                try PreparedFriendshipPacket.checkAge(updatedAt, now: timestamp)
                guard self.currentRevision() == version else { throw ConsentError.unauthorized }
                return candidate
            }
    }

    private func currentRevision() -> UUID {
        lock.lock(); defer { lock.unlock() }
        return revision
    }

    private func checkStorage(version: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        guard version == revision else { throw ConsentError.unauthorized }
        _ = try checkedStorage()
    }

    private func checkedCurrent(identity: LocalIdentity) throws -> FriendState {
        guard published != nil else { throw FriendStoreError.notLoaded }
        guard identity.nodeId == node, identity.publicFingerprint == fingerprint else { throw ConsentError.unauthorized }
        return try checkedStorage()
    }

    private func checkedStorage() throws -> FriendState {
        guard let current = published, let key = loadedKey, let baseline else { throw FriendStoreError.notLoaded }
        // Caller holds lock; revalidation never creates or rewrites storage.
        do {
            guard try keys.read() == key else { throw FriendStoreError.invalidKey }
            guard try blobs.read() == baseline else { throw FriendStoreError.conflict }
        } catch { invalidate(); throw error }
        return current
    }

    // nearby is a trusted link observation, never a field decoded from the packet.
    public func receiveFriendship(_ packet: SecureMessagePacket, identity: LocalIdentity, pins: ContactBook,
                                  nearby: Bool, now: Int64) throws -> FriendState.Transition {
        lock.lock(); defer { lock.unlock() }
        let current = try checkedCurrent(identity: identity)
        var stringBytes = 0
        for value in [packet.type, packet.id, packet.originNodeId, packet.senderAlias, packet.senderEncryptionPublicKey,
                      packet.senderSigningPublicKey, packet.senderFingerprint, packet.targetNodeId, packet.relayNodeId,
                      packet.ephemeralPublicKey, packet.nonce, packet.ciphertext, packet.signature] {
            guard value.utf8.count <= MeshWire.maximumFrameBytes - stringBytes else { throw MeshProtocolError.invalidFrame }
            stringBytes += value.utf8.count
        }
        guard try JSONEncoder().encode(packet).count <= MeshWire.maximumFrameBytes else { throw MeshProtocolError.invalidFrame }
        let verified = try AuthenticatedPayload.open(packet, identity: identity, pins: pins)
        return try commitTransition(current.receive(verified, nearby: nearby, now: now), basedOn: current)
    }

    private func publishReadback(_ expected: FriendState, key: SymmetricKey, blob: Data) throws -> FriendState {
        guard try keys.read() == key, let saved = try blobs.read(), saved == blob else { throw FriendStoreError.readback }
        let state = try EncryptedFriendState.open(saved, key: key, localNodeId: node, ownFingerprint: fingerprint)
        guard state == expected else { throw FriendStoreError.readback }
        loadedKey = key; baseline = saved; published = state
        return state
    }
}

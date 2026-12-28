import Foundation

public struct PreparedFriendshipPacket: Equatable {
    public let action: FriendPacket.Action
    fileprivate let observation: ContactConfirmationGate.Candidate
    public var peerNodeId: String { observation.nodeId }
    public var peerFingerprint: String { observation.fingerprint }
    public let requestId: String
    public let frameId: String
    public let createdAtMs: Int64
    public let wireData: Data

    internal static func make(_ action: FriendPacket.Action, state: FriendState, identity: LocalIdentity,
                              recipient: HelloPacket, candidate: ContactConfirmationGate.Candidate,
                              pins: ContactBook, ownAlias: String,
                              ownAvatarData: String, now: Int64) throws -> Self {
        guard recipient.originNodeId != identity.nodeId,
              candidate.nodeId == recipient.originNodeId, candidate.fingerprint == recipient.fingerprint,
              let pin = pins.contacts.first(where: { $0.nodeId == recipient.originNodeId }),
              pin.fingerprint == recipient.fingerprint, pin.encryptionPublicKey == recipient.encryptionPublicKey,
              pin.signingPublicKey == recipient.signingPublicKey,
              let record = state.records.first(where: { $0.nodeId == pin.nodeId && $0.fingerprint == pin.fingerprint }),
              !record.blocked else { throw ConsentError.unauthorized }
        let age = now.subtractingReportingOverflow(record.updatedAtMs)
        guard now > 0, record.updatedAtMs > 0, !age.overflow,
              age.partialValue >= -300_000, age.partialValue <= FriendState.requestLifetimeMs else { throw ConsentError.expired }
        let requestId: String, token: String
        switch action {
        case .request:
            guard !record.accepted, let id = record.outgoingId else { throw ConsentError.unauthorized }
            requestId = id; token = record.outgoingInviteToken
        case .accept:
            guard record.accepted, let id = record.incomingId else { throw ConsentError.unauthorized }
            requestId = id; token = ""
        case .profile:
            throw ConsentError.unauthorized
        }
        let payload = try FriendPacket(action: action, requestId: requestId, alias: ownAlias,
                                       avatarData: ownAvatarData, inviteToken: token)
        let packet = try PacketCrypto.encrypt(JSONEncoder().encode(payload), identity: identity, recipient: recipient,
            trustedNodeId: pin.nodeId, trustedFingerprint: pin.fingerprint, createdAtMs: now)
        return Self(action: action, observation: candidate,
                    requestId: requestId, frameId: packet.id, createdAtMs: now,
                    wireData: try KnownPayload.shortGattData(packet))
    }
}

/// One attempt on the connection owner's serial queue. Supply a freshly validated
/// candidate (nil on lost consent or link). Completion is not a delivery receipt.
public final class FriendshipWriteQueue {
    public struct Write {
        fileprivate let attempt: UUID
        public let sequence: Int
        public let data: Data
    }

    private let attempt = UUID()
    private let observation: ContactConfirmationGate.Candidate
    private var frames: HelloWriteQueue

    public init(packet: PreparedFriendshipPacket, frameKey: UInt32, maximumWriteLength: Int,
                now: TimeInterval) throws {
        observation = packet.observation
        frames = try HelloWriteQueue(payload: packet.wireData, frameKey: frameKey,
                                     maximumWriteLength: maximumWriteLength)
        try frames.activate(now: now)
    }

    public var state: HelloWriteQueue.State { frames.state }
    public var deadline: TimeInterval? { frames.deadline }

    public func takeNext(current: ContactConfirmationGate.Candidate?, now: TimeInterval) throws -> Write? {
        guard current == observation else { cancel(); return nil }
        guard let frame = try frames.takeNext(now: now) else { return nil }
        return Write(attempt: attempt, sequence: frame.sequence, data: frame.data)
    }

    @discardableResult
    public func acknowledge(_ write: Write, current: ContactConfirmationGate.Candidate?,
                            succeeded: Bool, now: TimeInterval) throws -> Bool {
        guard current == observation else { cancel(); return false }
        guard write.attempt == attempt else { return false }
        return try frames.acknowledge(sequence: write.sequence, succeeded: succeeded, now: now)
    }

    @discardableResult
    public func expire(now: TimeInterval) -> Bool { frames.expire(now: now) }

    public func cancel() { frames.cancel() }
}

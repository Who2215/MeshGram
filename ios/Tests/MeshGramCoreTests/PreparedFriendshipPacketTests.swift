import CryptoKit
import Dispatch
import Foundation
import XCTest
@testable import MeshGramCore

final class PreparedFriendshipPacketTests: XCTestCase {
    private let now: Int64 = 1_800_000_000_000
    private let requestId = "wire-request-1234567890"
    private let alias = "private-own-profile"
    private struct Fixture {
        let owner: LocalIdentity, remote: LocalIdentity
        let keys: TestStateKeys, blobs: TestStateBlobs, repo: FriendStateRepository
        let hello: HelloPacket, pins: ContactBook
    }
    private func pin(_ identity: LocalIdentity) -> ConfirmedContact {
        ConfirmedContact(version: 1, nodeId: identity.nodeId,
            encryptionPublicKey: identity.encryptionKey.publicKey.derRepresentation.base64EncodedString(),
            signingPublicKey: identity.signingKey.publicKey.derRepresentation.base64EncodedString(),
            fingerprint: identity.publicFingerprint, confirmedAtMs: now)
    }
    private func fixture(intent: Bool = true, peerNode: String = "peer") throws -> Fixture {
        let owner = LocalIdentity(nodeId: "owner"), remote = LocalIdentity(nodeId: peerNode)
        let keys = TestStateKeys(), blobs = TestStateBlobs()
        let repo = FriendStateRepository(keys: keys, blobs: blobs, localNodeId: owner.nodeId, ownFingerprint: owner.publicFingerprint)
        try repo.initializeNew()
        if intent {
            _ = try repo.request(peer: pin(remote), peerAlias: "Peer", peerDiscoverable: false, nearby: false,
                inviteToken: "peer-invite", requestId: requestId, now: now)
        }
        return try Fixture(owner: owner, remote: remote, keys: keys, blobs: blobs, repo: repo,
                       hello: PacketCrypto.makeHello(identity: remote, createdAtMs: now), pins: ContactBook(contacts: [pin(remote)]))
    }
    private func displayed(_ f: Fixture) throws -> FriendRecord {
        if let record = f.repo.state?.records.first(where: { $0.nodeId == f.remote.nodeId }) { return record }
        // Supply a plausible stale snapshot even when the repository has no durable intent.
        return try FriendRecord(nodeId: f.remote.nodeId, fingerprint: f.remote.publicFingerprint,
            alias: "Peer", outgoingId: requestId, outgoingInviteToken: "peer-invite", updatedAtMs: now)
    }
    private final class TestLink {
        var gate: ContactConfirmationGate
        let candidate: ContactConfirmationGate.Candidate
        var connected = true
        var time: Int64
        init(_ f: Fixture, now: Int64, hello: HelloPacket? = nil, peer: UUID = UUID()) throws {
            var observed = ContactConfirmationGate()
            try observed.observe(hello ?? f.hello, peerId: peer, localNodeId: f.owner.nodeId, nowMs: now)
            gate = observed
            candidate = try XCTUnwrap(observed.candidate(for: peer))
            time = now
        }
        func active() -> ContactConfirmationGate? { connected ? gate : nil }
    }

    private func prepare(_ f: Fixture, action: FriendPacket.Action = .request, expected: FriendRecord? = nil,
                         contacts: RequestPins? = nil, link: TestLink? = nil,
                         avatar: String = "") throws -> PreparedFriendshipPacket {
        let current = try link ?? TestLink(f, now: now)
        return try f.repo.prepareFriendship(action, expected: expected ?? displayed(f), identity: f.owner,
            candidate: current.candidate, contacts: contacts ?? RequestPins(f), ownAlias: alias,
            ownAvatarData: avatar, now: { current.time }, activeGate: current.active)
    }
    private func decode(_ prepared: PreparedFriendshipPacket, _ f: Fixture) throws -> FriendPacket {
        try decode(prepared.wireData, f)
    }
    private func decode(_ data: Data, _ f: Fixture) throws -> FriendPacket {
        let packet = try JSONDecoder().decode(SecureMessagePacket.self, from: data)
        let clear = try PacketCrypto.decrypt(packet, identity: f.remote,
            trustedNodeId: f.owner.nodeId, trustedFingerprint: f.owner.publicFingerprint)
        return try JSONDecoder().decode(FriendPacket.self, from: clear)
    }
    private func incoming(_ f: Fixture) throws -> AuthenticatedPayload {
        let packet = try FriendPacket(action: .request, requestId: requestId, alias: "Peer", inviteToken: "local-invite")
        let encrypted = try PacketCrypto.encrypt(JSONEncoder().encode(packet), identity: f.remote,
            recipient: PacketCrypto.makeHello(identity: f.owner, createdAtMs: now),
            trustedNodeId: f.owner.nodeId, trustedFingerprint: f.owner.publicFingerprint, createdAtMs: now)
        return try AuthenticatedPayload.open(encrypted, identity: f.owner, pins: f.pins)
    }
    private final class RequestPins: ContactPinStorage {
        var records: [ConfirmedContact]
        var reads = 0
        var locked = false
        var onRead: (() throws -> Void)?
        init(_ f: Fixture) { records = f.pins.contacts }
        func read() throws -> [ConfirmedContact] {
            reads += 1
            if locked { throw TestStoreFailure.injected }
            try onRead?()
            return records
        }
        func add(_ contact: ConfirmedContact) throws -> ConfirmedContact {
            XCTFail("Заявка не должна менять подтверждённые ключи")
            throw TestStoreFailure.injected
        }
    }

    private func signedInvite(_ f: Fixture) throws -> (FriendStateRepository, String) {
        let issuer = FriendStateRepository(keys: TestStateKeys(), blobs: TestStateBlobs(),
            localNodeId: f.remote.nodeId, ownFingerprint: f.remote.publicFingerprint)
        try issuer.initializeNew()
        let code = try issuer.issueInviteCode(identity: f.remote, alias: "Участник", ownerConfirmed: true, now: now)
        return (issuer, code)
    }

    private func submit(_ f: Fixture, _ code: String, _ prompt: FriendInviteRequestPrompt, _ pins: RequestPins,
                        confirmed: Bool = true, at time: Int64? = nil) throws -> FriendState.Transition {
        try f.repo.requestFromInvite(code, prompt: prompt, ownerConfirmed: confirmed,
                                    identity: f.owner, contacts: pins, now: time ?? now)
    }

    func testInviteAndNearbyRequestsCannotLiftPersistedBlock() throws {
        let f = try fixture(peerNode: "blocked-peer")
        _ = try f.repo.setDiscoverable(true)
        let blocked = try f.repo.block(f.remote.nodeId).state
        XCTAssertEqual(blocked.records.first?.blocked, true)
        let contact = try XCTUnwrap(f.pins.contacts.first)
        let (_, code) = try signedInvite(f)
        let invitation = try FriendInviteCodec.parse(code, localNodeId: f.owner.nodeId, pins: f.pins, now: now)
        let writes = f.blobs.writes, ciphertext = f.blobs.value
        for nearby in [false, true] {
            let result = try f.repo.request(peer: contact, peerAlias: invitation.alias,
                peerDiscoverable: nearby, nearby: nearby, inviteToken: nearby ? "" : invitation.frameId, now: now + 1)
            XCTAssertEqual(result.outcome, .rejected)
            XCTAssertEqual(result.state, blocked)
            XCTAssertEqual(f.repo.state, blocked)
            XCTAssertEqual(f.blobs.writes, writes)
            XCTAssertEqual(f.blobs.value, ciphertext)
            XCTAssertThrowsError(try prepare(f, link: TestLink(f, now: now + 1)))
            XCTAssertEqual(try f.repo.load(), blocked)
        }
    }

    func testPinnedInvitationPreparesOnlyAPendingRequest() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let (issuer, code) = try signedInvite(f)
        let prompt = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        let pins = RequestPins(f)
        XCTAssertTrue(prompt.preview.matchesSavedKeys)
        XCTAssertEqual(prompt.preview.alias, "Участник")
        XCTAssertThrowsError(try prepare(f))
        let request = try submit(f, code, prompt, pins)
        XCTAssertEqual(request.outcome, .changed)
        let pending = try XCTUnwrap(request.state.records.first)
        let submittedId = try XCTUnwrap(pending.outgoingId)
        XCTAssertEqual(pending.alias, prompt.preview.alias)
        XCTAssertEqual(pending.nodeId, prompt.preview.nodeId)
        XCTAssertFalse(pending.accepted)
        XCTAssertThrowsError(try submit(f, code, prompt, pins))
        XCTAssertEqual(pins.reads, 1)
        XCTAssertEqual(try f.repo.load(), request.state)

        // Use the independently verified greeting for encryption, not the invitation as a nearby observation.
        let prepared = try prepare(f)
        XCTAssertEqual(issuer.state?.inviteToken, pending.outgoingInviteToken)
        let packet = try JSONDecoder().decode(SecureMessagePacket.self, from: prepared.wireData)
        let receipt = try issuer.receiveFriendship(packet, identity: f.remote,
            pins: ContactBook(contacts: [pin(f.owner)]), nearby: false, now: now)
        XCTAssertEqual(receipt.outcome, .changed)
        XCTAssertEqual(receipt.state.inviteToken, "")
        XCTAssertEqual(receipt.state.records.first?.incomingId, submittedId)
        XCTAssertEqual(receipt.state.records.first?.accepted, false)
        XCTAssertEqual(try issuer.load(), receipt.state)
    }

    func testInviteRequestRejectsReplacementWithIdenticalDisplayFields() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let (issuer, code) = try signedInvite(f)
        let other = try issuer.issueInviteCode(identity: f.remote, alias: "Участник", ownerConfirmed: true, now: now)
        let prompt = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        let pins = RequestPins(f)
        let replacement = try FriendInviteRequestPrompt(other, identity: f.owner, pins: f.pins, now: now)
        XCTAssertEqual(prompt.preview.expiresAtMs, replacement.preview.expiresAtMs)
        XCTAssertEqual(prompt.preview.fingerprint, replacement.preview.fingerprint)
        XCTAssertEqual(prompt.preview.alias, replacement.preview.alias)
        XCTAssertThrowsError(try submit(f, other, prompt, pins))
        XCTAssertThrowsError(try submit(f, code, prompt, pins))
        XCTAssertEqual(pins.reads, 0)
        XCTAssertEqual(f.blobs.writes, 1)
        XCTAssertEqual(try submit(f, other, replacement, pins).outcome, .changed)
    }

    func testInviteRequestCancelRefusalAndOwnerChangeConsumeDecision() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let (_, code) = try signedInvite(f)
        let pins = RequestPins(f)
        let cancelled = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        let copy = cancelled
        cancelled.cancel()
        XCTAssertThrowsError(try submit(f, code, copy, pins))
        let refused = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        XCTAssertThrowsError(try submit(f, code, refused, pins, confirmed: false))
        XCTAssertThrowsError(try submit(f, code, refused, pins))
        let other = LocalIdentity(nodeId: f.owner.nodeId)
        let foreign = try FriendInviteRequestPrompt(code, identity: other, pins: f.pins, now: now)
        XCTAssertThrowsError(try submit(f, code, foreign, pins))
        XCTAssertEqual(pins.reads, 0)
        XCTAssertEqual(f.blobs.writes, 1)
    }

    func testInviteRequestRequiresConfirmedKeysAtPreviewAndCommit() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let (_, code) = try signedInvite(f)
        XCTAssertThrowsError(try FriendInviteRequestPrompt(code, identity: f.owner, pins: ContactBook(), now: now))
        let pins = RequestPins(f)
        let changed = pin(LocalIdentity(nodeId: f.remote.nodeId))
        let cases: [([ConfirmedContact], Bool)] = [([], false), ([changed], false), (f.pins.contacts, true)]
        for (records, locked) in cases {
            let prompt = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
            pins.records = records
            pins.locked = locked
            XCTAssertThrowsError(try submit(f, code, prompt, pins))
            pins.records = f.pins.contacts
            pins.locked = false
            XCTAssertThrowsError(try submit(f, code, prompt, pins))
        }
        XCTAssertEqual(pins.reads, 3)
        XCTAssertEqual(f.blobs.writes, 1)
        XCTAssertEqual(f.repo.state?.records.count, 0)
    }

    func testInviteRequestExpiryIsExclusiveEvenForAnOpenPrompt() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let (_, code) = try signedInvite(f)
        let pins = RequestPins(f)
        let expired = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        let end = expired.preview.expiresAtMs
        XCTAssertThrowsError(try submit(f, code, expired, pins, at: end))
        XCTAssertThrowsError(try submit(f, code, expired, pins, at: end - 1))
        XCTAssertEqual(f.blobs.writes, 1)
        let fresh = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        XCTAssertEqual(try submit(f, code, fresh, pins, at: end - 1).outcome, .changed)
    }

    func testInviteRequestCannotReplaceBlockOrIncomingDecisionAfterPreview() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let (_, code) = try signedInvite(f)
        let pins = RequestPins(f)
        let first = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        let second = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        _ = try f.repo.setDiscoverable(true)
        let received = try f.repo.receive(incoming(f), nearby: true, now: now)
        XCTAssertEqual(received.outcome, .changed)
        let writes = f.blobs.writes
        XCTAssertEqual(try submit(f, code, first, pins, at: now + 1).outcome, .rejected)
        XCTAssertEqual(f.repo.state, received.state)
        XCTAssertEqual(f.blobs.writes, writes)
        let blocked = try f.repo.block(f.remote.nodeId)
        XCTAssertEqual(try submit(f, code, second, pins).outcome, .rejected)
        XCTAssertEqual(f.blobs.writes, writes + 1)
        XCTAssertEqual(try f.repo.load(), blocked.state)
    }

    func testInviteRequestDoesNotRetryAfterFailedStorageOrStaleSnapshot() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let (_, code) = try signedInvite(f)
        let pins = RequestPins(f)
        let prompt = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        f.blobs.failBefore = true
        XCTAssertThrowsError(try submit(f, code, prompt, pins))
        XCTAssertNil(f.repo.state)
        f.blobs.failBefore = false
        try f.repo.load()
        XCTAssertThrowsError(try submit(f, code, prompt, pins))
        let next = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        let writer = FriendStateRepository(keys: f.keys, blobs: f.blobs,
            localNodeId: f.owner.nodeId, ownFingerprint: f.owner.publicFingerprint)
        try writer.load()
        let changed = try writer.setDiscoverable(true)
        XCTAssertThrowsError(try submit(f, code, next, pins))
        XCTAssertNil(f.repo.state)
        XCTAssertEqual(try f.repo.load(), changed.state)
        XCTAssertEqual(f.blobs.writes, 2)
    }

    func testInviteRequestReadbackFailureRequiresReloadWithoutDuplicate() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let (_, code) = try signedInvite(f)
        let pins = RequestPins(f)
        let prompt = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        let blobs = f.blobs
        blobs.afterCommit = { [weak blobs] in
            guard let blobs else { return }
            blobs.failReadAt = blobs.reads + 1
        }
        XCTAssertThrowsError(try submit(f, code, prompt, pins))
        XCTAssertNil(f.repo.state)
        XCTAssertEqual(blobs.writes, 2)
        blobs.afterCommit = nil
        let restored = try f.repo.load()
        XCTAssertNotNil(restored.records.first?.outgoingId)
        XCTAssertThrowsError(try submit(f, code, prompt, pins))
        let fresh = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
        XCTAssertEqual(try submit(f, code, fresh, pins).outcome, .ignored)
        XCTAssertEqual(f.repo.state, restored)
        XCTAssertEqual(blobs.writes, 2)
    }

    func testCancelLocalRequestPreservesOtherContactsAndAllowsFreshRequest() throws {
        let f = try fixture(intent: false, peerNode: "inviting-peer")
        let other = pin(LocalIdentity(nodeId: "other"))
        _ = try f.repo.request(peer: other, peerAlias: "Other", peerDiscoverable: false, nearby: false,
            inviteToken: "other-invite", requestId: requestId, now: now)
        let baseline = try f.repo.issueInvite(now: now).state
        let (_, code) = try signedInvite(f)
        let pins = RequestPins(f)
        func request() throws -> FriendRecord {
            let prompt = try FriendInviteRequestPrompt(code, identity: f.owner, pins: f.pins, now: now)
            let saved = try submit(f, code, prompt, pins)
            XCTAssertEqual(saved.outcome, .changed)
            return try XCTUnwrap(saved.state.records.first { $0.nodeId == f.remote.nodeId })
        }
        let original = try request()
        XCTAssertTrue(original.canCancelLocalRequest)
        let cancelled = try f.repo.cancelLocalRequest(original, identity: f.owner, ownerConfirmed: true)
        XCTAssertEqual(cancelled.outcome, .changed)
        XCTAssertEqual(try f.repo.load(), baseline)
        XCTAssertThrowsError(try prepare(f, expected: original))
        let replacement = try request()
        XCTAssertNotEqual(original.outgoingId, replacement.outgoingId)
        let writes = f.blobs.writes
        XCTAssertEqual(try f.repo.cancelLocalRequest(original, identity: f.owner, ownerConfirmed: true).outcome, .rejected)
        XCTAssertEqual(f.blobs.writes, writes)
        XCTAssertTrue(try f.repo.load().records.contains(replacement))
        XCTAssertEqual(pins.records, f.pins.contacts)
    }

    func testCancelLocalRequestRequiresOwnerConfirmationAndExactRecord() throws {
        let f = try fixture()
        let original = try XCTUnwrap(f.repo.state?.records.first)
        let writes = f.blobs.writes
        XCTAssertThrowsError(try f.repo.cancelLocalRequest(original, identity: f.owner, ownerConfirmed: false))
        let changedOwner = LocalIdentity(nodeId: f.owner.nodeId)
        XCTAssertThrowsError(try f.repo.cancelLocalRequest(original, identity: changedOwner, ownerConfirmed: true))
        let stale = try FriendRecord(nodeId: original.nodeId, fingerprint: original.fingerprint,
            alias: original.alias, outgoingId: original.outgoingId, outgoingInviteToken: original.outgoingInviteToken,
            updatedAtMs: original.updatedAtMs + 1)
        XCTAssertEqual(try f.repo.cancelLocalRequest(stale, identity: f.owner, ownerConfirmed: true).outcome, .rejected)
        XCTAssertEqual(f.blobs.writes, writes)
        XCTAssertEqual(try f.repo.load().records, [original])
    }

    func testCancelLocalRequestDoesNotRemoveIncomingAcceptedOrBlockedRecords() throws {
        let f = try fixture()
        let old = try XCTUnwrap(f.repo.state?.records.first)
        let crossed = try f.repo.receive(incoming(f), nearby: false, now: now)
        XCTAssertEqual(crossed.outcome, .changed)
        func requireRetained(_ state: FriendState) throws {
            let current = try XCTUnwrap(state.records.first)
            XCTAssertFalse(current.canCancelLocalRequest)
            let writes = f.blobs.writes
            for record in [old, current] {
                XCTAssertEqual(try f.repo.cancelLocalRequest(record, identity: f.owner, ownerConfirmed: true).outcome, .rejected)
            }
            XCTAssertEqual(f.blobs.writes, writes)
            XCTAssertEqual(try f.repo.load(), state)
        }
        try requireRetained(crossed.state)
        let accepted = try f.repo.accept(peer: pin(f.remote), now: now)
        XCTAssertEqual(accepted.outcome, .changed)
        try requireRetained(accepted.state)
        try requireRetained(f.repo.block(f.remote.nodeId).state)
    }

    func testCancelLocalRequestRejectsConcurrentWriteAndFailedCommit() throws {
        let f = try fixture()
        let old = try XCTUnwrap(f.repo.state?.records.first)
        f.blobs.failBefore = true
        XCTAssertThrowsError(try f.repo.cancelLocalRequest(old, identity: f.owner, ownerConfirmed: true))
        XCTAssertNil(f.repo.state)
        f.blobs.failBefore = false
        XCTAssertEqual(try f.repo.load().records, [old])
        let writer = FriendStateRepository(keys: f.keys, blobs: f.blobs,
            localNodeId: f.owner.nodeId, ownFingerprint: f.owner.publicFingerprint)
        try writer.load()
        let blocked = try writer.block(f.remote.nodeId)
        let writes = f.blobs.writes
        XCTAssertThrowsError(try f.repo.cancelLocalRequest(old, identity: f.owner, ownerConfirmed: true))
        XCTAssertNil(f.repo.state)
        XCTAssertEqual(f.blobs.writes, writes)
        XCTAssertEqual(try f.repo.load(), blocked.state)
    }

    func testCancelLocalRequestRequiresReadbackAndDoesNotRepeat() throws {
        let f = try fixture()
        let original = try XCTUnwrap(f.repo.state?.records.first)
        let blobs = f.blobs
        blobs.afterCommit = { [weak blobs] in
            guard let blobs else { return }
            blobs.failReadAt = blobs.reads + 1
        }
        XCTAssertThrowsError(try f.repo.cancelLocalRequest(original, identity: f.owner, ownerConfirmed: true))
        XCTAssertNil(f.repo.state)
        blobs.afterCommit = nil
        XCTAssertTrue(try f.repo.load().records.isEmpty)
        let writes = blobs.writes
        XCTAssertEqual(try f.repo.cancelLocalRequest(original, identity: f.owner, ownerConfirmed: true).outcome, .rejected)
        XCTAssertEqual(blobs.writes, writes)
    }

    private func pendingDecision(_ f: Fixture) throws -> FriendRecord {
        let received = try f.repo.receive(incoming(f), nearby: false, now: now)
        XCTAssertEqual(received.outcome, .changed)
        return try XCTUnwrap(received.state.records.first)
    }

    func testDisplayedDecisionAcceptAndBlockRequireSeparateCurrentRecords() throws {
        let f = try fixture()
        let pending = try pendingDecision(f)
        let pins = RequestPins(f)
        let accepted = try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now)
        XCTAssertEqual(accepted.outcome, .changed)
        XCTAssertEqual(pins.reads, 1)
        XCTAssertTrue(try f.repo.load().isFriend(pending.nodeId, fingerprint: pending.fingerprint))
        let writes = f.blobs.writes
        XCTAssertEqual(try f.repo.block(pending, identity: f.owner, ownerConfirmed: true).outcome, .rejected)
        XCTAssertEqual(try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now).outcome, .rejected)
        XCTAssertEqual(f.blobs.writes, writes)
        let current = try XCTUnwrap(accepted.state.records.first)
        let blocked = try f.repo.block(current, identity: f.owner, ownerConfirmed: true)
        XCTAssertEqual(blocked.outcome, .changed)
        XCTAssertEqual(try f.repo.load().records.first?.blocked, true)
        XCTAssertEqual(try f.repo.block(current, identity: f.owner, ownerConfirmed: true).outcome, .rejected)
        XCTAssertEqual(f.blobs.writes, writes + 1)
    }

    func testDisplayedDecisionRejectsReplacementDuringPinRead() throws {
        let f = try fixture()
        let pending = try pendingDecision(f)
        let original = try XCTUnwrap(f.repo.state)
        let replacement = try FriendRecord(nodeId: pending.nodeId, fingerprint: pending.fingerprint,
            alias: pending.alias, outgoingId: pending.outgoingId, outgoingInviteToken: pending.outgoingInviteToken,
            incomingId: "replacement-request-id", updatedAtMs: pending.updatedAtMs)
        let next = try FriendState(records: [replacement])
        let writes = f.blobs.writes
        let pins = RequestPins(f)
        pins.onRead = { _ = try f.repo.save(next, basedOn: original) }
        let result = try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now)
        XCTAssertEqual(result.outcome, .rejected)
        XCTAssertEqual(result.state, next)
        XCTAssertEqual(try f.repo.block(pending, identity: f.owner, ownerConfirmed: true).outcome, .rejected)
        XCTAssertEqual(try f.repo.load(), next)
        XCTAssertEqual(f.blobs.writes, writes + 1)
    }

    func testDisplayedDecisionNeedsConfirmationAndMatchingOwnerKeys() throws {
        let f = try fixture()
        let pending = try pendingDecision(f)
        let wrongOwner = LocalIdentity(nodeId: f.owner.nodeId)
        let pins = RequestPins(f)
        let writes = f.blobs.writes
        XCTAssertThrowsError(try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: false, now: now))
        XCTAssertThrowsError(try f.repo.block(pending, identity: f.owner, ownerConfirmed: false))
        XCTAssertEqual(pins.reads, 0)
        XCTAssertThrowsError(try f.repo.accept(pending, identity: wrongOwner, contacts: pins, ownerConfirmed: true, now: now))
        XCTAssertThrowsError(try f.repo.block(pending, identity: wrongOwner, ownerConfirmed: true))
        XCTAssertEqual(f.repo.state?.records, [pending])
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testDisplayedDecisionNeedsCurrentPinAndUnexpiredRequestOnlyForAcceptance() throws {
        let f = try fixture()
        let pending = try pendingDecision(f)
        let pins = RequestPins(f)
        let writes = f.blobs.writes
        let expired = now + FriendState.requestLifetimeMs + 1
        XCTAssertEqual(try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: expired).outcome, .rejected)
        pins.records = []
        XCTAssertThrowsError(try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now))
        pins.records = [pin(LocalIdentity(nodeId: pending.nodeId))]
        XCTAssertThrowsError(try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now))
        pins.locked = true
        XCTAssertThrowsError(try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now))
        XCTAssertEqual(f.blobs.writes, writes)
        XCTAssertEqual(try f.repo.block(pending, identity: f.owner, ownerConfirmed: true).outcome, .changed)
        XCTAssertEqual(try f.repo.load().records.first?.blocked, true)
    }

    func testDisplayedDecisionDoesNotOverwriteExternalChangeOrPublishFailedReadback() throws {
        let f = try fixture()
        let pending = try pendingDecision(f)
        let writer = FriendStateRepository(keys: f.keys, blobs: f.blobs,
            localNodeId: f.owner.nodeId, ownFingerprint: f.owner.publicFingerprint)
        try writer.load()
        let changed = try writer.setDiscoverable(true)
        let writes = f.blobs.writes
        XCTAssertThrowsError(try f.repo.block(pending, identity: f.owner, ownerConfirmed: true))
        XCTAssertNil(f.repo.state)
        XCTAssertEqual(f.blobs.writes, writes)
        XCTAssertEqual(try f.repo.load(), changed.state)
        let blobs = f.blobs
        blobs.afterCommit = { [weak blobs] in
            guard let blobs else { return }
            blobs.failReadAt = blobs.reads + 1
        }
        XCTAssertThrowsError(try f.repo.accept(pending, identity: f.owner, contacts: RequestPins(f), ownerConfirmed: true, now: now))
        XCTAssertNil(f.repo.state)
        blobs.afterCommit = nil
        XCTAssertEqual(try f.repo.load().records.first?.accepted, true)
        XCTAssertEqual(try f.repo.block(pending, identity: f.owner, ownerConfirmed: true).outcome, .rejected)
        XCTAssertEqual(blobs.writes, writes + 1)
    }

    func testUniqueConnectionIgnoresUnrelatedDevicesAndRequiresCurrentPins() throws {
        let f = try fixture(), link = try TestLink(f, now: now), record = try displayed(f)
        let unrelated = try PacketCrypto.makeHello(identity: LocalIdentity(), createdAtMs: now)
        try link.gate.observe(unrelated, peerId: UUID(), localNodeId: f.owner.nodeId, nowMs: now)
        let changed = try ContactBook(contacts: [pin(LocalIdentity(nodeId: f.remote.nodeId))])
        XCTAssertNil(link.gate.friendshipCandidate(for: record, pins: ContactBook(), nowMs: now))
        XCTAssertNil(link.gate.friendshipCandidate(for: record, pins: changed, nowMs: now))
        XCTAssertEqual(link.gate.friendshipCandidate(for: record, pins: f.pins, nowMs: now), link.candidate)
        XCTAssertEqual(try decode(prepare(f, link: link), f).requestId, requestId)
        let blocked = try f.repo.block(record, identity: f.owner, ownerConfirmed: true)
        let saved = try XCTUnwrap(blocked.state.records.first)
        XCTAssertNil(link.gate.friendshipCandidate(for: saved, pins: f.pins, nowMs: now))
    }

    func testUniqueConnectionRejectsDuplicateOrConflictingIdentityInEitherOrder() throws {
        let f = try fixture(), record = try displayed(f), pins = RequestPins(f)
        let sameKeys = LocalIdentity(encryptionKey: f.remote.encryptionKey, signingKey: f.remote.signingKey)
        for conflict in [f.remote, LocalIdentity(nodeId: f.remote.nodeId), sameKeys] {
            let other = try PacketCrypto.makeHello(identity: conflict, createdAtMs: now)
            for otherFirst in [false, true] {
                var gate = ContactConfirmationGate()
                let peer = UUID(), second = UUID()
                let observations = [(peer, f.hello), (second, other)]
                for (id, hello) in otherFirst ? Array(observations.reversed()) : observations {
                    try gate.observe(hello, peerId: id, localNodeId: f.owner.nodeId, nowMs: now)
                }
                let original = try XCTUnwrap(gate.candidate(for: peer))
                XCTAssertNil(gate.friendshipCandidate(for: record, pins: f.pins, nowMs: now))
                XCTAssertThrowsError(try f.repo.prepareFriendship(.request, expected: record, identity: f.owner,
                    candidate: original, contacts: pins, ownAlias: alias, now: { self.now }, activeGate: { gate })) {
                    XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
                }
                gate.invalidate(second)
                XCTAssertEqual(gate.friendshipCandidate(for: record, pins: f.pins, nowMs: now), original)
            }
        }
        XCTAssertEqual(pins.reads, 0)
        XCTAssertEqual(f.blobs.writes, 2)
    }

    func testUniqueConnectionDoesNotFallBackFromExpiredObservationToDuplicate() throws {
        let f = try fixture(), link = try TestLink(f, now: now), record = try displayed(f)
        XCTAssertEqual(link.gate.friendshipCandidate(for: record, pins: f.pins, nowMs: now + 900_000), link.candidate)
        link.time = now + 900_001
        XCTAssertNil(link.gate.friendshipCandidate(for: record, pins: f.pins, nowMs: link.time))
        let fresh = try PacketCrypto.makeHello(identity: f.remote, createdAtMs: link.time)
        let second = UUID()
        try link.gate.observe(fresh, peerId: second, localNodeId: f.owner.nodeId, nowMs: link.time)
        XCTAssertNil(link.gate.friendshipCandidate(for: record, pins: f.pins, nowMs: link.time))
        link.gate.invalidate(link.candidate.peerId)
        let selected = try XCTUnwrap(link.gate.friendshipCandidate(for: record, pins: f.pins, nowMs: link.time))
        XCTAssertEqual(selected.peerId, second)
        XCTAssertThrowsError(try prepare(f, link: link))
    }

    func testUniqueConnectionRejectsAmbiguousReplyDuringContactRead() throws {
        let f = try fixture(), pending = try pendingDecision(f), link = try TestLink(f, now: now)
        let state = try f.repo.accept(pending, identity: f.owner, contacts: RequestPins(f), ownerConfirmed: true, now: now).state
        let accepted = try XCTUnwrap(state.records.first)
        let pins = RequestPins(f), second = UUID(), writes = f.blobs.writes
        pins.onRead = {
            try link.gate.observe(f.hello, peerId: second, localNodeId: f.owner.nodeId, nowMs: link.time)
        }
        XCTAssertThrowsError(try prepare(f, action: .accept, expected: accepted, contacts: pins, link: link)) {
            XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
        }
        XCTAssertEqual(pins.reads, 1)
        pins.onRead = nil
        link.gate.invalidate(second)
        let reply = try prepare(f, action: .accept, expected: accepted, contacts: pins, link: link)
        XCTAssertEqual(try decode(reply, f).requestId, accepted.incomingId)
        XCTAssertEqual(f.repo.state, state)
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testUniqueConnectionWithholdsRequestIfDuplicateAppearsDuringStorageCheck() throws {
        let f = try fixture(), link = try TestLink(f, now: now), record = try displayed(f)
        var ambiguous = link.gate
        try ambiguous.observe(f.hello, peerId: UUID(), localNodeId: f.owner.nodeId, nowMs: now)
        let reads = f.blobs.reads, writes = f.blobs.writes
        XCTAssertThrowsError(try f.repo.prepareFriendship(.request, expected: record, identity: f.owner,
            candidate: link.candidate, contacts: RequestPins(f), ownAlias: alias, now: { link.time },
            activeGate: { f.blobs.reads == reads ? link.gate : ambiguous })) {
            XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
        }
        XCTAssertGreaterThan(f.blobs.reads, reads)
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testLiveRequestRequiresConnectedLinkBeforeReadingContacts() throws {
        let f = try fixture(), link = try TestLink(f, now: now), pins = RequestPins(f)
        let reads = f.blobs.reads, writes = f.blobs.writes
        link.connected = false
        XCTAssertThrowsError(try prepare(f, contacts: pins, link: link)) {
            XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
        }
        XCTAssertEqual(pins.reads, 0)
        XCTAssertEqual(f.blobs.reads, reads)
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testLiveRequestRejectsDisconnectDuringContactRead() throws {
        let f = try fixture(), link = try TestLink(f, now: now), pins = RequestPins(f)
        let reads = f.blobs.reads, state = f.repo.state
        pins.onRead = { link.connected = false }
        XCTAssertThrowsError(try prepare(f, contacts: pins, link: link)) {
            XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
        }
        XCTAssertEqual(pins.reads, 1)
        XCTAssertEqual(f.blobs.reads, reads)
        XCTAssertEqual(f.repo.state, state)
    }

    func testLiveAcceptCannotReuseGreetingAfterReconnectWithSamePeripheralAndKeys() throws {
        let f = try fixture(), pending = try pendingDecision(f), pins = RequestPins(f)
        let state = try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now).state
        let accepted = try XCTUnwrap(state.records.first)
        let old = try TestLink(f, now: now)
        let fresh = try TestLink(f, now: now, peer: old.candidate.peerId)
        XCTAssertNotEqual(old.candidate.id, fresh.candidate.id)
        let writes = f.blobs.writes
        pins.onRead = { old.gate = fresh.gate }
        XCTAssertThrowsError(try prepare(f, action: .accept, expected: accepted, contacts: pins, link: old)) {
            XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
        }
        pins.onRead = nil
        let reply = try prepare(f, action: .accept, expected: accepted, contacts: pins, link: fresh)
        XCTAssertEqual(try decode(reply, f).requestId, accepted.incomingId)
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testLiveRequestRejectsDifferentPeripheralOrChangedDeviceOnSamePeripheral() throws {
        let f = try fixture(), link = try TestLink(f, now: now), pins = RequestPins(f)
        let other = LocalIdentity(nodeId: "other")
        let another = try PacketCrypto.makeHello(identity: other, createdAtMs: now)
        pins.records.append(pin(other))
        link.gate = try TestLink(f, now: now).gate
        XCTAssertThrowsError(try prepare(f, contacts: pins, link: link))
        link.gate = try TestLink(f, now: now, hello: another, peer: link.candidate.peerId).gate
        XCTAssertThrowsError(try prepare(f, contacts: pins, link: link))
        XCTAssertEqual(pins.reads, 0)
        XCTAssertEqual(f.blobs.writes, 2)
    }

    func testLiveGreetingExpiresWhileReadingContactsAndDoesNotExtendRecordAge() throws {
        let f = try fixture(), link = try TestLink(f, now: now), pins = RequestPins(f)
        let previous = f.repo.state
        link.time += 900_000
        let packet = try prepare(f, contacts: pins, link: link)
        XCTAssertEqual(packet.createdAtMs, link.time)
        XCTAssertEqual(try decode(packet, f).requestId, requestId)
        pins.onRead = { link.time += 1 }
        XCTAssertThrowsError(try prepare(f, contacts: pins, link: link)) {
            XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
        }
        XCTAssertEqual(pins.reads, 2)
        XCTAssertEqual(f.repo.state, previous)
        XCTAssertEqual(f.blobs.writes, 2)
    }

    func testLiveRequestWithholdsResultIfConnectionDisappearsDuringStorageCheck() throws {
        let f = try fixture(), link = try TestLink(f, now: now), original = try displayed(f)
        let reads = f.blobs.reads, writes = f.blobs.writes
        XCTAssertThrowsError(try f.repo.prepareFriendship(.request, expected: original, identity: f.owner,
            candidate: link.candidate, contacts: RequestPins(f), ownAlias: alias, now: { link.time },
            activeGate: { f.blobs.reads == reads ? link.gate : nil })) {
            XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
        }
        XCTAssertGreaterThan(f.blobs.reads, reads)
        XCTAssertEqual(f.blobs.writes, writes)
        XCTAssertEqual(f.repo.state?.records.first, original)
    }

    func testBoundRequestRejectsCancelledAndReissuedIntentForSamePeer() throws {
        let f = try fixture(), original = try displayed(f)
        let cancelled = try f.repo.cancelLocalRequest(original, identity: f.owner, ownerConfirmed: true)
        XCTAssertEqual(cancelled.outcome, .changed)
        XCTAssertThrowsError(try prepare(f, expected: original))
        let changed = try f.repo.request(peer: pin(f.remote), peerAlias: original.alias, peerDiscoverable: false,
            nearby: false, inviteToken: original.outgoingInviteToken, requestId: "replacement-request-id", now: now)
        let next = try XCTUnwrap(changed.state.records.first)
        let writes = f.blobs.writes
        XCTAssertThrowsError(try prepare(f, expected: original)) {
            XCTAssertEqual($0 as? ConsentError, .unauthorized)
        }
        XCTAssertEqual(try decode(prepare(f, expected: next), f).requestId, "replacement-request-id")
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testBoundAcceptRejectsReplacementDuringContactRead() throws {
        let f = try fixture(), pending = try pendingDecision(f), pins = RequestPins(f)
        let original = try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now).state
        let accepted = try XCTUnwrap(original.records.first)
        let next = try FriendRecord(nodeId: accepted.nodeId, fingerprint: accepted.fingerprint,
            alias: accepted.alias, outgoingId: accepted.outgoingId, outgoingInviteToken: accepted.outgoingInviteToken,
            incomingId: "replacement-request-id", accepted: true, updatedAtMs: accepted.updatedAtMs)
        let replacement = try FriendState(records: [next])
        let writes = f.blobs.writes
        pins.onRead = { _ = try f.repo.save(replacement, basedOn: original) }
        XCTAssertThrowsError(try prepare(f, action: .accept, expected: accepted, contacts: pins)) {
            XCTAssertEqual($0 as? ConsentError, .unauthorized)
        }
        pins.onRead = nil
        XCTAssertEqual(try f.repo.load(), replacement)
        let packet = try prepare(f, action: .accept, expected: next, contacts: pins)
        XCTAssertEqual(try decode(packet, f).requestId, "replacement-request-id")
        XCTAssertEqual(f.blobs.writes, writes + 1)
    }

    func testBoundRequestRejectsBlockDuringContactRead() throws {
        let f = try fixture(), original = try displayed(f), pins = RequestPins(f)
        let writes = f.blobs.writes
        pins.onRead = { _ = try f.repo.block(original, identity: f.owner, ownerConfirmed: true) }
        XCTAssertThrowsError(try prepare(f, expected: original, contacts: pins))
        XCTAssertEqual(pins.reads, 1)
        XCTAssertEqual(try f.repo.load().records.first?.blocked, true)
        XCTAssertEqual(f.blobs.writes, writes + 1)
    }

    func testBoundAcceptReadsContactStorageEveryTimeWithoutChangingIntent() throws {
        let f = try fixture(), pending = try pendingDecision(f), pins = RequestPins(f)
        let state = try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now).state
        let accepted = try XCTUnwrap(state.records.first)
        let writes = f.blobs.writes
        func reply() throws -> PreparedFriendshipPacket {
            try prepare(f, action: .accept, expected: accepted, contacts: pins)
        }
        XCTAssertEqual(try decode(reply(), f).requestId, requestId)
        pins.locked = true
        XCTAssertThrowsError(try reply()) { XCTAssertEqual($0 as? TestStoreFailure, .injected) }
        pins.locked = false
        pins.records = []
        XCTAssertThrowsError(try reply())
        pins.records = [pin(LocalIdentity(nodeId: f.remote.nodeId))]
        XCTAssertThrowsError(try reply())
        XCTAssertEqual(pins.reads, 5)
        XCTAssertEqual(f.repo.state, state)
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testBoundRequestCannotTargetAnotherConfirmedPeerWithSameRequestId() throws {
        let f = try fixture(), original = try displayed(f), pins = RequestPins(f)
        let other = pin(LocalIdentity(nodeId: "other"))
        pins.records.append(other)
        let changed = try f.repo.request(peer: other, peerAlias: original.alias, peerDiscoverable: false,
            nearby: false, inviteToken: original.outgoingInviteToken, requestId: requestId, now: now)
        let wrong = try XCTUnwrap(changed.state.records.first { $0.nodeId == other.nodeId })
        let writes = f.blobs.writes
        XCTAssertThrowsError(try prepare(f, expected: wrong, contacts: pins)) {
            XCTAssertEqual($0 as? ConsentError, .unauthorized)
        }
        XCTAssertEqual(try prepare(f, expected: original, contacts: pins).peerNodeId, original.nodeId)
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testNoLoadedStateOrDurableIntentCannotProducePacketOrInitialize() throws {
        let f = try fixture(intent: false), untouched = FriendStateRepository(keys: TestStateKeys(), blobs: TestStateBlobs(),
            localNodeId: f.owner.nodeId, ownFingerprint: f.owner.publicFingerprint)
        let link = try TestLink(f, now: now)
        XCTAssertThrowsError(try untouched.prepareFriendship(.request, expected: displayed(f), identity: f.owner,
            candidate: link.candidate, contacts: RequestPins(f), ownAlias: alias, now: { link.time }, activeGate: link.active))
        XCTAssertNil(untouched.state)
        XCTAssertThrowsError(try prepare(f)); XCTAssertEqual(f.keys.creations, 1); XCTAssertEqual(f.blobs.writes, 1)
    }
    func testRequestRoundTripsToActualRecipientAndFitsShortGatt() throws {
        let f = try fixture(), writes = f.blobs.writes, ciphertext = f.blobs.value
        let result = try prepare(f), payload = try decode(result, f)
        XCTAssertEqual(payload.action, .request); XCTAssertEqual(payload.requestId, requestId)
        XCTAssertEqual(payload.inviteToken, "peer-invite"); XCTAssertEqual(payload.alias, alias)
        XCTAssertEqual(result.peerNodeId, f.remote.nodeId); XCTAssertEqual(result.peerFingerprint, f.remote.publicFingerprint)
        XCTAssertEqual(result.requestId, requestId); XCTAssertEqual(result.createdAtMs, now)
        XCTAssertLessThanOrEqual(result.wireData.count, MeshWire.shortGattMaximumPacketBytes)
        let frames = try FrameCodec.packetize(result.wireData, frameKey: 42, chunkSize: 12)
        XCTAssertTrue(frames.allSatisfy { $0.count <= 20 }); XCTAssertLessThanOrEqual(frames.count, 255)
        XCTAssertFalse(String(decoding: result.wireData, as: UTF8.self).contains(alias))
        XCTAssertEqual(f.blobs.value, ciphertext); XCTAssertEqual(f.blobs.writes, writes); XCTAssertEqual(f.keys.creations, 1)
        XCTAssertEqual(try FriendStateRepository(keys: f.keys, blobs: f.blobs, localNodeId: f.owner.nodeId,
            ownFingerprint: f.owner.publicFingerprint).load(), f.repo.state)
    }
    func testAcceptNeedsExplicitDurableConsentAndDecryptsWithOriginalRequestId() throws {
        let f = try fixture(intent: false)
        _ = try f.repo.issueInvite(token: "local-invite", now: now)
        _ = try f.repo.receive(incoming(f), nearby: false, now: now)
        XCTAssertThrowsError(try prepare(f, action: .accept))
        _ = try f.repo.accept(peer: pin(f.remote), now: now)
        let writes = f.blobs.writes, result = try prepare(f, action: .accept), payload = try decode(result, f)
        XCTAssertEqual(payload.action, .accept); XCTAssertEqual(payload.requestId, requestId)
        XCTAssertEqual(payload.inviteToken, ""); XCTAssertEqual(payload.alias, alias)
        XCTAssertEqual(f.blobs.writes, writes); XCTAssertEqual(f.keys.creations, 1)
    }
    private func queue(_ packet: PreparedFriendshipPacket, limit: Int = 20) throws -> FriendshipWriteQueue {
        try FriendshipWriteQueue(packet: packet, frameKey: 0x01020304, maximumWriteLength: limit, now: 10) { _, _ in
            throw ConsentError.unauthorized
        }
    }

    func testQueueSerializesRequestAndAcceptanceWithoutChangingStoredIntent() throws {
        for action in [FriendPacket.Action.request, .accept] {
            let f = try fixture(), link = try TestLink(f, now: now)
            if action == .accept {
                let pending = try pendingDecision(f)
                _ = try f.repo.accept(pending, identity: f.owner, contacts: RequestPins(f), ownerConfirmed: true, now: now)
            }
            let writes = f.blobs.writes, stored = f.blobs.value
            let packet = try prepare(f, action: action, link: link)
            let q = try queue(packet, limit: 512)
            var assembler = FrameAssembler(), assembled: Data?
            var count = 0
            while let write = try q.takeNext(current: link.candidate, now: 10) {
                XCTAssertEqual(write.sequence, count)
                XCTAssertLessThanOrEqual(write.data.count, 20)
                XCTAssertNil(try q.takeNext(current: link.candidate, now: 10))
                XCTAssertNil(assembled)
                assembled = try assembler.receive(write.data, now: 10)
                XCTAssertTrue(try q.acknowledge(write, current: link.candidate, succeeded: true, now: 10))
                count += 1
            }
            XCTAssertGreaterThan(count, 1)
            XCTAssertEqual(q.state, .completed)
            XCTAssertNil(q.deadline)
            XCTAssertEqual(assembled, packet.wireData)
            XCTAssertEqual(try decode(packet, f).action, action)
            XCTAssertEqual(f.blobs.writes, writes)
            XCTAssertEqual(f.blobs.value, stored)
        }
    }

    func testQueueLosingLinkDuringOrBetweenWritesCannotResume() throws {
        let f = try fixture(), link = try TestLink(f, now: now)
        let packet = try prepare(f, link: link)
        for connectedAtResponse in [true, false] {
            let q = try queue(packet)
            let write = try XCTUnwrap(q.takeNext(current: link.candidate, now: 10))
            let current = connectedAtResponse ? link.candidate : nil
            XCTAssertEqual(try q.acknowledge(write, current: current, succeeded: true, now: 11), connectedAtResponse)
            if connectedAtResponse { XCTAssertNil(try q.takeNext(current: nil, now: 12)) }
            XCTAssertEqual(q.state, .cancelled)
            XCTAssertFalse(try q.acknowledge(write, current: link.candidate, succeeded: true, now: 13))
            XCTAssertNil(try q.takeNext(current: link.candidate, now: 13))
            XCTAssertNil(q.deadline)
        }
    }

    func testQueueRejectsNewObservationEvenForSamePeripheralAndKeys() throws {
        let f = try fixture(), link = try TestLink(f, now: now)
        let packet = try prepare(f, link: link)
        let next = try TestLink(f, now: now, peer: link.candidate.peerId)
        let before = try queue(packet), waiting = try queue(packet)
        XCTAssertNil(try before.takeNext(current: next.candidate, now: 10))
        XCTAssertEqual(before.state, .cancelled)
        let write = try XCTUnwrap(waiting.takeNext(current: link.candidate, now: 10))
        XCTAssertFalse(try waiting.acknowledge(write, current: next.candidate, succeeded: true, now: 11))
        XCTAssertEqual(waiting.state, .cancelled)
    }

    func testQueueIgnoresOldAttemptAndDuplicateResponses() throws {
        let f = try fixture(), link = try TestLink(f, now: now)
        let packet = try prepare(f, link: link)
        let old = try queue(packet), q = try queue(packet)
        let stale = try XCTUnwrap(old.takeNext(current: link.candidate, now: 10))
        old.cancel()
        XCTAssertEqual(old.state, .cancelled)
        let first = try XCTUnwrap(q.takeNext(current: link.candidate, now: 10))
        XCTAssertFalse(try q.acknowledge(stale, current: link.candidate, succeeded: true, now: 11))
        XCTAssertEqual(q.state, .waiting)
        XCTAssertTrue(try q.acknowledge(first, current: link.candidate, succeeded: true, now: 12))
        let second = try XCTUnwrap(q.takeNext(current: link.candidate, now: 12))
        XCTAssertFalse(try q.acknowledge(first, current: link.candidate, succeeded: false, now: 13))
        XCTAssertTrue(try q.acknowledge(second, current: link.candidate, succeeded: true, now: 13))
        XCTAssertEqual(try q.takeNext(current: link.candidate, now: 13)?.sequence, 2)
    }

    func testQueueRejectedResponseStopsWithoutRetry() throws {
        let f = try fixture(), link = try TestLink(f, now: now)
        let q = try queue(prepare(f, link: link))
        let first = try XCTUnwrap(q.takeNext(current: link.candidate, now: 10))
        XCTAssertThrowsError(try q.acknowledge(first, current: link.candidate, succeeded: false, now: 11)) {
            guard case HelloWriteQueue.WriteError.rejected = $0 else { return XCTFail("Неожиданная ошибка") }
        }
        XCTAssertEqual(q.state, .failed)
        XCTAssertNil(q.deadline)
        XCTAssertFalse(try q.acknowledge(first, current: link.candidate, succeeded: true, now: 12))
        XCTAssertNil(try q.takeNext(current: link.candidate, now: 12))
    }

    func testQueueEnforcesShortWritesAndBothDeadlines() throws {
        let f = try fixture(), link = try TestLink(f, now: now)
        let packet = try prepare(f, link: link)
        XCTAssertThrowsError(try queue(packet, limit: 19))
        let q = try queue(packet)
        XCTAssertEqual(q.deadline, 40)
        let first = try XCTUnwrap(q.takeNext(current: link.candidate, now: 10))
        XCTAssertEqual(q.deadline, 15)
        XCTAssertTrue(q.expire(now: 15))
        XCTAssertFalse(try q.acknowledge(first, current: link.candidate, succeeded: true, now: 15))
        XCTAssertEqual(q.state, .failed)
        let late = try queue(packet)
        let last = try XCTUnwrap(late.takeNext(current: link.candidate, now: 39))
        XCTAssertEqual(late.deadline, 40)
        XCTAssertThrowsError(try late.acknowledge(last, current: link.candidate, succeeded: true, now: 40))
        XCTAssertEqual(late.state, .failed)
    }

    private func transfer(_ f: Fixture, _ link: TestLink, _ pins: RequestPins,
                          action: FriendPacket.Action = .request) throws -> FriendshipWriteQueue {
        try f.repo.prepareFriendshipTransfer(action, expected: displayed(f), identity: f.owner,
            candidate: link.candidate, contacts: pins, ownAlias: alias, frameKey: 123,
            maximumWriteLength: 20, now: { link.time }, activeGate: link.active)
    }

    func testLiveTransferChecksEachWriteAndResponseWithoutRewritingStorage() throws {
        let f = try fixture(), link = try TestLink(f, now: now), pins = RequestPins(f)
        let q = try transfer(f, link, pins)
        let reads = f.blobs.reads, writes = f.blobs.writes, contacts = pins.reads
        let first = try XCTUnwrap(q.takeNext(now: { link.time }, activeGate: link.active))
        XCTAssertNil(try q.takeNext(now: { link.time }, activeGate: link.active))
        XCTAssertTrue(try q.acknowledge(first, succeeded: true, now: { link.time }, activeGate: link.active))
        XCTAssertFalse(try q.acknowledge(first, succeeded: false, now: { link.time }, activeGate: link.active))
        XCTAssertEqual(try q.takeNext(now: { link.time }, activeGate: link.active)?.sequence, 1)
        XCTAssertEqual(pins.reads, contacts + 3)
        XCTAssertEqual(f.blobs.reads, reads + 3)
        XCTAssertEqual(f.blobs.writes, writes)
    }

    func testLiveTransferCancellationCannotBeUndoneByIdenticalRequest() throws {
        let f = try fixture(), link = try TestLink(f, now: now), original = try displayed(f)
        let q = try transfer(f, link, RequestPins(f))
        let first = try XCTUnwrap(q.takeNext(now: { link.time }, activeGate: link.active))
        try q.acknowledge(first, succeeded: true, now: { link.time }, activeGate: link.active)
        _ = try f.repo.cancelLocalRequest(original, identity: f.owner, ownerConfirmed: true)
        _ = try f.repo.request(peer: pin(f.remote), peerAlias: original.alias, peerDiscoverable: false,
            nearby: false, inviteToken: original.outgoingInviteToken, requestId: requestId, now: now)
        XCTAssertEqual(f.repo.state?.records.first, original)
        XCTAssertThrowsError(try q.takeNext(now: { link.time }, activeGate: link.active)) {
            XCTAssertEqual($0 as? ConsentError, .unauthorized)
        }
        XCTAssertEqual(q.state, .cancelled)
        XCTAssertNil(q.deadline)
    }

    func testLiveTransferBlockWhileReadingPinsStopsAcceptedResponse() throws {
        let f = try fixture(), link = try TestLink(f, now: now), pins = RequestPins(f)
        let pending = try pendingDecision(f)
        _ = try f.repo.accept(pending, identity: f.owner, contacts: pins, ownerConfirmed: true, now: now)
        let accepted = try displayed(f), q = try transfer(f, link, pins, action: .accept)
        let first = try XCTUnwrap(q.takeNext(now: { link.time }, activeGate: link.active))
        let writes = f.blobs.writes
        pins.onRead = { _ = try f.repo.block(accepted, identity: f.owner, ownerConfirmed: true) }
        XCTAssertThrowsError(try q.acknowledge(first, succeeded: true, now: { link.time }, activeGate: link.active))
        XCTAssertEqual(q.state, .cancelled)
        XCTAssertTrue(try displayed(f).blocked)
        XCTAssertEqual(f.blobs.writes, writes + 1)
        XCTAssertNil(try q.takeNext(now: { link.time }, activeGate: link.active))
    }

    func testLiveTransferRotatedMissingOrLockedContactStopsNextFragment() throws {
        for failure in 0..<3 {
            let f = try fixture(), link = try TestLink(f, now: now), pins = RequestPins(f)
            let q = try transfer(f, link, pins), writes = f.blobs.writes
            let first = try XCTUnwrap(q.takeNext(now: { link.time }, activeGate: link.active))
            try q.acknowledge(first, succeeded: true, now: { link.time }, activeGate: link.active)
            if failure == 0 { pins.records = [pin(LocalIdentity(nodeId: f.remote.nodeId))] }
            if failure == 1 { pins.records = [] }
            if failure == 2 { pins.locked = true }
            XCTAssertThrowsError(try q.takeNext(now: { link.time }, activeGate: link.active))
            XCTAssertEqual(q.state, .cancelled)
            pins.records = f.pins.contacts
            pins.locked = false
            XCTAssertNil(try q.takeNext(now: { link.time }, activeGate: link.active))
            XCTAssertEqual(f.blobs.writes, writes)
        }
    }

    func testLiveTransferStorageConflictOrRotatedLocalKeyStopsAcknowledgement() throws {
        for rotate in [true, false] {
            let f = try fixture(), link = try TestLink(f, now: now)
            let q = try transfer(f, link, RequestPins(f)), writes = f.blobs.writes
            let first = try XCTUnwrap(q.takeNext(now: { link.time }, activeGate: link.active))
            if rotate { f.keys.value = SymmetricKey(size: .bits256) }
            else { f.blobs.value = Data([1]) }
            XCTAssertThrowsError(try q.acknowledge(first, succeeded: true, now: { link.time }, activeGate: link.active))
            XCTAssertNil(f.repo.state)
            XCTAssertEqual(q.state, .cancelled)
            XCTAssertEqual(f.blobs.writes, writes)
        }
    }

    func testLiveTransferLosesConnectionOrFreshnessDuringRecheck() throws {
        for disconnect in [true, false] {
            let f = try fixture(), link = try TestLink(f, now: now), pins = RequestPins(f)
            let q = try transfer(f, link, pins)
            let first = try XCTUnwrap(q.takeNext(now: { link.time }, activeGate: link.active))
            pins.onRead = {
                if disconnect { link.connected = false }
                else { link.time += 900_001 }
            }
            XCTAssertThrowsError(try q.acknowledge(first, succeeded: true, now: { link.time }, activeGate: link.active)) {
                XCTAssertEqual($0 as? ContactPinError, .staleConfirmation)
            }
            XCTAssertEqual(q.state, .cancelled)
        }
    }

    func testReprepareUsesNewFrameNonceAndCipherButSameLogicalIntentWithoutWrites() throws {
        let f = try fixture(), a = try prepare(f), b = try prepare(f)
        let first = try JSONDecoder().decode(SecureMessagePacket.self, from: a.wireData)
        let second = try JSONDecoder().decode(SecureMessagePacket.self, from: b.wireData)
        XCTAssertEqual(a.requestId, b.requestId); XCTAssertNotEqual(a.frameId, b.frameId)
        XCTAssertNotEqual(first.nonce, second.nonce); XCTAssertNotEqual(first.ephemeralPublicKey, second.ephemeralPublicKey)
        XCTAssertNotEqual(first.ciphertext, second.ciphertext); XCTAssertEqual(try decode(a, f), try decode(b, f))
        XCTAssertEqual(f.blobs.writes, 2); XCTAssertEqual(f.keys.creations, 1)
    }
    func testWrongOwnerNodeOrKeysCannotPrepareAndDoNotInvalidateValidSnapshot() throws {
        let f = try fixture(), original = f.repo.state
        let link = try TestLink(f, now: now)
        for owner in [LocalIdentity(nodeId: "wrong"), LocalIdentity(nodeId: f.owner.nodeId)] {
            XCTAssertThrowsError(try f.repo.prepareFriendship(.request, expected: displayed(f), identity: owner,
                candidate: link.candidate, contacts: RequestPins(f), ownAlias: alias, now: { link.time }, activeGate: link.active))
            XCTAssertEqual(f.repo.state, original)
        }
        XCTAssertEqual(f.blobs.writes, 2); XCTAssertEqual(f.keys.creations, 1)
    }
    func testMissingPinAndRotatedSignedHelloCannotReplaceTrust() throws {
        let f = try fixture(), rotated = LocalIdentity(nodeId: f.remote.nodeId)
        let pins = RequestPins(f)
        pins.records = []
        XCTAssertThrowsError(try prepare(f, contacts: pins))
        let rotatedLink = try TestLink(f, now: now, hello: PacketCrypto.makeHello(identity: rotated, createdAtMs: now))
        XCTAssertThrowsError(try prepare(f, link: rotatedLink))
        pins.records = [pin(rotated)]
        XCTAssertThrowsError(try prepare(f, contacts: pins))
        XCTAssertEqual(pins.reads, 2)
        XCTAssertNotNil(f.repo.state); XCTAssertEqual(f.blobs.writes, 2)
    }
    func testForgedHelloSignatureCannotProduceEncryptedFallback() throws {
        let f = try fixture()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(f.hello)) as? [String: Any])
        object["signature"] = Data(repeating: 0, count: 72).base64EncodedString()
        let forged = try JSONDecoder().decode(HelloPacket.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try TestLink(f, now: now, hello: forged))
        let state = try XCTUnwrap(f.repo.state)
        let link = try TestLink(f, now: now)
        XCTAssertThrowsError(try PreparedFriendshipPacket.make(.request, state: state, identity: f.owner,
            recipient: forged, candidate: link.candidate, pins: f.pins, ownAlias: alias, ownAvatarData: "", now: now))
        XCTAssertNotNil(f.repo.state); XCTAssertEqual(f.blobs.writes, 2)
    }
    func testBlockedAndAcceptedRecordsCannotPrepareNewRequest() throws {
        for blocked in [true, false] {
            let f = try fixture()
            if blocked { _ = try f.repo.block(f.remote.nodeId) }
            else {
                let payload = try FriendPacket(action: .accept, requestId: requestId, alias: "Peer")
                _ = try f.repo.receive(AuthenticatedPayload(senderNodeId: f.remote.nodeId, fingerprint: f.remote.publicFingerprint,
                    createdAtMs: now, hops: 0, data: JSONEncoder().encode(payload)), nearby: false, now: now)
            }
            let writes = f.blobs.writes
            XCTAssertThrowsError(try prepare(f)); XCTAssertEqual(f.blobs.writes, writes)
        }
    }
    func testAgeLimitsFutureToleranceAndOverflowFailClosed() throws {
        let f = try fixture()
        let link = try TestLink(f, now: now)
        let state = try XCTUnwrap(f.repo.state)
        // Isolate record age from the much shorter lifetime of a nearby greeting.
        for time in [Int64.min, 0, Int64.max, now - 300_001, now + FriendState.requestLifetimeMs + 1] {
            XCTAssertThrowsError(try PreparedFriendshipPacket.make(.request, state: state, identity: f.owner,
                recipient: f.hello, candidate: link.candidate, pins: f.pins, ownAlias: alias, ownAvatarData: "", now: time))
        }
        for time in [now - 300_000, now + FriendState.requestLifetimeMs] {
            let hello = try PacketCrypto.makeHello(identity: f.remote, createdAtMs: time)
            let link = try TestLink(f, now: time, hello: hello)
            XCTAssertNoThrow(try prepare(f, link: link))
        }
        XCTAssertEqual(f.blobs.writes, 2); XCTAssertEqual(f.keys.creations, 1)
    }
    func testLockedReadKeyRotationOrExternalCiphertextInvalidatesWithoutWrites() throws {
        for failure in 0..<4 {
            let f = try fixture(), key = try XCTUnwrap(f.keys.value), previous = try XCTUnwrap(f.repo.state)
            switch failure {
            case 0: f.keys.failRead = true
            case 1: f.blobs.failReadAt = f.blobs.reads + 1
            case 2: f.keys.value = SymmetricKey(size: .bits256)
            default: f.blobs.value = try EncryptedFriendState.seal(previous.settingDiscoverable(true), key: key,
                localNodeId: f.owner.nodeId, ownFingerprint: f.owner.publicFingerprint)
            }
            let ciphertext = f.blobs.value
            XCTAssertThrowsError(try prepare(f)); XCTAssertNil(f.repo.state)
            XCTAssertEqual(f.blobs.value, ciphertext); XCTAssertEqual(f.blobs.writes, 2); XCTAssertEqual(f.keys.creations, 1)
            XCTAssertThrowsError(try prepare(f))
        }
    }
    func testMissingStorageHalfDoesNotCreateReplacement() throws {
        for keyMissing in [true, false] {
            let f = try fixture()
            if keyMissing { f.keys.value = nil } else { f.blobs.value = nil }
            XCTAssertThrowsError(try prepare(f)); XCTAssertNil(f.repo.state)
            XCTAssertEqual(f.blobs.writes, 2); XCTAssertEqual(f.keys.creations, 1)
        }
    }
    func testOversizedProfileRejectsInsteadOfTruncationAndKeepsIntent() throws {
        let f = try fixture(), original = f.repo.state, ciphertext = f.blobs.value
        XCTAssertThrowsError(try prepare(f, avatar: String(repeating: "a", count: 4_000)))
        XCTAssertEqual(f.repo.state, original); XCTAssertEqual(f.blobs.value, ciphertext)
        XCTAssertNoThrow(try prepare(f)); XCTAssertEqual(f.blobs.writes, 2)
    }
    func testUnsupportedProfileMissingIncomingIdAndSelfTargetRejectWithoutMutation() throws {
        let f = try fixture()
        XCTAssertThrowsError(try prepare(f, action: .profile))
        XCTAssertThrowsError(try prepare(f, action: .accept))
        let ownHello = try PacketCrypto.makeHello(identity: f.owner, createdAtMs: now)
        XCTAssertThrowsError(try TestLink(f, now: now, hello: ownHello))
        let state = try XCTUnwrap(f.repo.state)
        let link = try TestLink(f, now: now)
        XCTAssertThrowsError(try PreparedFriendshipPacket.make(.request, state: state, identity: f.owner,
            recipient: ownHello, candidate: link.candidate, pins: ContactBook(contacts: [pin(f.owner)]),
            ownAlias: alias, ownAvatarData: "", now: now))
        XCTAssertNotNil(f.repo.state); XCTAssertEqual(f.blobs.writes, 2)
    }
    func testPrepareWaitsForConcurrentBlockReadbackAndCannotEscapeBlockedState() throws {
        let f = try fixture(), committed = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let expected = try displayed(f)
        let attempted = DispatchSemaphore(value: 0), group = DispatchGroup(), results = NSMutableArray(), resultLock = NSLock()
        f.blobs.afterCommit = { committed.signal(); _ = release.wait(timeout: .now() + 5) }
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            do { _ = try f.repo.block(f.remote.nodeId); resultLock.lock(); results.add("blocked"); resultLock.unlock() }
            catch { resultLock.lock(); results.add("mutation-failed"); resultLock.unlock() }
        }
        XCTAssertEqual(committed.wait(timeout: .now() + 5), .success)
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            attempted.signal()
            do { _ = try self.prepare(f, expected: expected); resultLock.lock(); results.add("unexpected-packet"); resultLock.unlock() }
            catch { resultLock.lock(); results.add("prepare-rejected"); resultLock.unlock() }
        }
        XCTAssertEqual(attempted.wait(timeout: .now() + 5), .success); release.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(Set(results.compactMap { $0 as? String }), Set(["blocked", "prepare-rejected"]))
        XCTAssertEqual(f.repo.state?.records.first?.blocked, true)
        XCTAssertEqual(f.blobs.writes, 3); XCTAssertEqual(f.keys.creations, 1)
    }
}

extension PreparedFriendshipPacketTests {
    private final class TestTransport: FriendshipWriteTransport {
        let link: TestLink
        var frames: [Data] = []
        var replies: [(Bool) -> Void] = []
        var immediate = false
        var writing = false

        init(_ link: TestLink) { self.link = link }
        func activeGate() -> ContactConfirmationGate? { link.active() }

        func write(_ data: Data, reply: @escaping (Bool) -> Void) {
            guard (9...20).contains(data.count) else {
                XCTFail("Неверная длина короткого фрагмента: \(data.count)")
                reply(false)
                return
            }
            XCTAssertFalse(writing, "Вложенная запись фрагмента")
            writing = true
            defer { writing = false }
            frames.append(data)
            replies.append(reply)
            if immediate { reply(true) }
        }
    }

    private func driver(_ f: Fixture, _ transport: TestTransport,
                        action: FriendPacket.Action = .request) throws -> FriendshipWriteDriver {
        let link = transport.link
        let q = try transfer(f, link, RequestPins(f), action: action)
        return FriendshipWriteDriver(queue: q, transport: transport, now: { link.time })
    }

    func testDriverSendsRequestAndAcceptanceOneFramePerReply() throws {
        for action in [FriendPacket.Action.request, .accept] {
            let f = try fixture(), transport = TestTransport(try TestLink(f, now: now))
            if action == .accept {
                let pending = try pendingDecision(f)
                _ = try f.repo.accept(pending, identity: f.owner, contacts: RequestPins(f), ownerConfirmed: true, now: now)
            }
            let writes = f.blobs.writes, attempt = try driver(f, transport, action: action)
            var assembler = FrameAssembler(), assembled: Data?
            attempt.start()
            let first = try XCTUnwrap(transport.frames.first)
            let total = Int(first[5])
            XCTAssertGreaterThan(total, 1)
            for index in 0..<total {
                attempt.start()
                XCTAssertEqual(attempt.state, .waiting)
                XCTAssertEqual(transport.frames.count, index + 1)
                let frame = try XCTUnwrap(transport.frames.last)
                XCTAssertEqual(Int(frame[6]), index)
                XCTAssertNil(assembled)
                assembled = try assembler.receive(frame, now: 10)
                let reply = try XCTUnwrap(transport.replies.last)
                reply(true)
                reply(false)
            }
            XCTAssertEqual(attempt.state, .completed)
            XCTAssertNil(attempt.failure)
            XCTAssertNil(attempt.deadline)
            XCTAssertEqual(transport.frames.count, total)
            let received = try decode(XCTUnwrap(assembled), f)
            XCTAssertEqual(received.action, action)
            XCTAssertEqual(received.requestId, requestId)
            XCTAssertEqual(received.inviteToken, action == .request ? "peer-invite" : "")
            XCTAssertEqual(f.blobs.writes, writes)
        }
    }

    func testDriverSynchronousRepliesDoNotNestOrRepeatWrites() throws {
        let f = try fixture(), transport = TestTransport(try TestLink(f, now: now))
        transport.immediate = true
        let attempt = try driver(f, transport)
        attempt.start()
        attempt.start()
        XCTAssertEqual(attempt.state, .completed)
        let first = try XCTUnwrap(transport.frames.first)
        XCTAssertEqual(transport.frames.map { Int($0[6]) }, Array(0..<Int(first[5])))
    }

    func testDriverCancelledAttemptCannotAdvanceReplacementOnSameLink() throws {
        let f = try fixture(), transport = TestTransport(try TestLink(f, now: now))
        let old = try driver(f, transport)
        old.start()
        let stale = try XCTUnwrap(transport.replies.first)
        old.cancel()
        let replacement = try driver(f, transport)
        replacement.start()
        let current = try XCTUnwrap(transport.replies.last)
        stale(true)
        old.start()
        XCTAssertEqual(old.state, .cancelled)
        XCTAssertEqual(replacement.state, .waiting)
        XCTAssertEqual(transport.frames.count, 2)
        current(true)
        XCTAssertEqual(transport.frames.map { Int($0[6]) }, [0, 0, 1])
    }

    func testDriverRejectionAndDeadlineBothSuppressLateSuccess() throws {
        for rejected in [true, false] {
            let f = try fixture(), transport = TestTransport(try TestLink(f, now: now))
            let attempt = try driver(f, transport)
            attempt.start()
            let reply = try XCTUnwrap(transport.replies.first)
            if rejected { reply(false) }
            else { XCTAssertTrue(attempt.expire(now: try XCTUnwrap(attempt.deadline))) }
            reply(true)
            XCTAssertEqual(attempt.state, .failed)
            XCTAssertNotNil(attempt.failure)
            XCTAssertNil(attempt.deadline)
            XCTAssertEqual(transport.frames.count, 1)
        }
    }

    func testDriverBlockOrDisconnectWhileWaitingStopsAtFirstFrame() throws {
        for block in [true, false] {
            let f = try fixture(), transport = TestTransport(try TestLink(f, now: now))
            let attempt = try driver(f, transport)
            attempt.start()
            let reply = try XCTUnwrap(transport.replies.first)
            if block { _ = try f.repo.block(displayed(f), identity: f.owner, ownerConfirmed: true) }
            else { transport.link.connected = false }
            reply(true)
            transport.link.connected = true
            attempt.start()
            XCTAssertEqual(attempt.state, .cancelled)
            XCTAssertNotNil(attempt.failure)
            XCTAssertEqual(transport.frames.count, 1)
        }
    }

    func testDriverAndTransportDoNotKeepEachOtherAlive() throws {
        let f = try fixture()
        var transport: TestTransport? = TestTransport(try TestLink(f, now: now))
        var attempt: FriendshipWriteDriver? = try driver(f, XCTUnwrap(transport))
        weak var owner = attempt
        attempt?.start()
        let late = try XCTUnwrap(transport?.replies.first)
        attempt = nil
        XCTAssertNil(owner)
        late(true)
        XCTAssertEqual(transport?.frames.count, 1)
        let next = try driver(f, XCTUnwrap(transport))
        next.start()
        let response = try XCTUnwrap(transport?.replies.last)
        transport = nil
        response(true)
        XCTAssertEqual(next.state, .cancelled)
    }
}

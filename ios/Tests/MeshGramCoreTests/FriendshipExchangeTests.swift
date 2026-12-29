import Foundation
import XCTest
@testable import MeshGramCore

final class FriendshipExchangeTests: XCTestCase {
    private let now: Int64 = 1_800_000_000_000

    private final class Peer: ContactPinStorage {
        let identity = LocalIdentity()
        let keys = TestStateKeys()
        let blobs = TestStateBlobs()
        let alias: String
        let peerId = UUID()
        var gate = ContactConfirmationGate()
        var repo: FriendStateRepository
        private var contacts: [ConfirmedContact] = []

        init(_ alias: String) throws {
            self.alias = alias
            repo = FriendStateRepository(keys: keys, blobs: blobs, localNodeId: identity.nodeId,
                                         ownFingerprint: identity.publicFingerprint)
            try repo.initializeNew()
        }

        func read() throws -> [ConfirmedContact] { contacts }
        func add(_ contact: ConfirmedContact) throws -> ConfirmedContact {
            XCTAssertTrue(contacts.isEmpty)
            contacts.append(contact)
            return contact
        }

        func confirm(_ other: Peer, at time: Int64) throws {
            let hello = try PacketCrypto.makeHello(identity: other.identity, createdAtMs: time)
            try gate.observe(hello, peerId: other.peerId, localNodeId: identity.nodeId, nowMs: time)
            let candidate = try XCTUnwrap(gate.candidate(for: other.peerId))
            _ = try ContactPins.confirm(candidate, gate: gate, storage: self, confirmedAtMs: time)
        }

        @discardableResult
        func reopen() throws -> FriendState {
            repo = FriendStateRepository(keys: keys, blobs: blobs, localNodeId: identity.nodeId,
                                         ownFingerprint: identity.publicFingerprint)
            return try repo.load()
        }

        func receive(_ packet: SecureMessagePacket, at time: Int64) throws -> FriendState.Outcome {
            try repo.receiveFriendship(packet, identity: identity, pins: ContactPins.load(from: self),
                                       nearby: false, now: time).outcome
        }
    }

    // Transport acknowledgement and the receiver's decision are deliberately independent.
    private final class Link: FriendshipWriteTransport {
        let sender: Peer
        var assembler = FrameAssembler()
        var packet: Data?
        var count = 0

        init(_ sender: Peer) { self.sender = sender }
        func activeGate() -> ContactConfirmationGate? { sender.gate }
        func write(_ data: Data, reply: @escaping (Bool) -> Void) {
            do {
                XCTAssertNil(packet)
                XCTAssertLessThanOrEqual(data.count, 20)
                count += 1
                packet = try assembler.receive(data, now: 10)
                reply(true)
            } catch {
                XCTFail("Не удалось собрать фрагмент")
                reply(false)
            }
        }
    }

    private func send(_ action: FriendPacket.Action, from sender: Peer, to recipient: Peer) throws -> SecureMessagePacket {
        let record = try XCTUnwrap(sender.repo.state?.records.first)
        let candidate = try XCTUnwrap(sender.gate.candidate(for: recipient.peerId))
        let link = Link(sender)
        let clock = { [now] in now }
        let queue = try sender.repo.prepareFriendshipTransfer(action, expected: record, identity: sender.identity,
            candidate: candidate, contacts: sender, ownAlias: sender.alias, frameKey: 123,
            maximumWriteLength: 20, now: clock, activeGate: link.activeGate)
        let driver = FriendshipWriteDriver(queue: queue, transport: link, now: clock)
        driver.start()
        XCTAssertEqual(driver.state, .completed)
        XCTAssertNil(driver.failure)
        XCTAssertGreaterThan(link.count, 1)
        return try JSONDecoder().decode(SecureMessagePacket.self, from: XCTUnwrap(link.packet))
    }

    private func request(from sender: Peer, invitedBy issuer: Peer) throws -> FriendRecord {
        let code = try issuer.repo.issueInviteCode(identity: issuer.identity, alias: issuer.alias,
                                                   ownerConfirmed: true, now: now)
        let prompt = try FriendInviteRequestPrompt(code, identity: sender.identity,
                                                   pins: ContactPins.load(from: sender), now: now)
        let result = try sender.repo.requestFromInvite(code, prompt: prompt, ownerConfirmed: true,
            identity: sender.identity, contacts: sender, now: now)
        XCTAssertEqual(result.outcome, .changed)
        return try XCTUnwrap(result.state.records.first)
    }

    private func pending() throws -> (Peer, Peer, SecureMessagePacket) {
        let sender = try Peer("Анна"), issuer = try Peer("Борис")
        try sender.confirm(issuer, at: now)
        try issuer.confirm(sender, at: now)
        _ = try request(from: sender, invitedBy: issuer)
        let packet = try send(.request, from: sender, to: issuer)
        XCTAssertEqual(issuer.repo.state?.records.count, 0)
        return (sender, issuer, packet)
    }

    func testExchangeNeedsExplicitConsentAndSurvivesReopeningBothStores() throws {
        let (sender, issuer, packet) = try pending()
        let outgoing = try XCTUnwrap(sender.reopen().records.first?.outgoingId)
        XCTAssertEqual(try issuer.receive(packet, at: now), .changed)
        let received = try issuer.reopen()
        XCTAssertTrue(received.inviteToken.isEmpty)
        let incoming = try XCTUnwrap(received.records.first)
        XCTAssertEqual(incoming.incomingId, outgoing)
        XCTAssertEqual(incoming.alias, sender.alias)
        XCTAssertFalse(incoming.accepted)
        let writes = issuer.blobs.writes
        XCTAssertThrowsError(try issuer.repo.accept(incoming, identity: issuer.identity, contacts: issuer,
                                                    ownerConfirmed: false, now: now))
        XCTAssertThrowsError(try send(.accept, from: issuer, to: sender)) {
            XCTAssertEqual($0 as? ConsentError, .unauthorized)
        }
        XCTAssertEqual(issuer.blobs.writes, writes)
        let decision = try issuer.repo.accept(incoming, identity: issuer.identity, contacts: issuer,
                                               ownerConfirmed: true, now: now)
        XCTAssertEqual(decision.outcome, .changed)
        let answer = try send(.accept, from: issuer, to: sender)
        XCTAssertEqual(sender.repo.state?.records.first?.accepted, false)
        XCTAssertEqual(try sender.receive(answer, at: now), .changed)
        for (local, remote) in [(sender, issuer), (issuer, sender)] {
            let state = try local.reopen()
            XCTAssertEqual(state.records.count, 1)
            XCTAssertTrue(state.isFriend(remote.identity.nodeId, fingerprint: remote.identity.publicFingerprint))
            XCTAssertEqual(state.records.first?.alias, remote.alias)
            XCTAssertEqual(local.keys.creations, 1)
        }
    }

    func testExchangeRevokedInviteRejectsAlreadyAssembledRequest() throws {
        let (_, issuer, packet) = try pending()
        _ = try issuer.repo.revokeInvite()
        let writes = issuer.blobs.writes
        XCTAssertEqual(try issuer.receive(packet, at: now), .rejected)
        XCTAssertEqual(issuer.blobs.writes, writes)
        XCTAssertTrue(try issuer.reopen().records.isEmpty)
    }

    private func pendingAnswer() throws -> (Peer, Peer, FriendRecord, SecureMessagePacket) {
        let (sender, issuer, packet) = try pending()
        let outgoing = try XCTUnwrap(sender.repo.state?.records.first)
        XCTAssertEqual(try issuer.receive(packet, at: now), .changed)
        let incoming = try XCTUnwrap(issuer.repo.state?.records.first)
        let accepted = try issuer.repo.accept(incoming, identity: issuer.identity, contacts: issuer,
                                              ownerConfirmed: true, now: now)
        XCTAssertEqual(accepted.outcome, .changed)
        let answer = try send(.accept, from: issuer, to: sender)
        return (sender, issuer, outgoing, answer)
    }

    func testExchangeBlockBeforeDeliveryRejectsAnswerAcrossReopening() throws {
        let (sender, issuer, outgoing, answer) = try pendingAnswer()
        let remote = try issuer.reopen()
        XCTAssertTrue(remote.isFriend(sender.identity.nodeId, fingerprint: sender.identity.publicFingerprint))
        let blocked = try sender.repo.block(outgoing, identity: sender.identity, ownerConfirmed: true)
        XCTAssertEqual(blocked.outcome, .changed)
        let record = try XCTUnwrap(blocked.state.records.first)
        XCTAssertTrue(record.blocked)
        XCTAssertFalse(record.accepted)
        XCTAssertNil(record.outgoingId)
        XCTAssertTrue(record.outgoingInviteToken.isEmpty)
        let writes = sender.blobs.writes
        XCTAssertEqual(try sender.receive(answer, at: now + 1), .rejected)
        XCTAssertEqual(try sender.reopen(), blocked.state)
        XCTAssertEqual(try sender.receive(answer, at: now + 2), .rejected)
        XCTAssertEqual(sender.blobs.writes, writes)
        XCTAssertEqual(try sender.reopen(), blocked.state)
        XCTAssertEqual(try issuer.reopen(), remote)
    }

    func testExchangeAnswerBeforeBlockRequiresFreshConfirmationAndReplayCannotRestoreFriendship() throws {
        let (sender, issuer, outgoing, answer) = try pendingAnswer()
        XCTAssertEqual(try sender.receive(answer, at: now + 1), .changed)
        let accepted = try sender.reopen()
        XCTAssertTrue(accepted.isFriend(issuer.identity.nodeId, fingerprint: issuer.identity.publicFingerprint))
        let writes = sender.blobs.writes
        XCTAssertEqual(try sender.repo.block(outgoing, identity: sender.identity, ownerConfirmed: true).outcome, .rejected)
        XCTAssertEqual(sender.blobs.writes, writes)
        XCTAssertEqual(try sender.reopen(), accepted)
        let current = try XCTUnwrap(accepted.records.first)
        let blocked = try sender.repo.block(current, identity: sender.identity, ownerConfirmed: true)
        XCTAssertEqual(blocked.outcome, .changed)
        XCTAssertEqual(try sender.reopen().records.first?.blocked, true)
        XCTAssertEqual(try sender.receive(answer, at: now + 2), .rejected)
        XCTAssertEqual(sender.blobs.writes, writes + 1)
        XCTAssertEqual(try sender.reopen(), blocked.state)
        XCTAssertTrue(try issuer.reopen().isFriend(sender.identity.nodeId, fingerprint: sender.identity.publicFingerprint))
    }

    func testExchangeDelayedAnswerCannotAcceptReplacementRequest() throws {
        let (sender, issuer, old, answer) = try pendingAnswer()
        _ = try sender.repo.cancelLocalRequest(old, identity: sender.identity, ownerConfirmed: true)
        let replacement = try request(from: sender, invitedBy: issuer)
        XCTAssertNotEqual(old.outgoingId, replacement.outgoingId)
        let writes = sender.blobs.writes
        XCTAssertEqual(try sender.receive(answer, at: now + 1), .rejected)
        XCTAssertEqual(sender.blobs.writes, writes)
        XCTAssertEqual(try sender.reopen().records, [replacement])
        XCTAssertFalse(replacement.accepted)
    }

    func testExchangeFailedSavePreservesInvitationAndRetryCreatesOnlyOneRequest() throws {
        let (_, issuer, packet) = try pending()
        let prior = try XCTUnwrap(issuer.repo.state)
        let writes = issuer.blobs.writes
        issuer.blobs.failBefore = true
        XCTAssertThrowsError(try issuer.receive(packet, at: now))
        XCTAssertNil(issuer.repo.state)
        issuer.blobs.failBefore = false
        XCTAssertEqual(try issuer.reopen(), prior)
        XCTAssertFalse(prior.inviteToken.isEmpty)
        XCTAssertEqual(try issuer.receive(packet, at: now + 1), .changed)
        XCTAssertEqual(try issuer.receive(packet, at: now + 2), .ignored)
        let saved = try issuer.reopen()
        XCTAssertTrue(saved.inviteToken.isEmpty)
        XCTAssertEqual(saved.records.count, 1)
        XCTAssertFalse(try XCTUnwrap(saved.records.first).accepted)
        XCTAssertEqual(issuer.blobs.writes, writes + 1)
    }
}

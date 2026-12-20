import CryptoKit
import Foundation
import XCTest
@testable import MeshGramCore

final class IssuedFriendInviteTests: XCTestCase {
    private let owner = LocalIdentity()
    private let keys = TestStateKeys()
    private let blobs = TestStateBlobs()
    private let now: Int64 = 1_800_000_000_000

    private func repository() -> FriendStateRepository {
        FriendStateRepository(keys: keys, blobs: blobs, localNodeId: owner.nodeId,
                              ownFingerprint: owner.publicFingerprint)
    }

    private func initialized() throws -> FriendStateRepository {
        let repo = repository()
        try repo.initializeNew()
        return repo
    }

    private func issue(_ repo: FriendStateRepository, time: Int64? = nil) throws -> HelloPacket {
        let date = time ?? now
        let code = try repo.issueInviteCode(identity: owner, alias: "Владелец", ownerConfirmed: true, now: date)
        return try FriendInviteCodec.parse(code, localNodeId: "test-recipient", pins: ContactBook(), now: date)
    }

    private func request(_ invite: HelloPacket, to repo: FriendStateRepository, at time: Int64) throws -> FriendState.Transition {
        let peer = LocalIdentity()
        let pin = ConfirmedContact(version: 1, nodeId: peer.nodeId,
            encryptionPublicKey: peer.encryptionKey.publicKey.derRepresentation.base64EncodedString(),
            signingPublicKey: peer.signingKey.publicKey.derRepresentation.base64EncodedString(),
            fingerprint: peer.publicFingerprint, confirmedAtMs: time)
        let packet = try FriendPacket(action: .request, requestId: UUID().uuidString.lowercased(),
                                      alias: "Получатель", inviteToken: invite.frameId)
        // The trusted owner fingerprint comes from the fixture, not the invitation.
        let sealed = try PacketCrypto.encrypt(JSONEncoder().encode(packet), identity: peer, recipient: invite,
            trustedNodeId: owner.nodeId, trustedFingerprint: owner.publicFingerprint, createdAtMs: time)
        return try repo.receiveFriendship(sealed, identity: owner, pins: ContactBook(contacts: [pin]),
                                          nearby: false, now: time)
    }

    func testCodeMatchesRestoredPrivateStateAndConsumesOnceWithoutAccepting() throws {
        let repo = try initialized(), invite = try issue(repo)
        let fresh = repository(), saved = try fresh.load()
        XCTAssertEqual(invite.originNodeId, owner.nodeId)
        XCTAssertEqual(invite.fingerprint, owner.publicFingerprint)
        XCTAssertEqual(invite.alias, "Владелец")
        XCTAssertEqual(saved.inviteToken, invite.frameId)
        XCTAssertEqual(saved.inviteExpiresAtMs, now + FriendInviteCodec.lifetimeMs)
        XCTAssertFalse(saved.discoverable)
        XCTAssertTrue(saved.records.isEmpty)
        let result = try request(invite, to: fresh, at: now + 1)
        XCTAssertEqual(result.outcome, .changed)
        XCTAssertFalse(try XCTUnwrap(result.state.records.first).accepted)
        XCTAssertEqual(result.state.inviteToken, "")
        XCTAssertEqual(try request(invite, to: fresh, at: now + 2).outcome, .rejected)
        XCTAssertEqual(try repository().load(), result.state)
    }

    func testReissueAtSameInstantReplacesPreviousTokenAndRevocationPersists() throws {
        let repo = try initialized(), first = try issue(repo), second = try issue(repo)
        XCTAssertNotEqual(first.frameId, second.frameId)
        let fresh = repository()
        XCTAssertEqual(try fresh.load().inviteToken, second.frameId)
        XCTAssertEqual(try request(first, to: fresh, at: now).outcome, .rejected)
        XCTAssertEqual(fresh.state?.inviteToken, second.frameId)
        _ = try fresh.revokeInvite()
        XCTAssertEqual(try request(second, to: fresh, at: now).outcome, .rejected)
        XCTAssertEqual(try repository().load().inviteToken, "")
    }

    func testExpiryIsExclusiveAtAdmission() throws {
        let repo = try initialized(), invite = try issue(repo)
        let expiry = now + FriendState.inviteLifetimeMs
        XCTAssertEqual(try request(invite, to: repo, at: expiry).outcome, .rejected)
        XCTAssertEqual(blobs.writes, 2)
        let other = try issue(repo, time: expiry)
        XCTAssertEqual(try request(other, to: repo, at: expiry + FriendState.inviteLifetimeMs - 1).outcome, .changed)
    }

    func testNoImplicitInitializationOrConsent() throws {
        let repo = repository()
        XCTAssertThrowsError(try issue(repo))
        XCTAssertEqual(keys.creations, 0)
        XCTAssertEqual(blobs.writes, 0)
        try repo.initializeNew()
        let current = try issue(repo), before = blobs.value
        XCTAssertThrowsError(try repo.issueInviteCode(identity: owner, alias: "Test", ownerConfirmed: false, now: now))
        XCTAssertEqual(blobs.value, before)
        XCTAssertEqual(repo.state?.inviteToken, current.frameId)
        XCTAssertEqual(blobs.writes, 2)
    }

    func testDifferentNodeOrChangedKeysCannotIssue() throws {
        let repo = try initialized()
        let differentNode = LocalIdentity(encryptionKey: owner.encryptionKey, signingKey: owner.signingKey)
        for stranger in [differentNode, LocalIdentity(nodeId: owner.nodeId)] {
            XCTAssertThrowsError(try repo.issueInviteCode(identity: stranger, alias: "Test", ownerConfirmed: true, now: now))
        }
        XCTAssertEqual(blobs.writes, 1)
        XCTAssertEqual(repo.state?.inviteToken, "")
    }

    func testBadAliasAndOverflowPreserveActiveCode() throws {
        let repo = try initialized(), original = try issue(repo), before = blobs.value
        XCTAssertThrowsError(try repo.issueInviteCode(identity: owner, alias: "a|b", ownerConfirmed: true, now: now))
        XCTAssertThrowsError(try issue(repo, time: .max))
        XCTAssertEqual(repo.state?.inviteToken, original.frameId)
        XCTAssertEqual(blobs.value, before)
        XCTAssertEqual(blobs.writes, 2)
    }

    func testFailedCommitReturnsNoCodeAndPreservesPreviousInvitation() throws {
        let repo = try initialized(), original = try issue(repo), before = blobs.value
        blobs.failBefore = true
        XCTAssertThrowsError(try repo.issueInviteCode(identity: owner, alias: "Test", ownerConfirmed: true, now: now))
        XCTAssertNil(repo.state)
        XCTAssertEqual(blobs.value, before)
        XCTAssertEqual(try repository().load().inviteToken, original.frameId)
    }

    func testFailedReadbackReturnsNoCodeEvenWhenWriteSucceeded() throws {
        let repo = try initialized()
        blobs.afterCommit = { [blobs] in blobs.failReadAt = blobs.reads + 1 }
        defer { blobs.afterCommit = nil }
        XCTAssertThrowsError(try repo.issueInviteCode(identity: owner, alias: "Test", ownerConfirmed: true, now: now))
        XCTAssertNil(repo.state)
        XCTAssertEqual(blobs.writes, 2)
        XCTAssertFalse(try repository().load().inviteToken.isEmpty)
    }

    func testChangedBaselineCannotBeOverwrittenByStaleIssuer() throws {
        let stale = try initialized(), current = repository()
        try current.load()
        let issued = try issue(current)
        XCTAssertThrowsError(try issue(stale))
        XCTAssertNil(stale.state)
        XCTAssertEqual(blobs.writes, 2)
        XCTAssertEqual(try repository().load().inviteToken, issued.frameId)
    }
}

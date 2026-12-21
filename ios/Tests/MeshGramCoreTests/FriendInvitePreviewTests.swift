import CryptoKit
import Foundation
import XCTest
@testable import MeshGramCore

final class FriendInvitePreviewTests: XCTestCase {
    private let local = LocalIdentity()
    private let peer = LocalIdentity()
    private let now: Int64 = 1_800_000_000_000

    private func code(_ owner: LocalIdentity, at time: Int64? = nil) throws -> String {
        try FriendInviteCodec.make(identity: owner, token: "preview-test-12345678",
                                   alias: "Участник", createdAtMs: time ?? now)
    }

    private func preview(_ raw: String, pins: ContactBook = ContactBook(),
                         at time: Int64? = nil) throws -> FriendInvitePreview {
        try FriendInvitePreview(raw, localNodeId: local.nodeId, localFingerprint: local.publicFingerprint,
                                pins: pins, now: time ?? now)
    }

    func testUnknownSignerOnlySuppliesDisplayFields() throws {
        let pins = ContactBook()
        let value = try preview(code(peer), pins: pins)
        XCTAssertEqual(value.alias, "Участник")
        XCTAssertEqual(value.nodeId, peer.nodeId)
        XCTAssertEqual(value.fingerprint, peer.publicFingerprint)
        XCTAssertEqual(value.expiresAtMs, now + FriendInviteCodec.lifetimeMs)
        XCTAssertFalse(value.matchesSavedKeys)
        XCTAssertTrue(pins.contacts.isEmpty)
    }

    func testMatchingKeysAreRecognizedButChangedKeysAreNotDisplayed() throws {
        let contact = ConfirmedContact(version: 1, nodeId: peer.nodeId,
            encryptionPublicKey: peer.encryptionKey.publicKey.derRepresentation.base64EncodedString(),
            signingPublicKey: peer.signingKey.publicKey.derRepresentation.base64EncodedString(),
            fingerprint: peer.publicFingerprint, confirmedAtMs: now)
        let pins = try ContactBook(contacts: [contact])
        XCTAssertTrue(try preview(code(peer), pins: pins).matchesSavedKeys)
        XCTAssertThrowsError(try preview(code(LocalIdentity(nodeId: peer.nodeId)), pins: pins))
        XCTAssertEqual(pins.contacts, [contact])
    }

    func testOwnNodeAndOwnKeysAreRejected() throws {
        XCTAssertThrowsError(try preview(code(local)))
        XCTAssertThrowsError(try preview(code(LocalIdentity(nodeId: local.nodeId))))
        let otherNode = LocalIdentity(nodeId: peer.nodeId, encryptionKey: local.encryptionKey,
                                      signingKey: local.signingKey)
        XCTAssertThrowsError(try preview(code(otherNode)))
    }

    func testExpiryIsExclusiveAndOverflowCannotExtendIt() throws {
        let raw = try code(peer)
        let expiry = now + FriendInviteCodec.lifetimeMs
        XCTAssertNoThrow(try preview(raw, at: expiry - 1))
        XCTAssertThrowsError(try preview(raw, at: expiry))
        XCTAssertThrowsError(try preview(raw, at: expiry + 1))
        let latest = try code(peer, at: .max)
        XCTAssertThrowsError(try preview(latest, at: .max))
    }

    func testMalformedAndOversizedInputHasNoPreview() throws {
        XCTAssertThrowsError(try preview("не приглашение"))
        XCTAssertThrowsError(try preview(String(repeating: "я", count: FriendInviteCodec.maximumInputBytes)))
        let raw = try code(peer)
        XCTAssertThrowsError(try preview(String(raw.dropLast(5))))
    }
}

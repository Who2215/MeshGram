import CryptoKit
import Foundation
import XCTest
@testable import MeshGramCore

final class FriendInviteCodecTests: XCTestCase {
    private let now: Int64 = 1_800_000_000_000
    private let token = "invite-token-1234567890"
    private let local = "recipient-local-node"
    private func make(_ identity: LocalIdentity = LocalIdentity(), time: Int64? = nil, alias: String = "Test peer") throws -> String {
        try FriendInviteCodec.make(identity: identity, token: token, alias: alias, createdAtMs: time ?? now)
    }
    private func parse(_ code: String, pins: ContactBook = ContactBook(), time: Int64? = nil) throws -> HelloPacket {
        try FriendInviteCodec.parse(code, localNodeId: local, pins: pins, now: time ?? now)
    }
    private func bytes(_ code: String) -> Data {
        let body = String(code.dropFirst(FriendInviteCodec.prefix.count))
        return Data(base64Encoded: body.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - body.count % 4) % 4))!
    }
    private func code(_ data: Data) -> String {
        FriendInviteCodec.prefix + data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private func changed(_ values: [String: Any], identity: LocalIdentity = LocalIdentity(), resign: Bool = true) throws -> String {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes(make(identity))) as? [String: Any])
        for (key, value) in values { object[key] = value }
        if resign {
            let hello = try JSONDecoder().decode(HelloPacket.self, from: JSONSerialization.data(withJSONObject: object))
            object["signature"] = try identity.signingKey.signature(for: hello.signingBytes).derRepresentation.base64EncodedString()
        }
        return try code(JSONSerialization.data(withJSONObject: object))
    }
    private func pin(_ identity: LocalIdentity) -> ConfirmedContact {
        ConfirmedContact(version: 1, nodeId: identity.nodeId,
            encryptionPublicKey: identity.encryptionKey.publicKey.derRepresentation.base64EncodedString(),
            signingPublicKey: identity.signingKey.publicKey.derRepresentation.base64EncodedString(),
            fingerprint: identity.publicFingerprint, confirmedAtMs: now)
    }

    func testMakerUsesAndroidTokenAndNonBroadcastProfileWithoutChangingRadioDefaults() throws {
        let owner = LocalIdentity(), result = try make(owner), hello = try parse(result)
        XCTAssertEqual(hello.frameId, token); XCTAssertEqual(hello.originNodeId, owner.nodeId)
        XCTAssertEqual(hello.relayNodeId, owner.nodeId); XCTAssertEqual(hello.maxHops, 0); XCTAssertEqual(hello.hops, 0)
        XCTAssertEqual(hello.profileVersion, 2); XCTAssertEqual(hello.discoverable, false); XCTAssertEqual(hello.avatarData, "")
        XCTAssertEqual(hello.alias, "Test peer"); XCTAssertLessThan(result.utf8.count, 4000)
        XCTAssertFalse(result.contains("=")); XCTAssertFalse(result.contains("\n"))
        let radio = try PacketCrypto.makeHello(identity: owner, createdAtMs: now)
        XCTAssertEqual(radio.maxHops, 1); XCTAssertNotEqual(radio.frameId, token)
        XCTAssertThrowsError(try PacketCrypto.makeHello(identity: owner, createdAtMs: now, maxHops: 0))
    }
    func testRawAndExactAndroidAppAndWebLinksRoundTrip() throws {
        let raw = try make(), escaped = raw.replacingOccurrences(of: ":", with: "%3A")
        for input in [" \n" + raw + "\n", "meshgram://friend?friend_invite=" + escaped,
                      "meshgram://friend/?friend_invite=" + raw,
                      "https://who2215.github.io/MeshGram/?friend_invite=" + escaped,
                      "https://who2215.github.io/MeshGram?friend_invite=" + escaped] {
            XCTAssertEqual(try parse(input).frameId, token)
        }
    }
    func testAmbiguousOrForeignLinksAreRejectedWithoutFollowingThem() throws {
        let raw = try make()
        for input in ["http://who2215.github.io/MeshGram/?friend_invite=", "https://evil.invalid/MeshGram/?friend_invite=",
                      "https://who2215.github.io.evil.invalid/MeshGram/?friend_invite=",
                      "https://user@who2215.github.io/MeshGram/?friend_invite=",
                      "https://who2215.github.io:443/MeshGram/?friend_invite=",
                      "https://who2215.github.io/MeshGram/other?friend_invite=",
                      "https://who2215.github.io/%4DeshGram/?friend_invite=", "meshgram://friend/other?friend_invite="] {
            XCTAssertThrowsError(try parse(input + raw))
        }
        for suffix in ["#fragment", "&friend_invite=" + raw, "&tracking=1"] {
            XCTAssertThrowsError(try parse("meshgram://friend?friend_invite=" + raw + suffix))
        }
        XCTAssertThrowsError(try parse("meshgram://friend?other=" + raw))
    }
    func testInputAndDecodedCodeAreBoundedBeforeCrypto() throws {
        for raw in ["", String(repeating: " ", count: 16_385), FriendInviteCodec.prefix + String(repeating: "A", count: 4000),
                    "https://who2215.github.io/MeshGram/?friend_invite=" + FriendInviteCodec.prefix + String(repeating: "A", count: 4000)] {
            XCTAssertThrowsError(try parse(raw))
        }
    }
    func testBase64URLRequiresCanonicalAlphabetLengthAndPadBits() throws {
        let valid = try make()
        for value in [valid + "=", valid + "+", valid + "/", valid + "%", valid + "\nX", FriendInviteCodec.prefix + "A"] {
            XCTAssertThrowsError(try parse(value))
        }
        var json = bytes(valid)
        while json.count % 3 == 0 { json.append(32) }
        let canonical = code(json), alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var noncanonical = Array(canonical)
        let index = try XCTUnwrap(alphabet.firstIndex(of: noncanonical.last!))
        noncanonical[noncanonical.count - 1] = alphabet[index ^ 1]
        XCTAssertEqual(try parse(canonical).frameId, token)
        XCTAssertThrowsError(try parse(String(noncanonical)))
    }
    func testMalformedJsonAndWrongTypesCannotBecomeInvitation() throws {
        for text in ["[]", "null", "{}", "{", "true", "\"hello\""] {
            XCTAssertThrowsError(try parse(code(Data(text.utf8))))
        }
        XCTAssertThrowsError(try parse(changed(["discoverable": "false"], resign: false)))
        XCTAssertThrowsError(try parse(changed(["maxHops": "0"], resign: false)))
    }
    func testResignedNonInvitationMetadataIsStillRejected() throws {
        let changes: [[String: Any]] = [["type": "OTHER"], ["profileVersion": 1], ["discoverable": true],
                                       ["hops": 1], ["maxHops": 1], ["relayNodeId": "different-node"],
                                       ["avatarData": "private-avatar"]]
        for change in changes {
            XCTAssertThrowsError(try parse(changed(change)))
        }
    }
    func testResignedMalformedNodeTokenAndAliasAreRejected() throws {
        let changes: [[String: Any]] = [["frameId": "short"], ["frameId": String(repeating: "a", count: 65)],
                                     ["frameId": "pipe|token-1234567890"], ["frameId": "space token-1234567890"],
                                     ["originNodeId": "short", "relayNodeId": "short"],
                                     ["alias": " "], ["alias": "name|other"], ["alias": "name\nother"],
                                     ["alias": String(repeating: "x", count: 33)]]
        for change in changes {
            XCTAssertThrowsError(try parse(changed(change)))
        }
    }
    func testMakerRejectsUnusableIdentityTokenProfileAndDate() throws {
        for node in ["short", " leading-node", "node|delimiter", "node\ncontrol", String(repeating: "n", count: 65)] {
            XCTAssertThrowsError(try make(LocalIdentity(nodeId: node)))
        }
        for token in ["", "short", String(repeating: "x", count: 65), "not ascii token-12345"] {
            XCTAssertThrowsError(try FriendInviteCodec.make(identity: LocalIdentity(), token: token, alias: "Peer", createdAtMs: now))
        }
        for date in [Int64(0), -1, .min] { XCTAssertThrowsError(try make(time: date)) }
        for alias in ["", " ", "bad|alias", "bad\talias", String(repeating: "x", count: 33)] {
            XCTAssertThrowsError(try make(alias: alias))
        }
    }
    func testUtf16ProfileLimitIsNotSwiftGraphemeCount() throws {
        let allowed = String(repeating: "\u{1F642}", count: 16)
        XCTAssertEqual(try parse(make(alias: allowed)).alias, allowed)
        XCTAssertThrowsError(try make(alias: allowed + "x"))
    }
    func testClockBoundsAreInclusiveAndOverflowSafe() throws {
        let raw = try make()
        XCTAssertNoThrow(try parse(raw, time: now + FriendInviteCodec.lifetimeMs))
        XCTAssertNoThrow(try parse(raw, time: now - 300_000))
        XCTAssertThrowsError(try parse(raw, time: now + FriendInviteCodec.lifetimeMs + 1))
        XCTAssertThrowsError(try parse(raw, time: now - 300_001))
        XCTAssertThrowsError(try parse(raw, time: 0)); XCTAssertThrowsError(try parse(raw, time: .min))
        XCTAssertThrowsError(try parse(raw, time: .max))
        XCTAssertThrowsError(try parse(changed(["createdAtMs": Int64.min])))
        XCTAssertThrowsError(try parse(changed(["createdAtMs": Int64.max])))
    }
    func testSelfInvitationAndChangedPinnedKeysAreRejected() throws {
        let owner = LocalIdentity(nodeId: local)
        XCTAssertThrowsError(try parse(make(owner)))
        let original = LocalIdentity(), rotated = LocalIdentity(nodeId: original.nodeId)
        let pins = try ContactBook(contacts: [pin(original)]), before = pins.contacts
        XCTAssertNoThrow(try parse(make(original), pins: pins))
        XCTAssertThrowsError(try parse(make(rotated), pins: pins))
        XCTAssertEqual(pins.contacts, before)
        XCTAssertEqual(try ContactBook(encoded: pins.encoded()).contacts, before)
    }
    func testUnknownSignedPeerDoesNotBecomeTrusted() throws {
        let pins = ContactBook(), original = pins.contacts
        let packet = try parse(make(), pins: pins)
        XCTAssertEqual(pins.match(nodeId: packet.originNodeId, fingerprint: packet.fingerprint), .unconfirmed)
        XCTAssertEqual(pins.contacts, original)
        XCTAssertEqual(try ContactBook(encoded: pins.encoded()).contacts, original)
    }
    func testTamperCannotReuseAValidSignature() throws {
        XCTAssertThrowsError(try parse(changed(["alias": "Tampered"], resign: false)))
        XCTAssertThrowsError(try parse(changed(["signature": Data(repeating: 1, count: 72).base64EncodedString()], resign: false)))
        XCTAssertThrowsError(try parse(changed(["fingerprint": String(repeating: "a", count: 64)], resign: false)))
    }
    func testKeyAndSignatureEncodingAndBudgetsAreStrict() throws {
        for field in ["encryptionPublicKey", "signingPublicKey", "signature"] {
            for value in ["", "not-base64", String(repeating: "A", count: 516), "QQ==\n"] {
                XCTAssertThrowsError(try parse(changed([field: value], resign: false)))
            }
        }
        XCTAssertThrowsError(try parse(changed(["signingPublicKey": Data(repeating: 1, count: 91).base64EncodedString()], resign: false)))
    }
    func testPublicSyntheticInviteForIndependentJceVerification() throws {
        let publicCode = try make(LocalIdentity(nodeId: "synthetic-interop-owner"), alias: "Public test \u{042F}")
        XCTAssertEqual(try parse(publicCode).frameId, token)
        // Public synthetic keys/token only; never export private keys or an owner's active invitation.
        print("MESHGRAM_INVITE_INTEROP_V1=" + publicCode)
    }
}

import CryptoKit
import Foundation

/// Stateless wire conversion only. Making a code does not persist or activate its token.
public enum FriendInviteCodec {
    public static let prefix = "meshgram:friend:v1:"
    public static let maximumInputBytes = 16_384
    public static let maximumCodeBytes = 3999
    public static let lifetimeMs: Int64 = 24 * 60 * 60 * 1000

    public static func make(identity: LocalIdentity, token: String, alias: String, createdAtMs: Int64) throws -> String {
        func packet(signature: String) -> HelloPacket {
            HelloPacket(type: "HELLO_V1", frameId: token, originNodeId: identity.nodeId,
                relayNodeId: identity.nodeId, hops: 0, maxHops: 0, createdAtMs: createdAtMs,
                alias: alias, encryptionPublicKey: identity.encryptionKey.publicKey.derRepresentation.base64EncodedString(),
                signingPublicKey: identity.signingKey.publicKey.derRepresentation.base64EncodedString(),
                fingerprint: identity.publicFingerprint, signature: signature,
                avatarData: "", profileVersion: 2, discoverable: false)
        }
        let unsigned = packet(signature: "")
        try validateFields(unsigned, now: createdAtMs)
        let signature = try identity.signingKey.signature(for: unsigned.signingBytes).derRepresentation.base64EncodedString()
        let code = prefix + base64URL(try JSONEncoder().encode(packet(signature: signature)))
        guard code.utf8.count <= maximumCodeBytes else { throw MeshProtocolError.invalidFrame }
        return code
    }

    /// A valid signature is not owner trust. The caller must separately confirm keys and consent.
    public static func parse(_ raw: String, localNodeId: String, pins: ContactBook, now: Int64) throws -> HelloPacket {
        guard raw.utf8.count <= maximumInputBytes, !localNodeId.isEmpty else { throw MeshProtocolError.invalidFrame }
        let code = try normalize(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard code.utf8.count <= maximumCodeBytes, code.hasPrefix(prefix) else { throw MeshProtocolError.invalidFrame }
        let encoded = String(code.dropFirst(prefix.count))
        guard !encoded.isEmpty, encoded.utf8.allSatisfy(isURLByte), encoded.count % 4 != 1 else {
            throw MeshProtocolError.invalidFrame
        }
        let padded = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), base64URL(data) == encoded else { throw MeshProtocolError.invalidFrame }
        let packet = try JSONDecoder().decode(HelloPacket.self, from: data)
        try validateFields(packet, now: now)
        guard packet.originNodeId != localNodeId else { throw MeshProtocolError.untrustedPeer }
        try canonicalBase64(packet.encryptionPublicKey, maximum: 512)
        try canonicalBase64(packet.signingPublicKey, maximum: 512)
        try canonicalBase64(packet.signature, maximum: 128)
        try PacketCrypto.verifyHello(packet)
        if let known = pins.contacts.first(where: { $0.nodeId == packet.originNodeId }) {
            guard known.fingerprint == packet.fingerprint,
                  known.encryptionPublicKey == packet.encryptionPublicKey,
                  known.signingPublicKey == packet.signingPublicKey else { throw MeshProtocolError.untrustedPeer }
        }
        return packet
    }

    private static func validateFields(_ packet: HelloPacket, now: Int64) throws {
        let age = now.subtractingReportingOverflow(packet.createdAtMs)
        guard now > 0, packet.createdAtMs > 0, !age.overflow,
              age.partialValue >= -300_000, age.partialValue <= lifetimeMs,
              packet.type == "HELLO_V1", packet.profileVersion == 2, packet.discoverable == false,
              packet.hops == 0, packet.maxHops == 0, packet.relayNodeId == packet.originNodeId,
              (packet.avatarData ?? "").isEmpty,
              (8...64).contains(packet.originNodeId.utf16.count), packet.originNodeId.utf8.count <= 128,
              packet.originNodeId == packet.originNodeId.trimmingCharacters(in: .whitespacesAndNewlines),
              !packet.originNodeId.contains("|"), packet.originNodeId.rangeOfCharacter(from: .controlCharacters) == nil,
              (16...64).contains(packet.frameId.utf8.count), packet.frameId.utf8.allSatisfy(isURLByte),
              !packet.alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, packet.alias.utf16.count <= 32,
              !packet.alias.contains("|"), packet.alias.rangeOfCharacter(from: .controlCharacters) == nil,
              packet.fingerprint.utf8.count == 64,
              packet.fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw MeshProtocolError.invalidIdentity
        }
    }

    private static func normalize(_ value: String) throws -> String {
        if value.hasPrefix(prefix) { return value }
        guard let url = URLComponents(string: value), url.user == nil, url.password == nil,
              url.port == nil, url.fragment == nil else { throw MeshProtocolError.invalidFrame }
        let app = url.scheme?.lowercased() == "meshgram" && url.host?.lowercased() == "friend"
            && (url.percentEncodedPath.isEmpty || url.percentEncodedPath == "/")
        let web = url.scheme == "https" && url.host?.lowercased() == "who2215.github.io"
            && (url.percentEncodedPath == "/MeshGram" || url.percentEncodedPath == "/MeshGram/")
        guard app || web, let query = url.queryItems, query.count == 1,
              query[0].name == "friend_invite", let code = query[0].value,
              code.hasPrefix(prefix) else { throw MeshProtocolError.invalidFrame }
        return code
    }

    private static func isURLByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    private static func canonicalBase64(_ value: String, maximum: Int) throws {
        guard value.utf8.count <= maximum, let data = Data(base64Encoded: value), !data.isEmpty,
              data.base64EncodedString() == value else { throw MeshProtocolError.invalidIdentity }
    }
}

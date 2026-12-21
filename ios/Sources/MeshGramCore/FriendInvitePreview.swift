import Foundation

/// Display data only: never retain the signed code, token or keys for a later request.
public struct FriendInvitePreview: Sendable {
    public let alias: String
    public let nodeId: String
    public let fingerprint: String
    public let matchesSavedKeys: Bool
    public let expiresAtMs: Int64

    public init(_ code: String, localNodeId: String, localFingerprint: String,
                pins: ContactBook, now: Int64) throws {
        let packet = try FriendInviteCodec.parse(code, localNodeId: localNodeId, pins: pins, now: now)
        guard !localFingerprint.isEmpty, packet.fingerprint != localFingerprint else {
            throw MeshProtocolError.untrustedPeer
        }
        // Wire decoding accepts the exact boundary, but a request is already too late.
        let expiry = packet.createdAtMs.addingReportingOverflow(FriendInviteCodec.lifetimeMs)
        guard !expiry.overflow, now < expiry.partialValue else { throw ConsentError.expired }
        alias = packet.alias
        nodeId = packet.originNodeId
        fingerprint = packet.fingerprint
        matchesSavedKeys = pins.match(nodeId: packet.originNodeId, fingerprint: packet.fingerprint) == .confirmed
        expiresAtMs = expiry.partialValue
    }
}

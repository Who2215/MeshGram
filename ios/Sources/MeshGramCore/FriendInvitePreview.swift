import CryptoKit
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

/// Present this preview for a separate decision. Only the caller holds the input while the prompt is open.
public final class FriendInviteRequestPrompt {
    public let preview: FriendInvitePreview
    private let ownerNode: String
    private let ownerFingerprint: String
    private let lock = NSLock()
    private var pendingDigest: SHA256.Digest?

    public init(_ code: String, identity: LocalIdentity, pins: ContactBook, now: Int64) throws {
        let fingerprint = identity.publicFingerprint
        let value = try FriendInvitePreview(code, localNodeId: identity.nodeId, localFingerprint: fingerprint,
                                            pins: pins, now: now)
        guard value.matchesSavedKeys else { throw MeshProtocolError.untrustedPeer }
        preview = value
        ownerNode = identity.nodeId
        ownerFingerprint = fingerprint
        pendingDigest = SHA256.hash(data: Data(code.utf8))
    }

    public func cancel() {
        lock.lock(); defer { lock.unlock() }
        pendingDigest = nil
    }

    // Copies of the reference share one decision. Consume it before any fallible storage operation.
    func consume(_ code: String, identity: LocalIdentity, ownerConfirmed: Bool, now: Int64) throws {
        lock.lock(); defer { lock.unlock() }
        let digest = pendingDigest
        pendingDigest = nil
        guard let digest, ownerConfirmed, ownerNode == identity.nodeId, ownerFingerprint == identity.publicFingerprint,
              code.utf8.count <= FriendInviteCodec.maximumInputBytes,
              digest == SHA256.hash(data: Data(code.utf8)) else { throw ConsentError.unauthorized }
        guard now < preview.expiresAtMs else { throw ConsentError.expired }
    }
}

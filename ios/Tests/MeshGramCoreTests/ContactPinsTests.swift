import CryptoKit
import Foundation
import XCTest
@testable import MeshGramCore

final class ContactPinsTests: XCTestCase {
    private let time: Int64 = 1_700_000_000_000
    private let local = "local-iphone-test"
    private enum StorageFailure: Error { case locked }
    private final class Memory: ContactPinStorage {
        var records: [ConfirmedContact] = []
        var addCalls = 0
        var failRead = false
        var failAdd = false
        var failReadback = false
        func read() throws -> [ConfirmedContact] {
            if failRead || (failReadback && addCalls > 0) { throw StorageFailure.locked }
            return records
        }
        func add(_ contact: ConfirmedContact) throws -> ConfirmedContact {
            addCalls += 1
            if failAdd { throw StorageFailure.locked }
            if let existing = records.first(where: { $0.nodeId == contact.nodeId }) {
                guard existing.hasSameKeys(as: contact) else { throw ContactPinError.changedKey }
                return existing
            }
            records.append(contact)
            return contact
        }
    }
    private func observe(_ identity: LocalIdentity, gate: inout ContactConfirmationGate,
                         peer: UUID = UUID(), at: Int64? = nil) throws -> ContactConfirmationGate.Candidate {
        let hello = try PacketCrypto.makeHello(identity: identity, createdAtMs: at ?? time)
        try gate.observe(hello, peerId: peer, localNodeId: local, nowMs: time)
        return try XCTUnwrap(gate.candidate(for: peer))
    }
    private func confirm(_ candidate: ContactConfirmationGate.Candidate, gate: ContactConfirmationGate,
                         storage: Memory, at: Int64? = nil) throws -> ContactBook {
        try ContactPins.confirm(candidate, gate: gate, storage: storage, confirmedAtMs: at ?? time)
    }

    private func invite(_ sender: LocalIdentity, age: Int64 = 0) throws -> String {
        try FriendInviteCodec.make(identity: sender, token: UUID().uuidString,
                                   alias: "Гость", createdAtMs: time - age)
    }

    private func preview(_ code: String, pins: ContactBook = ContactBook()) throws -> FriendInvitePreview {
        try FriendInvitePreview(code, localNodeId: local, localFingerprint: LocalIdentity(nodeId: local).publicFingerprint,
                                pins: pins, now: time)
    }

    func testInvitationCannotServeAsItsOwnNearbyGreeting() throws {
        let sender = LocalIdentity(), storage = Memory(), peer = UUID()
        var gate = ContactConfirmationGate()
        let packet = try FriendInviteCodec.parse(invite(sender), localNodeId: local, pins: ContactBook(), now: time)
        let previous = try observe(sender, gate: &gate, peer: peer)
        XCTAssertThrowsError(try gate.observe(packet, peerId: peer, localNodeId: local, nowMs: time))
        XCTAssertNil(gate.candidate(for: peer))
        XCTAssertThrowsError(try confirm(previous, gate: gate, storage: storage))
        XCTAssertEqual(storage.addCalls, 0)
    }

    func testPublicLocalOnlyGreetingRemainsEligible() throws {
        let sender = LocalIdentity(), peer = UUID()
        var gate = ContactConfirmationGate()
        let hello = try PacketCrypto.makeHello(identity: sender, createdAtMs: time)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? [String: Any])
        fields["maxHops"] = 0
        fields["discoverable"] = true
        func packet() throws -> HelloPacket {
            try JSONDecoder().decode(HelloPacket.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let bytes = try packet().signingBytes
        fields["signature"] = try sender.signingKey.signature(for: bytes).derRepresentation.base64EncodedString()
        try gate.observe(packet(), peerId: peer, localNodeId: local, nowMs: time)
        XCTAssertEqual(gate.candidate(for: peer)?.fingerprint, sender.publicFingerprint)
    }

    func testPreviewOnlySelectsAndExplicitConfirmationPersistsExactMatch() throws {
        let sender = LocalIdentity(), storage = Memory(), empty = ContactBook()
        var gate = ContactConfirmationGate()
        let code = try invite(sender, age: 3_600_000)
        let view = try preview(code)
        XCTAssertNil(gate.candidate(matching: view, pins: empty, nowMs: time))
        _ = try observe(LocalIdentity(), gate: &gate)
        let candidate = try observe(sender, gate: &gate)
        XCTAssertEqual(gate.candidate(matching: view, pins: empty, nowMs: time), candidate)
        XCTAssertEqual(storage.addCalls, 0)
        let saved = try ContactPins.confirm(candidate, gate: gate, storage: storage, confirmedAtMs: time, matching: view)
        XCTAssertEqual(saved.match(nodeId: view.nodeId, fingerprint: view.fingerprint), .confirmed)
        XCTAssertNil(gate.candidate(matching: view, pins: saved, nowMs: time))
        XCTAssertNil(gate.candidate(matching: try preview(code, pins: saved), pins: empty, nowMs: time))
        XCTAssertThrowsError(try ContactPins.confirm(candidate, gate: gate, storage: storage, confirmedAtMs: time, matching: view))
        XCTAssertEqual(storage.addCalls, 1)
    }

    func testPreviewRejectsConflictingAndAmbiguousObservations() throws {
        let sender = LocalIdentity(), storage = Memory(), pins = ContactBook()
        let view = try preview(invite(sender))
        var gate = ContactConfirmationGate()
        let original = try observe(sender, gate: &gate)
        for conflict in [LocalIdentity(nodeId: sender.nodeId),
                         LocalIdentity(encryptionKey: sender.encryptionKey, signingKey: sender.signingKey), sender] {
            let other = try observe(conflict, gate: &gate)
            XCTAssertNil(gate.candidate(matching: view, pins: pins, nowMs: time))
            XCTAssertThrowsError(try ContactPins.confirm(original, gate: gate, storage: storage, confirmedAtMs: time, matching: view))
            gate.invalidate(other.peerId)
        }
        XCTAssertEqual(storage.addCalls, 0)
    }

    func testPreviewCannotReplaceKeysSavedWhileComparing() throws {
        let sender = LocalIdentity(), storage = Memory()
        var gate = ContactConfirmationGate(), otherGate = ContactConfirmationGate()
        let view = try preview(invite(sender))
        let candidate = try observe(sender, gate: &gate)
        XCTAssertEqual(gate.candidate(matching: view, pins: ContactBook(), nowMs: time), candidate)
        let changed = try observe(LocalIdentity(nodeId: sender.nodeId), gate: &otherGate)
        XCTAssertNil(otherGate.candidate(matching: view, pins: ContactBook(), nowMs: time))
        let existing = try confirm(changed, gate: otherGate, storage: storage)
        XCTAssertThrowsError(try ContactPins.confirm(candidate, gate: gate, storage: storage, confirmedAtMs: time, matching: view))
        XCTAssertEqual(storage.records, existing.contacts)
        XCTAssertEqual(storage.addCalls, 1)
    }

    func testPreviewRechecksExpiryObservationAndDisconnectAtConfirmation() throws {
        let sender = LocalIdentity(), storage = Memory(), pins = ContactBook()
        var gate = ContactConfirmationGate()
        let view = try preview(invite(sender, age: FriendInviteCodec.lifetimeMs - 1))
        let candidate = try observe(sender, gate: &gate)
        XCTAssertEqual(gate.candidate(matching: view, pins: pins, nowMs: time), candidate)
        XCTAssertThrowsError(try ContactPins.confirm(candidate, gate: gate, storage: storage, confirmedAtMs: time + 1, matching: view))
        let current = try preview(invite(sender))
        XCTAssertNil(gate.candidate(matching: current, pins: pins, nowMs: time + 900_001))
        let replacement = try observe(sender, gate: &gate, peer: candidate.peerId)
        XCTAssertThrowsError(try ContactPins.confirm(candidate, gate: gate, storage: storage, confirmedAtMs: time, matching: current))
        gate.invalidateAll()
        XCTAssertThrowsError(try ContactPins.confirm(replacement, gate: gate, storage: storage, confirmedAtMs: time, matching: current))
        XCTAssertEqual(storage.addCalls, 0)
    }

    func testCancelledPreviewDecisionCannotBeReplayedAfterReopening() throws {
        var gate = ContactConfirmationGate(), comparison = ContactConfirmationGate.Comparison()
        let sender = LocalIdentity(), storage = Memory(), view = try preview(invite(sender))
        let candidate = try observe(sender, gate: &gate)
        comparison.begin(candidate)
        let first = try XCTUnwrap(comparison.pending)
        comparison.cancel(first)
        XCTAssertNil(comparison.take(first, current: candidate))
        comparison.begin(candidate)
        let second = try XCTUnwrap(comparison.pending)
        XCTAssertNotEqual(first, second)
        comparison.cancel(first)
        XCTAssertNil(comparison.take(first, current: candidate))
        let accepted = try XCTUnwrap(comparison.take(second, current: candidate))
        XCTAssertNil(comparison.take(second, current: candidate))
        _ = try ContactPins.confirm(accepted, gate: gate, storage: storage, confirmedAtMs: time, matching: view)
        XCTAssertEqual(storage.addCalls, 1)
    }

    func testPreviewDecisionExpiresOnDisconnectOrReplacementEvenWithSameKeys() throws {
        var gate = ContactConfirmationGate(), comparison = ContactConfirmationGate.Comparison()
        let sender = LocalIdentity(), view = try preview(invite(sender)), pins = ContactBook()
        let original = try observe(sender, gate: &gate)
        comparison.begin(original)
        let disconnected = try XCTUnwrap(comparison.pending)
        gate.invalidate(original.peerId)
        XCTAssertNil(comparison.take(disconnected, current: gate.candidate(matching: view, pins: pins, nowMs: time)))
        XCTAssertNil(comparison.pending)
        let reconnected = try observe(sender, gate: &gate, peer: original.peerId)
        comparison.begin(reconnected)
        let old = try XCTUnwrap(comparison.pending)
        gate.invalidate(reconnected.peerId)
        let replacement = try observe(sender, gate: &gate)
        let current = gate.candidate(matching: view, pins: pins, nowMs: time)
        XCTAssertEqual(current, replacement)
        XCTAssertNil(comparison.take(old, current: current))
        XCTAssertNil(comparison.take(old, current: reconnected))
        XCTAssertNil(comparison.pending)
    }

    func testObservationDoesNotPersistWithoutExplicitConfirmation() throws {
        let storage = Memory(); var gate = ContactConfirmationGate()
        let candidate = try observe(LocalIdentity(), gate: &gate)
        XCTAssertTrue(try ContactPins.load(from: storage).contacts.isEmpty)
        XCTAssertNotNil(gate.candidate(for: candidate.peerId))
        XCTAssertEqual(storage.addCalls, 0)
    }
    func testExplicitConfirmationPersistsAndRestoresExactKeys() throws {
        let storage = Memory(); var gate = ContactConfirmationGate()
        let identity = LocalIdentity(), candidate = try observe(identity, gate: &gate)
        let book = try confirm(candidate, gate: gate, storage: storage)
        let record = try XCTUnwrap(book.contacts.first)
        XCTAssertEqual(record.nodeId, identity.nodeId)
        XCTAssertEqual(record.fingerprint, identity.publicFingerprint)
        XCTAssertEqual(record.confirmedAtMs, time)
        XCTAssertEqual(try ContactBook(encoded: book.encoded()).contacts, book.contacts)
        XCTAssertEqual(try ContactPins.load(from: storage).contacts, book.contacts)
    }
    func testDuplicateConfirmationPreservesOriginalTimestamp() throws {
        let storage = Memory(); var gate = ContactConfirmationGate()
        let candidate = try observe(LocalIdentity(), gate: &gate)
        let original = try confirm(candidate, gate: gate, storage: storage)
        XCTAssertEqual(try confirm(candidate, gate: gate, storage: storage, at: time + 1).contacts, original.contacts)
        XCTAssertEqual(storage.records.count, 1)
    }
    func testChangedKeysCannotReplaceExistingPin() throws {
        let storage = Memory(); var gate = ContactConfirmationGate()
        let original = LocalIdentity(), peer = UUID()
        let first = try observe(original, gate: &gate, peer: peer)
        let book = try confirm(first, gate: gate, storage: storage)
        let changed = LocalIdentity(nodeId: original.nodeId)
        let next = try observe(changed, gate: &gate, peer: peer)
        XCTAssertThrowsError(try confirm(next, gate: gate, storage: storage))
        XCTAssertEqual(storage.addCalls, 1)
        XCTAssertEqual(storage.records, book.contacts)
        XCTAssertEqual(book.match(nodeId: original.nodeId, fingerprint: changed.publicFingerprint), .changed)
    }
    func testStopDisconnectAndRestartInvalidatePendingConfirmation() throws {
        let storage = Memory(); var gate = ContactConfirmationGate(); let peer = UUID(), identity = LocalIdentity()
        let old = try observe(identity, gate: &gate, peer: peer)
        gate.invalidate(peer)
        XCTAssertThrowsError(try confirm(old, gate: gate, storage: storage))
        let second = try observe(identity, gate: &gate, peer: peer)
        gate.invalidateAll()
        _ = try observe(identity, gate: &gate, peer: peer)
        XCTAssertThrowsError(try confirm(second, gate: gate, storage: storage))
        XCTAssertEqual(storage.addCalls, 0)
    }
    func testEvenSameKeyNewHelloInvalidatesOldSnapshot() throws {
        let storage = Memory(); var gate = ContactConfirmationGate(); let peer = UUID(), identity = LocalIdentity()
        let old = try observe(identity, gate: &gate, peer: peer)
        let new = try observe(identity, gate: &gate, peer: peer)
        XCTAssertNotEqual(old.id, new.id)
        XCTAssertThrowsError(try confirm(old, gate: gate, storage: storage))
        XCTAssertEqual(try confirm(new, gate: gate, storage: storage).contacts.count, 1)
    }
    func testInvalidOrRelayedHelloCannotCreateCandidate() throws {
        var gate = ContactConfirmationGate(); let peer = UUID(), identity = LocalIdentity()
        let hello = try PacketCrypto.makeHello(identity: identity, createdAtMs: time)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? [String: Any])
        object["hops"] = 1
        let relayed = try JSONDecoder().decode(HelloPacket.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try gate.observe(relayed, peerId: peer, localNodeId: local, nowMs: time))
        object["hops"] = 0; object["signature"] = "invalid"
        let altered = try JSONDecoder().decode(HelloPacket.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try gate.observe(altered, peerId: peer, localNodeId: local, nowMs: time))
        XCTAssertNil(gate.candidate(for: peer))
        XCTAssertThrowsError(try gate.observe(hello, peerId: peer, localNodeId: identity.nodeId, nowMs: time))
    }
    func testExpiredFutureAndOverflowTimesFailClosed() throws {
        let storage = Memory(); var gate = ContactConfirmationGate()
        let candidate = try observe(LocalIdentity(), gate: &gate)
        XCTAssertThrowsError(try confirm(candidate, gate: gate, storage: storage, at: time + 900_001))
        XCTAssertThrowsError(try confirm(candidate, gate: gate, storage: storage, at: -1))
        XCTAssertThrowsError(try confirm(candidate, gate: gate, storage: storage, at: Int64.min))
        XCTAssertThrowsError(try observe(LocalIdentity(), gate: &gate, at: time + 120_001))
        XCTAssertEqual(storage.addCalls, 0)
    }
    func testLockedReadFailedWriteAndFailedReadbackNeverReturnTrustedBook() throws {
        var gate = ContactConfirmationGate(); let candidate = try observe(LocalIdentity(), gate: &gate)
        let locked = Memory(); locked.failRead = true
        XCTAssertThrowsError(try ContactPins.load(from: locked))
        XCTAssertThrowsError(try confirm(candidate, gate: gate, storage: locked))
        XCTAssertEqual(locked.addCalls, 0)
        let failed = Memory(); failed.failAdd = true
        XCTAssertThrowsError(try confirm(candidate, gate: gate, storage: failed))
        XCTAssertTrue(failed.records.isEmpty)
        let readback = Memory(); readback.failReadback = true
        XCTAssertThrowsError(try confirm(candidate, gate: gate, storage: readback))
        XCTAssertEqual(readback.records.count, 1) // A persisted write is retained, not erased on readback failure.
    }
    func testCorruptVersionDuplicateAndMalformedRecordStorageIsRejected() throws {
        let storage = Memory(); var gate = ContactConfirmationGate()
        let candidate = try observe(LocalIdentity(), gate: &gate)
        let book = try confirm(candidate, gate: gate, storage: storage)
        XCTAssertThrowsError(try ContactBook(encoded: Data("not json".utf8)))
        XCTAssertThrowsError(try ContactBook(encoded: Data(repeating: 0, count: ContactBook.maximumEncodedBytes + 1)))
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: book.encoded()) as? [String: Any])
        envelope["version"] = 2
        XCTAssertThrowsError(try ContactBook(encoded: JSONSerialization.data(withJSONObject: envelope)))
        XCTAssertThrowsError(try ContactBook(contacts: storage.records + storage.records))
        let original = try XCTUnwrap(storage.records.first)
        let originalData = try JSONEncoder().encode(original)
        for (field, value) in ["nodeId": "a|b", "fingerprint": original.fingerprint + "\n", "encryptionPublicKey": "invalid"] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: originalData) as? [String: Any]); object[field] = value
            let bad = try JSONDecoder().decode(ConfirmedContact.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertThrowsError(try ContactBook(contacts: [bad]))
        }
    }
    func testContactCapacityDoesNotOverwriteExistingRecords() throws {
        let storage = Memory(); var gate = ContactConfirmationGate()
        for _ in 0..<ContactBook.maximumContacts {
            let candidate = try observe(LocalIdentity(), gate: &gate)
            _ = try confirm(candidate, gate: gate, storage: storage)
            gate.invalidateAll()
        }
        let before = storage.records
        let next = try observe(LocalIdentity(), gate: &gate)
        XCTAssertThrowsError(try confirm(next, gate: gate, storage: storage))
        XCTAssertEqual(storage.records, before)
        XCTAssertEqual(storage.addCalls, ContactBook.maximumContacts)
    }
    func testObservationCapacityIsBounded() throws {
        var gate = ContactConfirmationGate(); let identity = LocalIdentity()
        for _ in 0..<128 { _ = try observe(identity, gate: &gate) }
        XCTAssertThrowsError(try observe(identity, gate: &gate))
        gate.invalidateAll()
        XCTAssertNoThrow(try observe(identity, gate: &gate))
    }
}

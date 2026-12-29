import Foundation

/// One live connection. Deliver each response to the closure for that exact write,
/// on the same serial executor as the driver. A rejected write replies false.
public protocol FriendshipWriteTransport: AnyObject {
    func activeGate() -> ContactConfirmationGate?
    func write(_ data: Data, reply: @escaping (Bool) -> Void)
}

/// Owns one prepared queue exclusively. The link owner drives expiry and cancellation.
/// Completion only means that all writes were acknowledged, not that a peer accepted them.
public final class FriendshipWriteDriver {
    private let queue: FriendshipWriteQueue
    private weak var transport: (any FriendshipWriteTransport)?
    private let now: () -> Int64
    private var pending: FriendshipWriteQueue.Write?
    private var advancing = false

    public init(queue: FriendshipWriteQueue, transport: any FriendshipWriteTransport, now: @escaping () -> Int64) {
        self.queue = queue
        self.transport = transport
        self.now = now
    }

    public var state: HelloWriteQueue.State { queue.state }
    public var deadline: TimeInterval? { queue.deadline }
    public private(set) var failure: Error?

    public func start() {
        guard !advancing else { return }
        advancing = true
        defer { advancing = false }
        // A synchronous reply may make the queue ready again. Finish the current
        // transport call before submitting another frame, without recursive writes.
        while state == .ready {
            guard let transport else { cancel(); return }
            do {
                guard let write = try queue.takeNext(now: now, activeGate: transport.activeGate) else { return }
                pending = write
                transport.write(write.data) { [weak self, sequence = write.sequence] succeeded in
                    self?.respond(to: sequence, succeeded: succeeded)
                }
            } catch {
                failure = error
                cancel()
                return
            }
        }
    }

    private func respond(to sequence: Int, succeeded: Bool) {
        guard let write = pending, write.sequence == sequence else { return }
        pending = nil
        guard let transport else { cancel(); return }
        do {
            if try queue.acknowledge(write, succeeded: succeeded, now: now, activeGate: transport.activeGate) {
                start()
            }
        } catch {
            failure = error
            cancel()
        }
    }

    @discardableResult
    public func expire(now: TimeInterval) -> Bool {
        guard queue.expire(now: now) else { return false }
        pending = nil
        failure = HelloWriteQueue.WriteError.timedOut
        return true
    }

    public func cancel() {
        pending = nil
        queue.cancel()
    }
}

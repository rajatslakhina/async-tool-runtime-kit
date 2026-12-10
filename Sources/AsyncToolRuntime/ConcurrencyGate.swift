import Foundation

/// A FIFO counting semaphore for one tool, safe to use with cancellation.
///
/// - `acquire()` either takes a free slot, or waits in line. A waiter whose task
///   is cancelled leaves the line and throws `CancellationError`; it never holds
///   a slot.
/// - `release()` hands the slot straight to the oldest waiter, so a newcomer can
///   never overtake the line.
/// - A waiter that is granted a slot and cancelled at almost the same moment may
///   return normally; callers must re-validate after `acquire()` and release
///   the slot if they will not run (the runtime's `start` step refuses a call
///   that has already settled).
actor ConcurrencyGate {
    let limit: Int
    private(set) var inUse = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    private var nextWaiterID: UInt64 = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    var waiting: Int { waiters.count }

    func acquire() async throws {
        try Task.checkCancellation()
        if inUse < limit, waiters.isEmpty {
            inUse += 1
            return
        }
        let id = nextWaiterID
        // Wrapping is harmless: ids only need to be unique among live waiters,
        // and there are never 2^64 of those.
        nextWaiterID &+= 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Runs synchronously on this actor, before any other actor job,
                // so the cancel hop below always finds the waiter in place.
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        guard inUse > 0 else { return }
        if waiters.isEmpty {
            inUse -= 1
        } else {
            // The slot moves to the oldest waiter; `inUse` stays the same.
            let next = waiters.removeFirst()
            next.continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

/// The runtime's only dependency on time: the per-attempt timeout.
public protocol RuntimeClock: Sendable {
    /// Throws `CancellationError` if the calling task is cancelled.
    func sleep(for duration: Duration) async throws
}

/// `Task.sleep` on the continuous clock.
public struct SystemRuntimeClock: RuntimeClock {
    public init() {}
    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

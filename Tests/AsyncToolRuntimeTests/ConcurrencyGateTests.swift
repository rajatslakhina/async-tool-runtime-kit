import XCTest
@testable import AsyncToolRuntime

final class ConcurrencyGateTests: XCTestCase {
    func testLimitBelowOneIsClampedToOne() async {
        let zero = ConcurrencyGate(limit: 0)
        let negative = ConcurrencyGate(limit: -5)
        let zeroLimit = await zero.limit
        let negativeLimit = await negative.limit
        XCTAssertEqual(zeroLimit, 1)
        XCTAssertEqual(negativeLimit, 1)
    }

    func testThirdAcquirerWaitsUntilARelease() async throws {
        let gate = ConcurrencyGate(limit: 2)
        try await gate.acquire()
        try await gate.acquire()
        let third = Task { try await gate.acquire() }
        await eventually { await gate.waiting == 1 }
        let inUseWhileWaiting = await gate.inUse
        XCTAssertEqual(inUseWhileWaiting, 2)
        await gate.release()
        try await third.value
        let waitingAfter = await gate.waiting
        let inUseAfter = await gate.inUse
        XCTAssertEqual(waitingAfter, 0)
        XCTAssertEqual(inUseAfter, 2, "the released slot moved to the waiter")
    }

    func testWaitersAreServedInArrivalOrder() async throws {
        let gate = ConcurrencyGate(limit: 1)
        try await gate.acquire()
        let order = OrderLog()
        var tasks: [Task<Void, any Error>] = []
        for index in 0..<4 {
            tasks.append(Task {
                try await gate.acquire()
                await order.append(index)
            })
            // Wait until this waiter is in line before starting the next one.
            await eventually { await gate.waiting == index + 1 }
        }
        for served in 1...4 {
            // Count up from a known number: reading the count after release()
            // would race with the woken waiter appending first.
            await gate.release()
            await eventually { await order.values.count == served }
        }
        for task in tasks { try await task.value }
        let served = await order.values
        XCTAssertEqual(served, [0, 1, 2, 3])
    }

    func testCancelledWaiterLeavesTheLineWithoutTakingASlot() async throws {
        let gate = ConcurrencyGate(limit: 1)
        try await gate.acquire()
        let waiter = Task { try await gate.acquire() }
        await eventually { await gate.waiting == 1 }
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("a cancelled waiter must throw")
        } catch is CancellationError {}
        let waiting = await gate.waiting
        XCTAssertEqual(waiting, 0)
        await gate.release()
        let inUse = await gate.inUse
        XCTAssertEqual(inUse, 0, "no slot leaked to the cancelled waiter")
    }

    func testAlreadyCancelledTaskThrowsBeforeTakingASlot() async throws {
        let gate = ConcurrencyGate(limit: 1)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await gate.acquire()
        }
        do {
            try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        let inUse = await gate.inUse
        XCTAssertEqual(inUse, 0)
    }

    func testReleaseWithoutAcquireDoesNotGoNegative() async throws {
        let gate = ConcurrencyGate(limit: 1)
        await gate.release()
        await gate.release()
        let inUse = await gate.inUse
        XCTAssertEqual(inUse, 0)
        try await gate.acquire()
        let afterAcquire = await gate.inUse
        XCTAssertEqual(afterAcquire, 1, "a stray release must not have created an extra slot")
        let second = Task { try await gate.acquire() }
        await eventually { await gate.waiting == 1 }
        await gate.release()
        try await second.value
    }

    func testConcurrentLoadNeverExceedsTheLimit() async throws {
        let gate = ConcurrencyGate(limit: 3)
        let meter = ConcurrencyMeter()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    try await gate.acquire()
                    await meter.enter()
                    try await Task.sleep(for: .milliseconds(2))
                    await meter.leave()
                    await gate.release()
                }
            }
            try await group.waitForAll()
        }
        let peak = await meter.peak
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertGreaterThan(peak, 1, "the load really was concurrent")
    }
}

actor OrderLog {
    private(set) var values: [Int] = []
    func append(_ value: Int) { values.append(value) }
}

actor ConcurrencyMeter {
    private var current = 0
    private(set) var peak = 0
    func enter() {
        current += 1
        peak = max(peak, current)
    }
    func leave() { current -= 1 }
}

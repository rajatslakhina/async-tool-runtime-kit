import XCTest
@testable import AsyncToolRuntime

/// Every batch the transport was offered, and what it acknowledged after each.
struct DeliveryTrace {
    var batches: [(offered: [OutgoingToolResult], acknowledged: Set<ToolUseID>)] = []
}

/// "One immutable payload per call, never offered after it was acknowledged."
func deliveryViolations(_ trace: DeliveryTrace) -> [String] {
    var violations: [String] = []
    var firstPayload: [ToolUseID: OutgoingToolResult] = [:]
    var acknowledged: Set<ToolUseID> = []
    for (index, batch) in trace.batches.enumerated() {
        for result in batch.offered {
            if acknowledged.contains(result.id) {
                violations.append("batch \(index): \(result.id) offered after acknowledgement")
            }
            if let earlier = firstPayload[result.id], earlier != result {
                violations.append("batch \(index): \(result.id) changed payload")
            }
            if firstPayload[result.id] == nil { firstPayload[result.id] = result }
        }
        acknowledged.formUnion(batch.acknowledged)
    }
    return violations
}

final class RecoveryTests: XCTestCase {
    private func persisted(_ id: String, tool: String, phase: JobPhase, outcome: ToolOutcome? = nil,
                           delivery: DeliveryState = .pending, cursor: ConversationCursor = mainCursor,
                           sequence: UInt64) -> ToolJobRecord {
        ToolJobRecord(
            id: toolID(id), toolName: tool, input: .null, cursor: cursor, phase: phase,
            outcome: outcome, delivery: delivery, attempt: phase == .running ? 1 : 0,
            submittedSequence: sequence, settledSequence: outcome == nil ? nil : sequence + 100)
    }

    func testRecoveryRepairsWhatADeadProcessLeft() throws {
        let rerunnable = ScriptedExecutor(name: "scan", policy: ToolPolicy(interruption: .rerunFromStart))
        let fragile = ScriptedExecutor(name: "export", policy: ToolPolicy(approval: .alwaysAsk))
        let journal = InMemoryToolJournal(records: [
            persisted("toolu_scan", tool: "scan", phase: .running, sequence: 1),
            persisted("toolu_export", tool: "export", phase: .running, sequence: 2),
            persisted("toolu_ask", tool: "export", phase: .awaitingApproval, sequence: 3),
            persisted("toolu_gone", tool: "removed_in_update", phase: .queued, sequence: 4),
            persisted("toolu_gonerun", tool: "removed_in_update", phase: .running, sequence: 6),
            persisted("toolu_owed", tool: "scan", phase: .settled, outcome: .succeeded(ToolOutput("x")), sequence: 5),
        ])
        let runtime = try ToolRuntime(
            executors: [rerunnable, fragile], journal: journal, cursor: mainCursor, clock: ManualClock())
        let report = runtime.recovery
        XCTAssertEqual(report.requeued, [toolID("toolu_scan")])
        XCTAssertEqual(report.interrupted, [toolID("toolu_export")])
        XCTAssertEqual(report.awaitingApproval, [toolID("toolu_ask")])
        XCTAssertEqual(report.unknownTool, [toolID("toolu_gone"), toolID("toolu_gonerun")])
        XCTAssertEqual(report.undelivered, [toolID("toolu_owed")], "settled by the last process and still owed")

        let saved = try journal.load()
        let byID = Dictionary(uniqueKeysWithValues: saved.map { ($0.id.rawValue, $0) })
        XCTAssertEqual(byID["toolu_scan"]?.phase, .queued)
        XCTAssertEqual(byID["toolu_export"]?.outcome, .interrupted, "repair is written back at once")
        XCTAssertEqual(byID["toolu_gone"]?.outcome, .failed(message: "This tool is no longer available in the app."))
        XCTAssertEqual(byID["toolu_gonerun"]?.outcome, .interrupted, "it was running, so it may already have acted")
    }

    func testRequeuedCallWaitsForResumeThenRunsAgain() async throws {
        let scan = ScriptedExecutor(name: "scan", policy: ToolPolicy(interruption: .rerunFromStart))
        let journal = InMemoryToolJournal(records: [persisted("toolu_scan", tool: "scan", phase: .running, sequence: 1)])
        let runtime = try ToolRuntime(executors: [scan], journal: journal, cursor: mainCursor, clock: ManualClock())
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(scan.callCount, 0, "nothing restarts before the app asks")
        await runtime.resumeRecoveredWork()
        await runtime.resumeRecoveredWork()  // idempotent
        await eventually { scan.inFlight == 1 }
        scan.completeNext(with: .success(ToolOutput("rescanned")))
        await eventually { await runtime.pendingDeliveries().count == 1 }
        XCTAssertEqual(scan.callCount, 1)
        let attempt = await runtime.snapshot().first?.attempt
        XCTAssertEqual(attempt, 2, "the attempt counter survives the crash")
    }

    func testRecoveryDropsResultsOfAnotherBranch() throws {
        let scan = ScriptedExecutor(name: "scan")
        let old = ConversationCursor(sessionID: "s1", branchID: "b0")
        let journal = InMemoryToolJournal(records: [
            persisted("toolu_old", tool: "scan", phase: .settled, outcome: .succeeded(ToolOutput("x")), cursor: old, sequence: 1),
            persisted("toolu_oldrun", tool: "scan", phase: .running, cursor: old, sequence: 2),
        ])
        let runtime = try ToolRuntime(executors: [scan], journal: journal, cursor: mainCursor, clock: ManualClock())
        XCTAssertEqual(runtime.recovery.undelivered, [])
        XCTAssertEqual(runtime.recovery.interrupted, [], "an abandoned branch's call is dropped, not reported as owed")
        let saved = try journal.load()
        XCTAssertTrue(saved.allSatisfy { $0.delivery == .dropped(.branchAbandoned) })
    }

    func testDeliveryContractAcrossARelaunch() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("jobs.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = FileToolJournal(url: url)
        let scan = ScriptedExecutor(name: "scan", policy: ToolPolicy(maxConcurrent: 2))
        var trace = DeliveryTrace()

        let first = try ToolRuntime(executors: [scan], journal: journal, cursor: mainCursor, clock: ManualClock())
        _ = await first.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        _ = await first.submit(call("toolu_2", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 2 }
        scan.completeNext(with: .success(ToolOutput("one")))
        scan.completeNext(with: .success(ToolOutput("two")))
        await eventually { await first.pendingDeliveries().count == 2 }
        // The transport sends both, but the app dies after acknowledging only the first.
        let offered = await first.pendingDeliveries()
        await first.acknowledge([toolID("toolu_1")])
        trace.batches.append((offered, [toolID("toolu_1")]))
        await first.shutdown()

        let second = try ToolRuntime(executors: [scan], journal: journal, cursor: mainCursor, clock: ManualClock())
        let reoffered = await second.pendingDeliveries()
        XCTAssertEqual(reoffered.map(\.id.rawValue), ["toolu_2"])
        await second.acknowledge(reoffered.map(\.id))
        trace.batches.append((reoffered, Set(reoffered.map(\.id))))
        await second.shutdown()

        let third = try ToolRuntime(executors: [scan], journal: journal, cursor: mainCursor, clock: ManualClock())
        let finalOffer = await third.pendingDeliveries()
        trace.batches.append((finalOffer, []))
        XCTAssertTrue(finalOffer.isEmpty)
        XCTAssertEqual(deliveryViolations(trace), [])
        // A duplicate of an acknowledged call is still recognised after two relaunches.
        let duplicate = await third.submit(call("toolu_1", "scan"), cursor: mainCursor)
        XCTAssertEqual(duplicate, .duplicate(toolID("toolu_1"), phase: .settled))
        XCTAssertEqual(scan.callCount, 2)
    }

    func testDeliveryCheckerCatchesRedeliveryAfterAckAndChangedPayloads() {
        let id = toolID("toolu_1")
        let one = OutgoingToolResult(id: id, toolName: "scan", outcome: .succeeded(ToolOutput("one")))
        let changed = OutgoingToolResult(id: id, toolName: "scan", outcome: .succeeded(ToolOutput("ONE")))
        var afterAck = DeliveryTrace()
        afterAck.batches = [([one], [id]), ([one], [])]
        XCTAssertFalse(deliveryViolations(afterAck).isEmpty)
        var mutated = DeliveryTrace()
        mutated.batches = [([one], []), ([changed], [])]
        XCTAssertFalse(deliveryViolations(mutated).isEmpty)
    }

    func testSequenceNumbersContinueAfterRelaunch() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let journal = InMemoryToolJournal(records: [
            persisted("toolu_old", tool: "scan", phase: .settled, outcome: .denied, delivery: .delivered, sequence: 41),
        ])
        let runtime = try ToolRuntime(executors: [scan], journal: journal, cursor: mainCursor, clock: ManualClock())
        _ = await runtime.submit(call("toolu_new", "scan"), cursor: mainCursor)
        let order = await runtime.snapshot().map(\.id.rawValue)
        XCTAssertEqual(order, ["toolu_old", "toolu_new"], "new calls sort after recovered ones")
        let newSequence = await runtime.snapshot().last?.submittedSequence ?? 0
        XCTAssertGreaterThan(newSequence, 141, "past both the old submitted and settled sequence")
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
    }

    func testUnreadableJournalStopsTheRuntimeFromStarting() {
        struct Broken: ToolJournal {
            struct Unreadable: Error {}
            func load() throws -> [ToolJobRecord] { throw Unreadable() }
            func save(_ records: [ToolJobRecord]) throws {}
        }
        XCTAssertThrowsError(try ToolRuntime(executors: [], journal: Broken(), cursor: mainCursor))
    }
}

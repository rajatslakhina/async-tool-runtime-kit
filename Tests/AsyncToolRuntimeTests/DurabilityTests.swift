import XCTest
@testable import AsyncToolRuntime

/// Writes that must reach the journal before anything acts on them, slot
/// accounting on every path, and the edges of the public API.
final class DurabilityTests: XCTestCase {
    private func makeRuntime(
        _ executors: [any ToolExecutor], journal: any ToolJournal = InMemoryToolJournal(),
        configuration: RuntimeConfiguration = RuntimeConfiguration()
    ) throws -> ToolRuntime {
        try ToolRuntime(executors: executors, journal: journal, cursor: mainCursor, clock: ManualClock(),
                        configuration: configuration)
    }

    // MARK: A start is on disk before execute runs

    func testCallWhoseStartCannotBeRecordedNeverRunsAndIsSafeToStartAfterACrash() async throws {
        let journal = FlakyJournal()
        let share = ScriptedExecutor(name: "share", policy: ToolPolicy(
            maxConcurrent: 1, approval: .alwaysAllow, risk: .sideEffecting, interruption: .reportInterrupted))
        let runtime = try makeRuntime([share], journal: journal)
        _ = await runtime.submit(call("toolu_A", "share"), cursor: mainCursor)
        await eventually { share.inFlight == 1 }
        _ = await runtime.submit(call("toolu_B", "share"), cursor: mainCursor)  // queued behind A
        journal.setFailing(true)  // disk full from here on
        share.completeNext(with: .success(ToolOutput("A done")))
        await eventually { await runtime.phase(of: "toolu_B") == .settled }
        XCTAssertEqual(share.callCount, 1, "B's start could not be recorded, so B never ran")
        let outcome = await runtime.outcome(of: "toolu_B")
        guard case .failed(let message)? = outcome else { return XCTFail("expected a failure result, got \(String(describing: outcome))") }
        XCTAssertTrue(message.contains("could not record"))
        // Neither A's result nor B's failure is on disk, so neither is offered:
        // the model must not hear an answer a crash could contradict.
        let offeredWhileUnsaved = await runtime.pendingDeliveries()
        let unsaved = await runtime.hasUnsavedChanges
        XCTAssertTrue(offeredWhileUnsaved.isEmpty)
        XCTAssertTrue(unsaved)

        // The process dies. On disk, A is `running` and B is still `queued`.
        var trace = DeliveryTrace()
        trace.batches.append((offeredWhileUnsaved, []))
        await runtime.shutdown()
        XCTAssertEqual(journal.records.first { $0.id.rawValue == "toolu_B" }?.phase, .queued)
        journal.setFailing(false)
        let next = try makeRuntime([share], journal: journal)
        XCTAssertEqual(next.recovery.interrupted, [toolID("toolu_A")])
        XCTAssertEqual(next.recovery.notYetStarted, [toolID("toolu_B")])
        await next.resumeRecoveredWork()
        await eventually { share.inFlight == 1 }
        XCTAssertEqual(share.callCount, 2, "B runs exactly once in total")
        share.completeNext(with: .success(ToolOutput("B done")))
        await eventually { await next.pendingDeliveries().count == 2 }
        let offered = await next.pendingDeliveries()
        trace.batches.append((offered, Set(offered.map(\.id))))
        XCTAssertEqual(offered.map(\.outcome), [.interrupted, .succeeded(ToolOutput("B done"))])
        XCTAssertEqual(deliveryViolations(trace), [], "one payload per call across the crash")
    }

    func testApprovalThatCannotBeRecordedIsRefusedAndTheToolDoesNotRun() async throws {
        let journal = FlakyJournal()
        let share = ScriptedExecutor(name: "share", policy: ToolPolicy(approval: .alwaysAsk, risk: .sideEffecting))
        let runtime = try makeRuntime([share], journal: journal)
        _ = await runtime.submit(call("toolu_1", "share"), cursor: mainCursor)
        journal.setFailing(true)
        do {
            try await runtime.approve(toolID("toolu_1"))
            XCTFail("an unrecorded approval must be refused")
        } catch ToolRuntimeError.journalUnavailable(let id) {
            XCTAssertEqual(id, toolID("toolu_1"))
        }
        let phase = await runtime.phase(of: "toolu_1")
        XCTAssertEqual(phase, .awaitingApproval)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(share.callCount, 0)
        journal.setFailing(false)
        try await runtime.approve(toolID("toolu_1"))
        await eventually { share.inFlight == 1 }
        share.completeAll()
    }

    // MARK: Slot accounting (runAttempt)

    func testAttemptThatIsRefusedAtStartReleasesItsSlotAndNeverExecutes() async {
        let gate = ConcurrencyGate(limit: 1)
        let tool = ScriptedExecutor(name: "t")
        let finished = Flag()
        await ToolRuntime.runAttempt(
            gate: gate, executor: tool, input: .null,
            start: { nil }, finish: { _, _, _ in await finished.set() })
        let inUse = await gate.inUse
        let finishCalled = await finished.value
        XCTAssertEqual(inUse, 0, "a slot granted to an attempt that never starts is given back")
        XCTAssertEqual(tool.callCount, 0)
        XCTAssertFalse(finishCalled)
    }

    func testAttemptReleasesItsSlotBeforeReportingTheOutcome() async {
        let gate = ConcurrencyGate(limit: 1)
        let tool = ScriptedExecutor(name: "t")
        let observedInUse = Flag()
        let task = Task {
            await ToolRuntime.runAttempt(
                gate: gate, executor: tool, input: .null, start: { 1 },
                finish: { attempt, outcome, wasCancelled in
                    let inUse = await gate.inUse
                    if attempt == 1, outcome == .succeeded(ToolOutput("ok")), !wasCancelled, inUse == 0 {
                        await observedInUse.set()
                    }
                })
        }
        await eventually { tool.inFlight == 1 }
        let busy = await gate.inUse
        XCTAssertEqual(busy, 1)
        tool.completeNext(with: .success(ToolOutput("ok")))
        await task.value
        let released = await observedInUse.value
        XCTAssertTrue(released)
    }

    func testCancellingARunningCooperativeCallStopsItAndFreesItsSlot() async throws {
        let tool = ScriptedExecutor(name: "t", policy: ToolPolicy(maxConcurrent: 1), ignoresCancellation: false)
        let runtime = try makeRuntime([tool])
        _ = await runtime.submit(call("toolu_1", "t"), cursor: mainCursor)
        await eventually { tool.inFlight == 1 }
        _ = await runtime.submit(call("toolu_2", "t"), cursor: mainCursor)
        try await runtime.cancel(toolID("toolu_1"))
        await eventually { await runtime.phase(of: "toolu_2") == .running }
        XCTAssertEqual(tool.callCount, 2)
        tool.completeAll()
    }

    // MARK: Edges of the public API

    func testDecisionsAfterShutdownThrow() async throws {
        let share = ScriptedExecutor(name: "share", policy: ToolPolicy(approval: .alwaysAsk))
        let runtime = try makeRuntime([share])
        _ = await runtime.submit(call("toolu_1", "share"), cursor: mainCursor)
        await runtime.shutdown()
        let decisions: [() async throws -> Void] = [
            { try await runtime.approve(toolID("toolu_1")) },
            { try await runtime.deny(toolID("toolu_1")) },
            { try await runtime.cancel(toolID("toolu_1")) },
        ]
        for decision in decisions {
            do {
                try await decision()
                XCTFail("expected shutDown")
            } catch ToolRuntimeError.shutDown {}
        }
        let unknown = try makeRuntime([share])
        do {
            try await unknown.deny(toolID("toolu_nope"))
            XCTFail("expected unknownJob")
        } catch ToolRuntimeError.unknownJob {}
    }

    func testReturningToAnAbandonedBranchDoesNotResurrectItsResults() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        scan.completeNext(with: .success(ToolOutput("v1 answer")))
        await eventually { await runtime.pendingDeliveries().count == 1 }
        await runtime.advance(to: ConversationCursor(sessionID: "s1", branchID: "b2"))
        await runtime.advance(to: mainCursor)
        let offered = await runtime.pendingDeliveries()
        XCTAssertTrue(offered.isEmpty, "a dropped result stays dropped")
    }

    func testInputLargerThanTheCapIsRejected() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], configuration: RuntimeConfiguration(maxInputBytes: 64))
        let small = await runtime.submit(call("toolu_1", "scan", .string("short")), cursor: mainCursor)
        XCTAssertEqual(small, .accepted(toolID("toolu_1")))
        let big = await runtime.submit(call("toolu_2", "scan", .string(String(repeating: "x", count: 100))), cursor: mainCursor)
        XCTAssertEqual(big, .rejected(toolID("toolu_2"), .inputTooLarge))
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
    }

    func testLateResultIsPublishedToObservers() async throws {
        let clock = ManualClock()
        let tool = ScriptedExecutor(name: "t", policy: ToolPolicy(timeout: .seconds(1)))
        let runtime = try ToolRuntime(executors: [tool], journal: InMemoryToolJournal(), cursor: mainCursor, clock: clock)
        _ = await runtime.submit(call("toolu_1", "t"), cursor: mainCursor)
        await eventually { tool.inFlight == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .seconds(1))
        await eventually { await runtime.phase(of: "toolu_1") == .settled }
        let seen = SnapshotCounter()
        let stream = await runtime.observe()
        let watcher = Task { for await _ in stream { await seen.increment() } }
        await eventually { await seen.count == 1 }  // the current snapshot
        tool.completeNext(with: .success(ToolOutput("late")))
        // Nothing else changes, so a second snapshot exists only because the
        // discarded late result was published.
        await eventually("the late result was not published") { await seen.count == 2 }
        let discarded = await runtime.metrics.lateResultsDiscarded
        XCTAssertEqual(discarded, 1)
        await runtime.shutdown()
        await watcher.value
    }

    func testJournalRefusesRecordsThatCouldNeverBeAnswered() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("jobs.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let broken = ToolJobRecord(id: toolID("toolu_1"), toolName: "t", input: .null, cursor: mainCursor,
                                   phase: .settled, outcome: nil, submittedSequence: 0, settledSequence: 1)
        try FileToolJournal(url: url).save([broken])
        XCTAssertThrowsError(try FileToolJournal(url: url).load()) { error in
            XCTAssertEqual(error as? JournalError, .invalidRecord(toolID("toolu_1")))
        }
        let delivered = ToolJobRecord(id: toolID("toolu_2"), toolName: "t", input: .null, cursor: mainCursor,
                                      phase: .running, delivery: .delivered, submittedSequence: 0)
        try FileToolJournal(url: url).save([delivered])
        XCTAssertThrowsError(try FileToolJournal(url: url).load()) { error in
            XCTAssertEqual(error as? JournalError, .invalidRecord(toolID("toolu_2")))
        }
        // Any journal, not only the file one: the runtime refuses to start on it.
        XCTAssertThrowsError(try ToolRuntime(executors: [], journal: InMemoryToolJournal(records: [broken]), cursor: mainCursor)) { error in
            XCTAssertEqual(error as? JournalError, .invalidRecord(toolID("toolu_1")))
        }
    }

    // MARK: Decisions are recorded before they take effect

    func testCancelThatCannotBeRecordedChangesNothing() async throws {
        let journal = FlakyJournal()
        let share = ScriptedExecutor(name: "share", policy: ToolPolicy(maxConcurrent: 1, approval: .alwaysAllow))
        let runtime = try makeRuntime([share], journal: journal)
        _ = await runtime.submit(call("toolu_A", "share"), cursor: mainCursor)
        await eventually { share.inFlight == 1 }
        _ = await runtime.submit(call("toolu_B", "share"), cursor: mainCursor)  // queued
        journal.setFailing(true)
        do {
            try await runtime.cancel(toolID("toolu_B"))
            XCTFail("an unrecorded cancellation must be refused")
        } catch ToolRuntimeError.journalUnavailable {}
        let phase = await runtime.phase(of: "toolu_B")
        XCTAssertEqual(phase, .queued, "the model was not told it was cancelled, so it still runs")
        journal.setFailing(false)
        share.completeAll()
        await eventually { share.inFlight == 1 }
        share.completeAll()
    }

    func testDenyThatCannotBeRecordedChangesNothing() async throws {
        let journal = FlakyJournal()
        let share = ScriptedExecutor(name: "share", policy: ToolPolicy(approval: .alwaysAsk))
        let runtime = try makeRuntime([share], journal: journal)
        _ = await runtime.submit(call("toolu_1", "share"), cursor: mainCursor)
        journal.setFailing(true)
        do {
            try await runtime.deny(toolID("toolu_1"))
            XCTFail("an unrecorded denial must be refused")
        } catch ToolRuntimeError.journalUnavailable {}
        let phase = await runtime.phase(of: "toolu_1")
        let offered = await runtime.pendingDeliveries()
        XCTAssertEqual(phase, .awaitingApproval)
        XCTAssertTrue(offered.isEmpty)
    }

    func testCloseSessionThatCannotBeRecordedChangesNothing() async throws {
        let journal = FlakyJournal()
        let scan = ScriptedExecutor(name: "scan", ignoresCancellation: false)
        let runtime = try makeRuntime([scan], journal: journal)
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        journal.setFailing(true)
        do {
            try await runtime.closeSession("s1")
            XCTFail("an unrecorded close must throw")
        } catch ToolRuntimeError.journalUnavailable(let id) {
            XCTAssertNil(id)
        }
        let phase = await runtime.phase(of: "toolu_1")
        XCTAssertEqual(phase, .running)
        XCTAssertEqual(scan.inFlight, 1, "the tool was not stopped either")
        let nothingToClose = try await runtime.closeSession("no-such-chat")
        XCTAssertEqual(nothingToClose, 0, "nothing to close is not an error")
        journal.setFailing(false)
        let retried = try await runtime.closeSession("s1")
        XCTAssertEqual(retried, 1)
        await eventually { scan.inFlight == 0 }
    }

    func testRejectedIDKeepsItsRejectionWhenRepeated() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], configuration: RuntimeConfiguration(maxPendingJobs: 1))
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        let rejected = await runtime.submit(call("toolu_2", "scan", .string("x")), cursor: mainCursor)
        XCTAssertEqual(rejected, .rejected(toolID("toolu_2"), .overCapacity))
        // Capacity comes back...
        scan.completeAll()
        await eventually { await runtime.pendingDeliveries().count == 1 }
        await runtime.acknowledge([toolID("toolu_1")])
        // ...but the model already has an error for toolu_2, so a stream retry of
        // it must not now be accepted and answered a second, different way.
        let repeated = await runtime.submit(call("toolu_2", "scan", .string("x")), cursor: mainCursor)
        XCTAssertEqual(repeated, .rejected(toolID("toolu_2"), .overCapacity))
        let changed = await runtime.submit(call("toolu_2", "scan", .string("y")), cursor: mainCursor)
        XCTAssertEqual(changed, .rejected(toolID("toolu_2"), .conflictingDuplicate))
        XCTAssertEqual(scan.callCount, 1)
    }

    func testObserverThatDeliversOnEverySnapshotDoesNotSpinWhileTheDiskIsFailing() async throws {
        let journal = FlakyJournal()
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], journal: journal)
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        let stream = await runtime.observe()
        // The README's pattern: fetch deliveries whenever the runtime changes.
        let deliverer = Task { for await _ in stream { _ = await runtime.pendingDeliveries() } }
        journal.setFailing(true)
        scan.completeNext(with: .success(ToolOutput("ok")))
        await eventually { await runtime.hasUnsavedChanges }
        try await Task.sleep(for: .milliseconds(300))
        let failures = await runtime.metrics.journalWriteFailures
        XCTAssertLessThan(failures, 10, "a failed retry must not publish a snapshot that triggers another retry")
        journal.setFailing(false)
        await runtime.shutdown()
        await deliverer.value
    }

    func testReleasingTheRuntimeEndsObserverStreams() async throws {
        let ended = Flag()
        var runtime: ToolRuntime? = try makeRuntime([ScriptedExecutor(name: "t")])
        guard let stream = await runtime?.observe() else { return XCTFail("no stream") }
        let watcher = Task {
            for await _ in stream {}
            await ended.set()
        }
        runtime = nil
        await eventually("the stream did not end when the runtime was released") { await ended.value }
        watcher.cancel()
    }

    func testFileJournalIsExcludedFromBackupByDefault() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("jobs.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileToolJournal(url: url).save([])
        try FileToolJournal(url: url).save([])  // the attribute survives the atomic replace
        let excluded = try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true)
    }

    func testToolUseIDCapCountsBytesNotCharacters() {
        // One grapheme cluster made of many scalars: 1 Character, hundreds of bytes.
        let cluster = "e" + String(repeating: "\u{301}", count: 200)
        XCTAssertEqual(cluster.count, 1)
        XCTAssertNil(ToolUseID(cluster))
    }
}

actor SnapshotCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

actor Flag {
    private(set) var value = false
    func set() { value = true }
}

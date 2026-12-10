import XCTest
@testable import AsyncToolRuntime

final class RuntimeTests: XCTestCase {
    private func makeRuntime(
        _ executors: [any ToolExecutor],
        journal: any ToolJournal = InMemoryToolJournal(),
        clock: any RuntimeClock = ManualClock(),
        configuration: RuntimeConfiguration = RuntimeConfiguration()
    ) throws -> ToolRuntime {
        try ToolRuntime(executors: executors, journal: journal, cursor: mainCursor, clock: clock, configuration: configuration)
    }

    // MARK: Submit

    func testSubmitJournalsTheCallBeforeReplyingRunning() async throws {
        let journal = FlakyJournal()
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], journal: journal)
        let reply = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        XCTAssertEqual(reply, .accepted(toolID("toolu_1")))
        XCTAssertEqual(reply.immediateReply, .running)
        XCTAssertEqual(journal.records.map(\.id), [toolID("toolu_1")], "on disk before submit returned")
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
    }

    func testJournalFailureRejectsTheCallAndNeverRunsIt() async throws {
        let journal = FlakyJournal()
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], journal: journal)
        journal.setFailing(true)
        let reply = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        XCTAssertEqual(reply, .rejected(toolID("toolu_1"), .journalUnavailable))
        guard case .error(let text)? = reply.immediateReply else { return XCTFail("expected an error reply") }
        XCTAssertFalse(text.isEmpty)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(scan.callCount, 0)
        let snapshot = await runtime.snapshot()
        XCTAssertTrue(snapshot.isEmpty, "a call the journal never saw is not kept in memory either")
    }

    func testDuplicateToolUseIDRunsTheToolOnce() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan", .string("a")), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        let again = await runtime.submit(call("toolu_1", "scan", .string("a")), cursor: mainCursor)
        XCTAssertEqual(again, .duplicate(toolID("toolu_1"), phase: .running))
        XCTAssertNil(again.immediateReply)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(scan.callCount, 1)
        scan.completeAll()
    }

    func testSameIDWithDifferentInputIsAConflictNotARetry() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan", .string("a")), cursor: mainCursor)
        let conflict = await runtime.submit(call("toolu_1", "scan", .string("b")), cursor: mainCursor)
        XCTAssertEqual(conflict, .rejected(toolID("toolu_1"), .conflictingDuplicate))
        XCTAssertNil(conflict.immediateReply, "the id is owed a real result: sending an error too would be a second final answer")
        await eventually { scan.inFlight == 1 }
        XCTAssertEqual(scan.inputs, [.string("a")])
        scan.completeAll()
    }

    func testRejectsUnknownToolUnencodableInputAndWrongBranch() async throws {
        let runtime = try makeRuntime([ScriptedExecutor(name: "scan")])
        let unknown = await runtime.submit(call("toolu_1", "nope"), cursor: mainCursor)
        XCTAssertEqual(unknown, .rejected(toolID("toolu_1"), .unknownTool))
        let nan = await runtime.submit(call("toolu_2", "scan", .array([.number(.nan)])), cursor: mainCursor)
        XCTAssertEqual(nan, .rejected(toolID("toolu_2"), .unencodableInput))
        let otherBranch = ConversationCursor(sessionID: "s1", branchID: "b2")  // same chat, other branch
        let stale = await runtime.submit(call("toolu_3", "scan"), cursor: otherBranch)
        XCTAssertEqual(stale, .rejected(toolID("toolu_3"), .notCurrentConversation))
        let snapshot = await runtime.snapshot()
        XCTAssertTrue(snapshot.isEmpty)
    }

    func testPendingLimitAppliesBackpressure() async throws {
        let scan = ScriptedExecutor(name: "scan", policy: ToolPolicy(maxConcurrent: 5))
        let runtime = try makeRuntime([scan], configuration: RuntimeConfiguration(maxPendingJobs: 2))
        let first = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        let second = await runtime.submit(call("toolu_2", "scan"), cursor: mainCursor)
        let third = await runtime.submit(call("toolu_3", "scan"), cursor: mainCursor)
        XCTAssertEqual(first, .accepted(toolID("toolu_1")))
        XCTAssertEqual(second, .accepted(toolID("toolu_2")))
        XCTAssertEqual(third, .rejected(toolID("toolu_3"), .overCapacity))
        // Delivering one frees room.
        await eventually { scan.inFlight == 2 }
        scan.completeNext(with: .success(ToolOutput("done")))
        await eventually { await !runtime.pendingDeliveries().isEmpty }
        let pending = await runtime.pendingDeliveries()
        await runtime.acknowledge(pending.map(\.id))
        let fourth = await runtime.submit(call("toolu_4", "scan"), cursor: mainCursor)
        XCTAssertEqual(fourth, .accepted(toolID("toolu_4")))
        await eventually { scan.inFlight == 2 }
        scan.completeAll()
    }

    // MARK: Delivery

    func testResultIsOfferedUntilAcknowledgedThenNever() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        scan.completeNext(with: .success(ToolOutput("3 receipts")))
        await eventually { await runtime.pendingDeliveries().count == 1 }
        let first = await runtime.pendingDeliveries()
        let second = await runtime.pendingDeliveries()
        XCTAssertEqual(first, second, "offered again, identical, while unacknowledged")
        guard let only = first.first, first.count == 1 else { return XCTFail("expected one delivery") }
        XCTAssertEqual(only.content, "3 receipts")
        XCTAssertFalse(only.isError)
        let marked = await runtime.acknowledge([only.id, only.id])
        XCTAssertEqual(marked, 1)
        let afterAck = await runtime.pendingDeliveries()
        XCTAssertTrue(afterAck.isEmpty)
        let markedAgain = await runtime.acknowledge([only.id])
        XCTAssertEqual(markedAgain, 0)
    }

    func testOutOfOrderCompletionIsDeliveredInSettlementOrder() async throws {
        let slow = ScriptedExecutor(name: "slow")
        let fast = ScriptedExecutor(name: "fast")
        let runtime = try makeRuntime([slow, fast])
        _ = await runtime.submit(call("toolu_A", "slow"), cursor: mainCursor)
        _ = await runtime.submit(call("toolu_B", "fast"), cursor: mainCursor)
        await eventually { slow.inFlight == 1 && fast.inFlight == 1 }
        fast.completeNext(with: .success(ToolOutput("B")))
        await eventually { await runtime.pendingDeliveries().count == 1 }
        slow.completeNext(with: .success(ToolOutput("A")))
        await eventually { await runtime.pendingDeliveries().count == 2 }
        let order = await runtime.pendingDeliveries().map(\.id.rawValue)
        XCTAssertEqual(order, ["toolu_B", "toolu_A"])
    }

    // MARK: Timeouts and the first-outcome rule

    func testTimeoutSettlesTheCallAndALateResultIsDiscarded() async throws {
        let clock = ManualClock()
        let geocode = ScriptedExecutor(name: "geocode", policy: ToolPolicy(timeout: .seconds(4)))
        let runtime = try makeRuntime([geocode], clock: clock)
        _ = await runtime.submit(call("toolu_1", "geocode"), cursor: mainCursor)
        await eventually { geocode.inFlight == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .seconds(4))
        await eventually { await runtime.outcome(of: "toolu_1") != nil }
        let outcome = await runtime.outcome(of: "toolu_1")
        XCTAssertEqual(outcome, .timedOut(afterMilliseconds: 4_000))
        // The tool ignores cancellation and answers late.
        geocode.completeNext(with: .success(ToolOutput("too late")))
        await eventually { await runtime.metrics.lateResultsDiscarded == 1 }
        let delivered = await runtime.pendingDeliveries()
        XCTAssertEqual(delivered.map(\.outcome), [.timedOut(afterMilliseconds: 4_000)])
    }

    func testTimedOutToolKeepsItsSlotUntilItReallyReturns() async throws {
        let clock = ManualClock()
        let geocode = ScriptedExecutor(name: "geocode", policy: ToolPolicy(maxConcurrent: 1, timeout: .seconds(1)))
        let runtime = try makeRuntime([geocode], clock: clock)
        _ = await runtime.submit(call("toolu_1", "geocode"), cursor: mainCursor)
        await eventually { geocode.inFlight == 1 && clock.sleeperCount == 1 }
        // Submitted only once the first call holds the slot: two workers racing
        // for one slot may start in either order.
        _ = await runtime.submit(call("toolu_2", "geocode"), cursor: mainCursor)
        clock.advance(by: .seconds(1))
        await eventually { await runtime.phase(of: "toolu_1") == .settled }
        try await Task.sleep(for: .milliseconds(30))
        let secondPhase = await runtime.phase(of: "toolu_2")
        XCTAssertEqual(secondPhase, .queued, "the first attempt is still running, so its slot is still taken")
        XCTAssertEqual(geocode.callCount, 1)
        geocode.completeNext(with: .success(ToolOutput("late")))
        await eventually { await runtime.phase(of: "toolu_2") == .running }
        XCTAssertEqual(geocode.peakConcurrency, 1)
        geocode.completeAll()
    }

    func testCooperativeToolIsCancelledOnTimeout() async throws {
        let clock = ManualClock()
        let tool = ScriptedExecutor(name: "t", policy: ToolPolicy(timeout: .seconds(1)), ignoresCancellation: false)
        let runtime = try makeRuntime([tool], clock: clock)
        _ = await runtime.submit(call("toolu_1", "t"), cursor: mainCursor)
        await eventually { tool.inFlight == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .seconds(1))
        await eventually { tool.inFlight == 0 }
        let outcome = await runtime.outcome(of: "toolu_1")
        XCTAssertEqual(outcome, .timedOut(afterMilliseconds: 1_000))
        // The tool obeying the cancellation is not a late result.
        await eventually { await runtime.metrics.cancelledAttemptsReturned == 1 }
        let late = await runtime.metrics.lateResultsDiscarded
        XCTAssertEqual(late, 0)
    }

    func testCompletionCancelsTheTimer() async throws {
        let clock = ManualClock()
        let tool = ScriptedExecutor(name: "t", policy: ToolPolicy(timeout: .seconds(1)))
        let runtime = try makeRuntime([tool], clock: clock)
        _ = await runtime.submit(call("toolu_1", "t"), cursor: mainCursor)
        await eventually { tool.inFlight == 1 && clock.sleeperCount == 1 }
        tool.completeNext(with: .success(ToolOutput("ok")))
        await eventually { clock.sleeperCount == 0 }
        clock.advance(by: .seconds(5))
        try await Task.sleep(for: .milliseconds(20))
        let outcome = await runtime.outcome(of: "toolu_1")
        XCTAssertEqual(outcome, .succeeded(ToolOutput("ok")))
    }

    // MARK: Concurrency limits

    func testPerToolConcurrencyLimitQueuesTheRest() async throws {
        let scan = ScriptedExecutor(name: "scan", policy: ToolPolicy(maxConcurrent: 2))
        let other = ScriptedExecutor(name: "other", policy: ToolPolicy(maxConcurrent: 1))
        let runtime = try makeRuntime([scan, other])
        for index in 1...4 { _ = await runtime.submit(call("toolu_s\(index)", "scan"), cursor: mainCursor) }
        _ = await runtime.submit(call("toolu_o1", "other"), cursor: mainCursor)
        await eventually { scan.inFlight == 2 && other.inFlight == 1 }
        let phases = await runtime.snapshot().map(\.phase)
        XCTAssertEqual(phases.filter { $0 == .running }.count, 3, "limits are per tool, not global")
        XCTAssertEqual(phases.filter { $0 == .queued }.count, 2)
        scan.completeNext(with: .success(ToolOutput("1")))
        await eventually { scan.callCount == 3 && scan.inFlight == 2 }  // the freed slot went to the third call
        scan.completeAll()
        await eventually { scan.callCount == 4 && scan.inFlight == 1 }
        scan.completeAll()
        other.completeAll()
        await eventually { await runtime.pendingDeliveries().count == 5 }
        XCTAssertEqual(scan.peakConcurrency, 2)
    }

    // MARK: Approval

    func testAlwaysAskWaitsForApprovalThenRuns() async throws {
        let export = ScriptedExecutor(name: "export", policy: ToolPolicy(approval: .alwaysAsk))
        let runtime = try makeRuntime([export])
        let reply = await runtime.submit(call("toolu_1", "export"), cursor: mainCursor)
        XCTAssertEqual(reply, .awaitingApproval(toolID("toolu_1")))
        XCTAssertEqual(reply.immediateReply, .running, "the model is told the call is in progress")
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(export.callCount, 0)
        try await runtime.approve(toolID("toolu_1"))
        await eventually { export.inFlight == 1 }
        export.completeAll()
    }

    func testDenySettlesWithoutRunning() async throws {
        let export = ScriptedExecutor(name: "export", policy: ToolPolicy(approval: .alwaysAsk))
        let runtime = try makeRuntime([export])
        _ = await runtime.submit(call("toolu_1", "export"), cursor: mainCursor)
        try await runtime.deny(toolID("toolu_1"))
        let pending = await runtime.pendingDeliveries()
        XCTAssertEqual(pending.map(\.outcome), [.denied])
        XCTAssertEqual(export.callCount, 0)
        do {
            try await runtime.approve(toolID("toolu_1"))
            XCTFail("approving a denied call must be refused")
        } catch ToolRuntimeError.refused(_, .alreadySettled) {}
    }

    func testAutoPolicyAsksOnlyForSideEffectingTools() async throws {
        let read = ScriptedExecutor(name: "read", policy: ToolPolicy(approval: .auto, risk: .readOnly))
        let write = ScriptedExecutor(name: "write", policy: ToolPolicy(approval: .auto, risk: .sideEffecting))
        let free = ScriptedExecutor(name: "free", policy: ToolPolicy(approval: .alwaysAllow, risk: .sideEffecting))
        let runtime = try makeRuntime([read, write, free])
        let readReply = await runtime.submit(call("toolu_r", "read"), cursor: mainCursor)
        let writeReply = await runtime.submit(call("toolu_w", "write"), cursor: mainCursor)
        let freeReply = await runtime.submit(call("toolu_f", "free"), cursor: mainCursor)
        XCTAssertEqual(readReply, .accepted(toolID("toolu_r")))
        XCTAssertEqual(writeReply, .awaitingApproval(toolID("toolu_w")))
        XCTAssertEqual(freeReply, .accepted(toolID("toolu_f")))
        await eventually { read.inFlight == 1 && free.inFlight == 1 }
        read.completeAll()
        free.completeAll()
    }

    // MARK: Cancellation and errors

    func testUserCancelSettlesAndStopsAQueuedCall() async throws {
        let scan = ScriptedExecutor(name: "scan", policy: ToolPolicy(maxConcurrent: 1))
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        // Submitted only once the first call holds the slot, so toolu_2 is
        // certainly the queued one.
        _ = await runtime.submit(call("toolu_2", "scan"), cursor: mainCursor)
        let queued = await runtime.phase(of: "toolu_2")
        XCTAssertEqual(queued, .queued)
        try await runtime.cancel(toolID("toolu_2"))
        scan.completeAll()
        await eventually { await runtime.pendingDeliveries().count == 2 }
        XCTAssertEqual(scan.callCount, 1, "the cancelled call never started")
        let outcome = await runtime.outcome(of: "toolu_2")
        XCTAssertEqual(outcome, .cancelled(.user))
    }

    func testOnlyModelVisibleErrorsReachTheModel() async throws {
        let tool = ScriptedExecutor(name: "t", policy: ToolPolicy(maxConcurrent: 2))
        let runtime = try makeRuntime([tool])
        _ = await runtime.submit(call("toolu_1", "t"), cursor: mainCursor)
        _ = await runtime.submit(call("toolu_2", "t"), cursor: mainCursor)
        await eventually { tool.inFlight == 2 }
        tool.completeNext(with: .failure(VisibleFailure(modelVisibleMessage: "No photos in that range.")))
        tool.completeNext(with: .failure(SecretFailure()))
        await eventually { await runtime.pendingDeliveries().count == 2 }
        let texts = await runtime.pendingDeliveries().map(\.content)
        XCTAssertEqual(Set(texts), ["No photos in that range.", "The tool failed on the device."])
        XCTAssertFalse(texts.contains { $0.contains("patient") })
    }

    func testLongModelVisibleMessageIsTruncated() {
        let long = String(repeating: "a", count: ToolOutcome.maxMessageLength + 50)
        let outcome = ToolRuntime.outcome(for: VisibleFailure(modelVisibleMessage: long))
        XCTAssertEqual(outcome.modelFacingText.count, ToolOutcome.maxMessageLength)
    }

    // MARK: Conversation changes

    func testNewBranchCancelsUnfinishedWorkAndDropsUndeliveredResults() async throws {
        let scan = ScriptedExecutor(name: "scan", policy: ToolPolicy(maxConcurrent: 2), ignoresCancellation: false)
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_done", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }  // so "done" is the oldest in-flight call
        _ = await runtime.submit(call("toolu_busy", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 2 }
        scan.completeNext(with: .success(ToolOutput("old answer")))
        await eventually { await runtime.pendingDeliveries().count == 1 }

        let edited = ConversationCursor(sessionID: "s1", branchID: "b2")
        await runtime.advance(to: edited)
        let pending = await runtime.pendingDeliveries()
        XCTAssertTrue(pending.isEmpty, "nothing from the abandoned branch is offered")
        let doneDelivery = await runtime.delivery(of: "toolu_done")
        let busyOutcome = await runtime.outcome(of: "toolu_busy")
        let busyDelivery = await runtime.delivery(of: "toolu_busy")
        XCTAssertEqual(doneDelivery, .dropped(.branchAbandoned))
        XCTAssertEqual(busyOutcome, .cancelled(.branchAbandoned))
        XCTAssertEqual(busyDelivery, .dropped(.branchAbandoned))
        await eventually { scan.inFlight == 0 }
    }

    func testAnotherChatKeepsItsCallsAndGetsTheResultWhenTheUserReturns() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        let otherChat = ConversationCursor(sessionID: "s2", branchID: "b1")
        await runtime.advance(to: otherChat)
        let phaseWhileAway = await runtime.phase(of: "toolu_1")
        XCTAssertEqual(phaseWhileAway, .running, "switching chats does not cancel the first chat's work")
        scan.completeNext(with: .success(ToolOutput("for chat 1")))
        await eventually { await runtime.phase(of: "toolu_1") == .settled }
        let offeredInOtherChat = await runtime.pendingDeliveries()
        XCTAssertTrue(offeredInOtherChat.isEmpty, "never offered into another chat")
        let ackInOtherChat = await runtime.acknowledge([toolID("toolu_1")])
        XCTAssertEqual(ackInOtherChat, 0, "and cannot be acknowledged from it")
        let stillOwed = await runtime.delivery(of: "toolu_1")
        XCTAssertEqual(stillOwed, .pending)
        await runtime.advance(to: mainCursor)
        let offeredBack = await runtime.pendingDeliveries().map(\.content)
        XCTAssertEqual(offeredBack, ["for chat 1"])
        // Fetched in chat 1, but the user switches chats before the send is
        // acknowledged: the acknowledgement must not land from the other chat.
        await runtime.advance(to: otherChat)
        let ackAfterSwitch = await runtime.acknowledge([toolID("toolu_1")])
        XCTAssertEqual(ackAfterSwitch, 0)
    }

    func testAnotherChatCanStartToolsButAnAbandonedBranchCannot() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        let backgroundChat = ConversationCursor(sessionID: "s2", branchID: "b1")
        let fromBackground = await runtime.submit(call("toolu_bg", "scan"), cursor: backgroundChat)
        XCTAssertEqual(fromBackground, .accepted(toolID("toolu_bg")), "a response still streaming in another chat may start tools")
        let oldBranch = ConversationCursor(sessionID: "s1", branchID: "b0")
        let fromOldBranch = await runtime.submit(call("toolu_old", "scan"), cursor: oldBranch)
        XCTAssertEqual(fromOldBranch, .rejected(toolID("toolu_old"), .notCurrentConversation))
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
        await eventually { await runtime.phase(of: "toolu_bg") == .settled }
        let offeredHere = await runtime.pendingDeliveries()
        XCTAssertTrue(offeredHere.isEmpty, "its result waits for its own chat")
    }

    func testPendingDeliveriesForAStaleCursorIsEmpty() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
        await eventually { await runtime.pendingDeliveries(for: mainCursor).count == 1 }
        let stale = await runtime.pendingDeliveries(for: ConversationCursor(sessionID: "s1", branchID: "b9"))
        XCTAssertTrue(stale.isEmpty, "the app's idea of the cursor is checked on the actor, with the fetch")
    }

    func testAnOfferForAForgottenCallDoesNotCarryOverToANewCallWithTheSameID() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], configuration: RuntimeConfiguration(maxRetainedHandedOffJobs: 0))
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
        await eventually { await runtime.pendingDeliveries().count == 1 }  // offered, never acknowledged
        // The user edits the request: the result is dropped and, with no retention,
        // forgotten. Back on the original branch the id is reused for a new call.
        await runtime.advance(to: ConversationCursor(sessionID: "s1", branchID: "b2"))
        await runtime.advance(to: mainCursor)
        let snapshotAfterForget = await runtime.snapshot()
        XCTAssertTrue(snapshotAfterForget.isEmpty)
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
        await eventually { await runtime.phase(of: "toolu_1") == .settled }
        let early = await runtime.acknowledge([toolID("toolu_1")])
        XCTAssertEqual(early, 0, "the old offer must not let the new result be acknowledged unseen")
    }

    func testOnlyResultsThatWereOfferedCanBeAcknowledged() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        scan.completeNext(with: .success(ToolOutput("done")))
        await eventually { await runtime.phase(of: "toolu_1") == .settled }
        // Acknowledging straight from a snapshot, before pendingDeliveries()
        // offered it, would mark a result delivered that the model never got.
        let early = await runtime.acknowledge([toolID("toolu_1")])
        XCTAssertEqual(early, 0)
        let offered = await runtime.pendingDeliveries().map(\.id)
        XCTAssertEqual(offered, [toolID("toolu_1")])
        let acknowledged = await runtime.acknowledge(offered)
        XCTAssertEqual(acknowledged, 1)
    }

    func testCloseSessionCancelsUnfinishedCallsAndDropsUnsentResults() async throws {
        let scan = ScriptedExecutor(name: "scan", policy: ToolPolicy(maxConcurrent: 2), ignoresCancellation: false)
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_done", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        _ = await runtime.submit(call("toolu_busy", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 2 }
        scan.completeNext(with: .success(ToolOutput("unsent")))
        await eventually { await runtime.pendingDeliveries().count == 1 }
        await runtime.advance(to: ConversationCursor(sessionID: "s2", branchID: "b1"))
        let affected = try await runtime.closeSession("s1")
        XCTAssertEqual(affected, 2)
        let doneDelivery = await runtime.delivery(of: "toolu_done")
        let busyOutcome = await runtime.outcome(of: "toolu_busy")
        XCTAssertEqual(doneDelivery, .dropped(.sessionEnded))
        XCTAssertEqual(busyOutcome, .cancelled(.sessionEnded))
        await eventually { scan.inFlight == 0 }
        await runtime.advance(to: mainCursor)
        let offered = await runtime.pendingDeliveries()
        XCTAssertTrue(offered.isEmpty)
    }

    func testWithoutCancelAbandonedWorkTheCallFinishesAndIsStillNotOfferedElsewhere() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], configuration: RuntimeConfiguration(cancelAbandonedWork: false))
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        await runtime.advance(to: ConversationCursor(sessionID: "s1", branchID: "b2"))
        let phase = await runtime.phase(of: "toolu_1")
        XCTAssertEqual(phase, .running)
        scan.completeNext(with: .success(ToolOutput("answer")))
        await eventually { await runtime.delivery(of: "toolu_1") == .dropped(.branchAbandoned) }
        let pending = await runtime.pendingDeliveries()
        XCTAssertTrue(pending.isEmpty)
    }

    // MARK: Bounds and observation

    func testHandedOffRecordsAreCompactedOldestFirst() async throws {
        let scan = ScriptedExecutor(name: "scan", policy: ToolPolicy(maxConcurrent: 4))
        let runtime = try makeRuntime([scan], configuration: RuntimeConfiguration(maxRetainedHandedOffJobs: 2))
        for index in 1...4 {
            _ = await runtime.submit(call("toolu_\(index)", "scan"), cursor: mainCursor)
            await eventually { scan.inFlight == 1 }
            scan.completeAll()
            await eventually { await runtime.pendingDeliveries().count == 1 }
            let pending = await runtime.pendingDeliveries()
            await runtime.acknowledge(pending.map(\.id))
        }
        let kept = await runtime.snapshot().map(\.id.rawValue)
        XCTAssertEqual(kept, ["toolu_3", "toolu_4"])
        let compacted = await runtime.metrics.recordsCompacted
        XCTAssertEqual(compacted, 2)
    }

    func testObserverGetsCurrentStateThenChanges() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        let stream = await runtime.observe()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        XCTAssertEqual(initial, [])
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        let afterSubmit = await iterator.next()
        XCTAssertEqual(afterSubmit?.map(\.id.rawValue), ["toolu_1"])
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
        await runtime.shutdown()
        // Drains to the end without hanging once the runtime shuts down.
        while await iterator.next() != nil {}
    }

    func testNothingIsOfferedAfterShutdown() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan])
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        scan.completeAll()
        await eventually { await runtime.phase(of: "toolu_1") == .settled }
        await runtime.shutdown()
        // It could be sent but never acknowledged, so the next runtime would send it again.
        let offered = await runtime.pendingDeliveries()
        XCTAssertTrue(offered.isEmpty, "a stopped runtime offers nothing")
        let acknowledged = await runtime.acknowledge([toolID("toolu_1")])
        XCTAssertEqual(acknowledged, 0)
    }

    func testShutdownStopsWritesAndRejectsWork() async throws {
        let journal = FlakyJournal()
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], journal: journal)
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { await runtime.phase(of: "toolu_1") == .running && scan.inFlight == 1 }
        await runtime.shutdown()
        let saves = journal.saveCount
        scan.completeAll()  // the tool ignores cancellation and answers after shutdown
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(journal.saveCount, saves, "nothing written after shutdown")
        XCTAssertEqual(journal.records.first?.phase, .running, "left exactly as a killed process would leave it")
        let phaseInMemory = await runtime.phase(of: "toolu_1")
        XCTAssertEqual(phaseInMemory, .running, "a result arriving after shutdown changes nothing, in memory either")
        let reply = await runtime.submit(call("toolu_2", "scan"), cursor: mainCursor)
        XCTAssertEqual(reply, .rejected(toolID("toolu_2"), .shutDown))
        // A stream retry of the accepted call is still a duplicate, not an error:
        // the next runtime on this journal owes its real result.
        let retried = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        XCTAssertEqual(retried, .duplicate(toolID("toolu_1"), phase: .running))
        XCTAssertNil(retried.immediateReply)
    }

    func testRejectedIDKeepsItsRejectionAfterShutdown() async throws {
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], configuration: RuntimeConfiguration(maxInputBytes: 16))
        let tooBig = call("toolu_1", "scan", .string(String(repeating: "x", count: 64)))
        let first = await runtime.submit(tooBig, cursor: mainCursor)
        XCTAssertEqual(first, .rejected(toolID("toolu_1"), .inputTooLarge))
        await runtime.shutdown()
        // The model already has the "too large" error: a stream retry must not now
        // get a different one ("the runtime has stopped").
        let retried = await runtime.submit(tooBig, cursor: mainCursor)
        XCTAssertEqual(retried, .rejected(toolID("toolu_1"), .inputTooLarge))
    }

    func testJournalWriteFailureAfterAcceptanceIsCountedAndHealedByTheNextWrite() async throws {
        let journal = FlakyJournal()
        let scan = ScriptedExecutor(name: "scan")
        let runtime = try makeRuntime([scan], journal: journal)
        _ = await runtime.submit(call("toolu_1", "scan"), cursor: mainCursor)
        await eventually { scan.inFlight == 1 }
        journal.setFailing(true)
        scan.completeNext(with: .success(ToolOutput("ok")))
        await eventually { await runtime.metrics.journalWriteFailures > 0 }
        XCTAssertNotEqual(journal.records.first?.phase, .settled, "the failed write left the old state on disk")
        let offeredWhileUnsaved = await runtime.pendingDeliveries()
        XCTAssertTrue(offeredWhileUnsaved.isEmpty, "a settlement that is not on disk is not offered")
        journal.setFailing(false)
        let pending = await runtime.pendingDeliveries()  // retries the save first
        XCTAssertEqual(pending.map(\.content), ["ok"])
        XCTAssertEqual(journal.records.first?.phase, .settled)
        await runtime.acknowledge(pending.map(\.id))
        XCTAssertEqual(journal.records.first?.delivery, .delivered, "one good write stores the full set")
    }
}

import XCTest
@testable import AsyncToolRuntime

typealias Transition = (ToolJobRecord, JobEvent) -> Result<ToolJobRecord, TransitionError>

let sampleOutcomes: [ToolOutcome] = [
    .succeeded(ToolOutput("ok")), .failed(message: "boom"), .denied,
    .timedOut(afterMilliseconds: 5), .cancelled(.user), .cancelled(.branchAbandoned), .interrupted,
]

let allEvents: [JobEvent] = [.approve, .start, .requeue, .markDelivered, .drop(.branchAbandoned), .drop(.sessionEnded)]
    + sampleOutcomes.map { .settle($0, sequence: 99) }

func jobRecord(_ phase: JobPhase, outcome: ToolOutcome? = nil, delivery: DeliveryState = .pending) -> ToolJobRecord {
    ToolJobRecord(
        id: toolID("toolu_sm"), toolName: "t", input: .null, cursor: mainCursor,
        phase: phase, outcome: outcome, delivery: delivery, submittedSequence: 0,
        settledSequence: outcome == nil ? nil : 1)
}

/// Checks "first outcome wins" and "handed off at most once" against any
/// transition function. Returns one line per violation.
func lifecycleViolations(_ apply: Transition) -> [String] {
    var violations: [String] = []
    for outcome in sampleOutcomes {
        let settled = jobRecord(.settled, outcome: outcome)
        for event in allEvents {
            guard case .success(let next) = apply(settled, event) else { continue }
            if next.outcome != outcome || next.phase != .settled || next.settledSequence != settled.settledSequence {
                violations.append("\(event) changed settled outcome \(outcome)")
            }
        }
        for handedOff in [DeliveryState.delivered, .dropped(.sessionEnded)] {
            let done = jobRecord(.settled, outcome: outcome, delivery: handedOff)
            for event in allEvents {
                if case .success(let next) = apply(done, event), next != done {
                    violations.append("\(event) changed a handed-off record")
                }
            }
        }
    }
    for phase in [JobPhase.awaitingApproval, .queued, .running] {
        for event in [JobEvent.markDelivered, .drop(.sessionEnded)] {
            if case .success = apply(jobRecord(phase), event) {
                violations.append("\(event) handed off an unsettled \(phase) call")
            }
        }
    }
    return violations
}

final class StateMachineTests: XCTestCase {
    private let real: Transition = { $0.applying($1) }

    func testRealTransitionHasNoLifecycleViolations() {
        XCTAssertEqual(lifecycleViolations(real), [])
    }

    func testCheckerCatchesAnImplementationThatLetsALateResultOverwrite() {
        // A plausible bug: "settle" that forgets to check whether the call already settled.
        let broken: Transition = { record, event in
            if case .settle(let outcome, let sequence) = event {
                var next = record
                next.phase = .settled
                next.outcome = outcome
                next.settledSequence = sequence
                return .success(next)
            }
            return record.applying(event)
        }
        XCTAssertFalse(lifecycleViolations(broken).isEmpty)
    }

    func testCheckerCatchesAnImplementationThatDeliversTwice() {
        let broken: Transition = { record, event in
            if case .markDelivered = event, record.phase == .settled {
                var next = record
                next.delivery = .delivered
                next.attempt += 1  // any visible change counts
                return .success(next)
            }
            return record.applying(event)
        }
        XCTAssertFalse(lifecycleViolations(broken).isEmpty)
    }

    func testHappyPathAwaitingApprovalToDelivered() throws {
        var current = jobRecord(.awaitingApproval)
        current = try current.applying(.approve).get()
        XCTAssertEqual(current.phase, .queued)
        current = try current.applying(.start).get()
        XCTAssertEqual(current.phase, .running)
        XCTAssertEqual(current.attempt, 1)
        current = try current.applying(.settle(.succeeded(ToolOutput("done")), sequence: 7)).get()
        XCTAssertEqual(current.outcome, .succeeded(ToolOutput("done")))
        XCTAssertEqual(current.settledSequence, 7)
        current = try current.applying(.markDelivered).get()
        XCTAssertEqual(current.delivery, .delivered)
    }

    func testSucceededAndTimedOutRequireTheToolToHaveRun() {
        for phase in [JobPhase.awaitingApproval, .queued] {
            for outcome in [ToolOutcome.succeeded(ToolOutput("x")), .timedOut(afterMilliseconds: 1)] {
                XCTAssertEqual(jobRecord(phase).applying(.settle(outcome, sequence: 1)), .failure(.illegal(phase: phase)))
            }
        }
    }

    func testDeniedOnlyFromAwaitingApproval() {
        XCTAssertNoThrow(try jobRecord(.awaitingApproval).applying(.settle(.denied, sequence: 1)).get())
        for phase in [JobPhase.queued, .running] {
            XCTAssertEqual(jobRecord(phase).applying(.settle(.denied, sequence: 1)), .failure(.illegal(phase: phase)))
        }
    }

    func testInterruptedOnlyFromQueuedOrRunning() {
        XCTAssertEqual(
            jobRecord(.awaitingApproval).applying(.settle(.interrupted, sequence: 1)),
            .failure(.illegal(phase: .awaitingApproval)))
        XCTAssertNoThrow(try jobRecord(.queued).applying(.settle(.interrupted, sequence: 1)).get())
        XCTAssertNoThrow(try jobRecord(.running).applying(.settle(.interrupted, sequence: 1)).get())
    }

    func testCancelAndFailAllowedFromEveryUnsettledPhase() {
        for phase in [JobPhase.awaitingApproval, .queued, .running] {
            XCTAssertNoThrow(try jobRecord(phase).applying(.settle(.cancelled(.user), sequence: 1)).get())
            XCTAssertNoThrow(try jobRecord(phase).applying(.settle(.failed(message: "x"), sequence: 1)).get())
        }
    }

    func testRequeueOnlyFromRunningAndStartOnlyFromQueued() {
        XCTAssertEqual(jobRecord(.queued).applying(.requeue), .failure(.illegal(phase: .queued)))
        XCTAssertEqual(jobRecord(.running).applying(.start), .failure(.illegal(phase: .running)))
        XCTAssertEqual(jobRecord(.settled, outcome: .denied).applying(.start), .failure(.alreadySettled))
    }

    func testDeliveryEventsNeedASettledCall() {
        XCTAssertEqual(jobRecord(.running).applying(.markDelivered), .failure(.notSettled))
        XCTAssertEqual(
            jobRecord(.settled, outcome: .denied, delivery: .delivered).applying(.drop(.sessionEnded)),
            .failure(.alreadyHandedOff))
    }

    func testAttemptCounterSaturatesInsteadOfTrapping() throws {
        var current = jobRecord(.queued)
        current.attempt = .max
        XCTAssertEqual(try current.applying(.start).get().attempt, .max)
    }

    func testOutcomeErrorFlagAndText() {
        XCTAssertFalse(ToolOutcome.succeeded(ToolOutput("hi")).isError)
        XCTAssertEqual(ToolOutcome.succeeded(ToolOutput("hi")).modelFacingText, "hi")
        for outcome in sampleOutcomes.dropFirst() {
            XCTAssertTrue(outcome.isError, "\(outcome)")
            XCTAssertFalse(outcome.modelFacingText.isEmpty)
        }
        XCTAssertTrue(ToolOutcome.timedOut(afterMilliseconds: 4_000).modelFacingText.contains("4000 ms"))
        // Neither a timeout nor a cancellation claims the tool really stopped.
        XCTAssertTrue(ToolOutcome.timedOut(afterMilliseconds: 1).modelFacingText.contains("may still do so"))
        XCTAssertTrue(ToolOutcome.cancelled(.user).modelFacingText.contains("may already have done so"))
    }
}

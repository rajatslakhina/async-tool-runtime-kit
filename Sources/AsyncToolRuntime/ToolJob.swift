import Foundation

/// Why a call was cancelled before it produced a result.
public enum CancelReason: String, Sendable, Codable {
    case user
    case branchAbandoned
    case sessionEnded
}

/// Why a settled result was never sent.
public enum DropReason: String, Sendable, Codable {
    case branchAbandoned
    case sessionEnded
}

/// The one final result of a call. Once a record holds an outcome it never changes.
public enum ToolOutcome: Hashable, Sendable, Codable {
    case succeeded(ToolOutput)
    case failed(message: String)
    case denied
    case timedOut(afterMilliseconds: Int64)
    case cancelled(CancelReason)
    case interrupted

    /// Longest failure message passed to the model.
    public static let maxMessageLength = 2_000

    /// Maps to `is_error` on the `tool_result`.
    public var isError: Bool {
        if case .succeeded = self { return false }
        return true
    }

    /// The `content` of the final `tool_result`.
    public var modelFacingText: String {
        switch self {
        case .succeeded(let output):
            return output.text
        case .failed(let message):
            return message
        case .denied:
            return "The user declined to run this tool."
        case .timedOut(let milliseconds):
            return "The tool did not finish within \(milliseconds) ms. It was asked to stop; "
                + "if it changes anything, it may still do so."
        case .cancelled(.user):
            return "The user cancelled this tool call. If it had already started, it was asked to stop; "
                + "if it changes anything, it may already have done so, or still do so."
        case .cancelled(.branchAbandoned), .cancelled(.sessionEnded):
            return "This tool call was cancelled because the conversation moved on."
        case .interrupted:
            return "The app was closed while this tool was running, so its result is unknown. "
                + "If the tool changes anything, it may already have done so."
        }
    }
}

/// Where a call is in its life.
public enum JobPhase: String, Sendable, Codable {
    case awaitingApproval
    case queued
    case running
    case settled
}

/// What happened to a settled outcome on its way to the model.
public enum DeliveryState: Hashable, Sendable, Codable {
    /// Not handed off yet. Unsettled calls are always `pending`.
    case pending
    /// The transport acknowledged it. Never offered again.
    case delivered
    /// Never offered, because its conversation branch is gone.
    case dropped(DropReason)

    public var isHandedOff: Bool { self != .pending }
}

/// Everything the journal keeps about one call.
public struct ToolJobRecord: Hashable, Sendable, Codable, Identifiable {
    public let id: ToolUseID
    public let toolName: String
    public let input: JSONValue
    public let cursor: ConversationCursor
    public internal(set) var phase: JobPhase
    public internal(set) var outcome: ToolOutcome?
    public internal(set) var delivery: DeliveryState
    /// Number of times `execute` has been started for this call.
    public internal(set) var attempt: Int
    /// Monotonic order of submission (stable sort key for snapshots).
    public let submittedSequence: UInt64
    /// Monotonic order of settling; deliveries go out in this order.
    public internal(set) var settledSequence: UInt64?

    public init(
        id: ToolUseID,
        toolName: String,
        input: JSONValue,
        cursor: ConversationCursor,
        phase: JobPhase,
        outcome: ToolOutcome? = nil,
        delivery: DeliveryState = .pending,
        attempt: Int = 0,
        submittedSequence: UInt64,
        settledSequence: UInt64? = nil
    ) {
        self.id = id
        self.toolName = toolName
        self.input = input
        self.cursor = cursor
        self.phase = phase
        self.outcome = outcome
        self.delivery = delivery
        self.attempt = max(0, attempt)
        self.submittedSequence = submittedSequence
        self.settledSequence = settledSequence
    }
}

/// Everything that can happen to a call. `ToolJobRecord.applying(_:)` is the only
/// place a record changes, and it is a pure function, so the whole lifecycle is
/// testable without a runtime.
public enum JobEvent: Hashable, Sendable {
    case approve
    case start
    /// Back to `queued`, for a crash-interrupted call whose tool may be rerun.
    case requeue
    case settle(ToolOutcome, sequence: UInt64)
    case markDelivered
    case drop(DropReason)
}

public enum TransitionError: Error, Hashable, Sendable {
    /// The call already has its one outcome. Late results land here and are discarded.
    case alreadySettled
    /// Delivery events need a settled call.
    case notSettled
    /// Delivered or dropped already.
    case alreadyHandedOff
    /// The event makes no sense in this phase (for example `.denied` for a running call).
    case illegal(phase: JobPhase)
}

extension ToolJobRecord {
    /// Returns the record after `event`, or why the event is refused.
    ///
    /// Invariants this function enforces (each one has a test and a mutant in
    /// `scripts/mutation-check.sh`):
    /// - First outcome wins: nothing changes a settled outcome.
    /// - `.succeeded` and `.timedOut` only come from `running` (the tool ran).
    /// - `.denied` only comes from `awaitingApproval`.
    /// - A call is delivered or dropped at most once, and only after it settled.
    public func applying(_ event: JobEvent) -> Result<ToolJobRecord, TransitionError> {
        var next = self
        switch event {
        case .approve:
            guard phase == .awaitingApproval else { return .failure(refusal) }
            next.phase = .queued

        case .start:
            guard phase == .queued else { return .failure(refusal) }
            next.phase = .running
            next.attempt = attempt == .max ? attempt : attempt + 1

        case .requeue:
            guard phase == .running else { return .failure(refusal) }
            next.phase = .queued

        case .settle(let outcome, let sequence):
            guard phase != .settled else { return .failure(.alreadySettled) }
            switch outcome {
            case .succeeded, .timedOut:
                guard phase == .running else { return .failure(.illegal(phase: phase)) }
            case .denied:
                guard phase == .awaitingApproval else { return .failure(.illegal(phase: phase)) }
            case .interrupted:
                guard phase == .running || phase == .queued else { return .failure(.illegal(phase: phase)) }
            case .failed, .cancelled:
                break
            }
            next.phase = .settled
            next.outcome = outcome
            next.settledSequence = sequence

        case .markDelivered:
            guard phase == .settled else { return .failure(.notSettled) }
            guard delivery == .pending else { return .failure(.alreadyHandedOff) }
            next.delivery = .delivered

        case .drop(let reason):
            guard phase == .settled else { return .failure(.notSettled) }
            guard delivery == .pending else { return .failure(.alreadyHandedOff) }
            next.delivery = .dropped(reason)
        }
        return .success(next)
    }

    private var refusal: TransitionError {
        phase == .settled ? .alreadySettled : .illegal(phase: phase)
    }
}

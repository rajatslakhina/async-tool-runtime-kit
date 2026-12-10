import Foundation

/// Limits for the whole runtime. Out-of-range values are clamped.
public struct RuntimeConfiguration: Sendable {
    /// Calls not yet handed off (unsettled, or settled and undelivered) that the
    /// runtime will hold. A call beyond this is rejected at once with an error
    /// result: backpressure the model can see, instead of unbounded memory.
    public let maxPendingJobs: Int
    /// Delivered or dropped records kept so a late duplicate `tool_use_id` is
    /// still recognised. The oldest are removed first.
    public let maxRetainedHandedOffJobs: Int
    /// Cancel unfinished calls when their branch is abandoned (saves battery and
    /// data). When false they run on and their results are dropped.
    public let cancelAbandonedWork: Bool
    /// Largest tool input accepted, in bytes of encoded JSON. Every journal write
    /// rewrites every stored input, so a hostile or runaway input must not get in.
    public let maxInputBytes: Int

    public init(
        maxPendingJobs: Int = 32,
        maxRetainedHandedOffJobs: Int = 256,
        cancelAbandonedWork: Bool = true,
        maxInputBytes: Int = 64 * 1_024
    ) {
        self.maxPendingJobs = max(1, maxPendingJobs)
        self.maxRetainedHandedOffJobs = max(0, maxRetainedHandedOffJobs)
        self.cancelAbandonedWork = cancelAbandonedWork
        self.maxInputBytes = max(2, maxInputBytes)  // "{}" is the smallest object
    }
}

/// What `submit` decided. Send the model the `immediateReply` right away.
public enum SubmitReply: Hashable, Sendable {
    /// Journaled and started (or queued behind the tool's concurrency limit).
    case accepted(ToolUseID)
    /// Journaled; waits for `approve` or `deny`.
    case awaitingApproval(ToolUseID)
    /// This `tool_use_id` is already known with the same input; nothing new was
    /// started. The original immediate reply stands, and the final result (if
    /// any is still owed) comes through `pendingDeliveries()`.
    case duplicate(ToolUseID, phase: JobPhase)
    /// Not journaled and not started. A repeat of the same id with the same input
    /// gets the same rejection while this runtime remembers it (see the README's
    /// limits: rejections are not journaled). A repeat looks like a first
    /// rejection: send its error only if your transcript does not already hold a
    /// `tool_result` for this id.
    case rejected(ToolUseID, RejectReason)

    /// What to put in the `tool_result` you send now, or nil to send nothing new.
    ///
    /// nil for a duplicate (the id already has its reply) and for a
    /// `.conflictingDuplicate` rejection: that id already has, or is owed, an
    /// answer, and sending an error for it would give the model two different
    /// final results for one id. Log it as a protocol error instead.
    public var immediateReply: ImmediateReply? {
        switch self {
        case .accepted, .awaitingApproval: return .running
        case .duplicate: return nil
        case .rejected(_, .conflictingDuplicate): return nil
        case .rejected(_, let reason): return .error(reason.modelFacingText)
        }
    }
}

/// The two shapes of an immediate `tool_result`.
public enum ImmediateReply: Hashable, Sendable {
    /// The async-tools "running" placeholder: the real result follows later.
    case running
    /// A final error result, sent now with `is_error: true`.
    case error(String)
}

public enum RejectReason: String, Hashable, Sendable {
    case unknownTool
    /// Same `tool_use_id`, different input: not a retry, so nothing is reused.
    case conflictingDuplicate
    case overCapacity
    /// The journal could not record the call, so the runtime will not promise a result.
    case journalUnavailable
    /// The input holds NaN or infinity, which JSON cannot store.
    case unencodableInput
    /// The encoded input is larger than `RuntimeConfiguration.maxInputBytes`.
    case inputTooLarge
    /// The call belongs to an abandoned branch of the open conversation.
    case notCurrentConversation
    case shutDown

    public var modelFacingText: String {
        switch self {
        case .unknownTool: return "This app has no tool with that name."
        case .conflictingDuplicate: return "This tool_use id was already used with different input."
        case .overCapacity: return "Too many tool calls are already in progress on this device. Try again later."
        case .journalUnavailable: return "The app could not record this tool call, so it was not started."
        case .unencodableInput: return "The tool input contains a number that is not finite."
        case .inputTooLarge: return "The tool input is too large for this app to accept."
        case .notCurrentConversation: return "This tool call belongs to an earlier version of the conversation."
        case .shutDown: return "The tool runtime has stopped."
        }
    }
}

/// A final result ready to send as a `tool_result`.
public struct OutgoingToolResult: Hashable, Sendable, Identifiable {
    public let id: ToolUseID
    public let toolName: String
    public let outcome: ToolOutcome
    /// The `content` field.
    public var content: String { outcome.modelFacingText }
    /// The `is_error` field.
    public var isError: Bool { outcome.isError }
}

/// What `ToolRuntime.init` found in the journal and repaired.
public struct RecoveryReport: Hashable, Sendable {
    /// Were running when the process died; now settled as `.interrupted`.
    public internal(set) var interrupted: [ToolUseID] = []
    /// Were running, and their tool allows a rerun; back in the queue.
    public internal(set) var requeued: [ToolUseID] = []
    /// Were queued and had never started; they start on `resumeRecoveredWork()`.
    public internal(set) var notYetStarted: [ToolUseID] = []
    /// Still waiting for the user.
    public internal(set) var awaitingApproval: [ToolUseID] = []
    /// Their tool is no longer registered: settled as `.interrupted` if they were
    /// running (they may have acted), otherwise as failed.
    public internal(set) var unknownTool: [ToolUseID] = []
    /// Settled before the process died and still owed to the model. (Calls this
    /// recovery settled and still owes are listed under `interrupted` and
    /// `unknownTool`; calls of an abandoned branch are dropped and listed nowhere.)
    public internal(set) var undelivered: [ToolUseID] = []

    public init() {}
}

public enum ToolRuntimeError: Error, Equatable, Sendable {
    case unknownJob(ToolUseID)
    case refused(ToolUseID, TransitionError)
    /// The change could not be recorded, so it was not made. The id is nil for
    /// a change that is not about one call (`closeSession`).
    case journalUnavailable(ToolUseID?)
    case shutDown
}

/// Counters for observability and tests.
public struct RuntimeMetrics: Hashable, Sendable {
    /// Results that arrived after the call had already settled (timed out, or
    /// cancelled) and were discarded. The first outcome always wins.
    public internal(set) var lateResultsDiscarded = 0
    /// Tools that stopped because their attempt was cancelled (a timeout,
    /// `cancel`, an abandoned branch) and returned after the call had settled.
    /// Expected, and not counted as late results.
    public internal(set) var cancelledAttemptsReturned = 0
    /// Journal writes that threw. A failed write of a submit, an approval, a
    /// denial, a cancellation, `closeSession` or a start means that change is not
    /// made. Any other failed write keeps the in-memory state, offers no results
    /// until a later write succeeds, and that write stores the full set.
    public internal(set) var journalWriteFailures = 0
    /// Records removed by the retention limit.
    public internal(set) var recordsCompacted = 0

    public init() {}
}

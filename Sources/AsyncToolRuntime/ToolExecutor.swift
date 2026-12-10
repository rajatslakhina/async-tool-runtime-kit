import Foundation

/// Who decides whether a call may run. The three names follow Claude Managed
/// Agents' permission policies; what `.auto` means here is this package's own
/// mapping (see `ToolPolicy.requiresApproval`), not a claim about how the
/// hosted service decides.
public enum ApprovalPolicy: String, Sendable, Codable {
    /// Read-only tools run at once; side-effecting tools wait for the user.
    case auto
    /// Every call waits for the user.
    case alwaysAsk
    /// Every call runs at once.
    case alwaysAllow
}

/// What a tool can do to the world outside the app's own memory.
public enum ToolRisk: String, Sendable, Codable {
    /// Reads data the user already granted (a photo scan, an on-device model pass).
    case readOnly
    /// Shares, writes, sends or spends something.
    case sideEffecting
}

/// What recovery does with a call that was running when the process died.
public enum InterruptionPolicy: String, Sendable, Codable {
    /// Send the model an error result saying the work was interrupted. The safe default.
    case reportInterrupted
    /// Run it again from the start. Only for tools whose `execute` is idempotent:
    /// the first attempt may have finished its side effects before the process died.
    case rerunFromStart
}

/// Per-tool limits and rules. Out-of-range values are clamped rather than trapped.
public struct ToolPolicy: Sendable {
    /// Upper bound for `timeout`. Also keeps the millisecond arithmetic far from overflow.
    public static let maxTimeout: Duration = .seconds(86_400)
    public static let minTimeout: Duration = .milliseconds(1)

    /// Calls of this tool allowed to run at the same time (at least 1).
    public let maxConcurrent: Int
    /// How long one attempt may run once it has a slot. Waiting for approval or
    /// for a slot does not count.
    public let timeout: Duration
    public let approval: ApprovalPolicy
    public let risk: ToolRisk
    public let interruption: InterruptionPolicy

    public init(
        maxConcurrent: Int = 1,
        timeout: Duration = .seconds(60),
        approval: ApprovalPolicy = .auto,
        risk: ToolRisk = .readOnly,
        interruption: InterruptionPolicy = .reportInterrupted
    ) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.timeout = min(max(timeout, Self.minTimeout), Self.maxTimeout)
        self.approval = approval
        self.risk = risk
        self.interruption = interruption
    }

    /// Whether a new call starts in `awaitingApproval`.
    public var requiresApproval: Bool {
        switch approval {
        case .alwaysAllow: return false
        case .alwaysAsk: return true
        case .auto: return risk == .sideEffecting
        }
    }

    /// `timeout` in whole milliseconds (rounded down), for the model-facing message.
    public var timeoutMilliseconds: Int64 {
        let parts = timeout.components
        let wholeSeconds = Saturating.multiply(parts.seconds, 1_000)
        return Saturating.add(wholeSeconds, parts.attoseconds / 1_000_000_000_000_000)
    }
}

/// The text a tool hands back to the model.
public struct ToolOutput: Hashable, Sendable, Codable {
    public let text: String
    public init(_ text: String) { self.text = text }
}

/// Adopt this on an error whose message is safe to show the model. Any other
/// error becomes a generic message, so an internal description (a file path, a
/// user's record) never ends up in the transcript by accident.
public protocol ModelVisibleError: Error {
    var modelVisibleMessage: String { get }
}

/// One slow, local tool: a HealthKit export, an on-device model pass, a photo scan,
/// anything the app runs itself while the model keeps working.
public protocol ToolExecutor: Sendable {
    /// Must match the `name` in the tool definition sent to the API.
    var name: String { get }
    var policy: ToolPolicy { get }
    /// Should honour cancellation. If it does not, a timed-out or cancelled call
    /// keeps its concurrency slot until it returns (the slot is only released
    /// when the work has really stopped), but its result is discarded.
    func execute(_ input: JSONValue) async throws -> ToolOutput
}

enum Saturating {
    static func add(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = a.addingReportingOverflow(b)
        guard overflow else { return value }
        return b > 0 ? .max : .min
    }

    static func multiply(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = a.multipliedReportingOverflow(by: b)
        guard overflow else { return value }
        return (a < 0) == (b < 0) ? .max : .min
    }

    static func increment(_ value: UInt64) -> UInt64 {
        let (next, overflow) = value.addingReportingOverflow(1)
        return overflow ? .max : next
    }
}

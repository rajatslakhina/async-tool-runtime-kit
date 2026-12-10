import Foundation
import XCTest
@testable import AsyncToolRuntime

/// A clock that only moves when the test says so.
final class ManualClock: RuntimeClock, @unchecked Sendable {
    // @unchecked: all mutable state is guarded by `lock`.
    private let lock = NSLock()
    private var now: Duration = .zero
    private var nextID: UInt64 = 0
    private var sleepers: [UInt64: (deadline: Duration, continuation: CheckedContinuation<Void, any Error>)] = [:]

    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func sleep(for duration: Duration) async throws {
        let id: UInt64 = lock.withLock {
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelledAlready: Bool = lock.withLock {
                    // The cancel flag is set before the handler runs, and the handler
                    // takes the same lock, so checking here closes the race.
                    if Task.isCancelled { return true }
                    sleepers[id] = (now + duration, continuation)
                    return false
                }
                if cancelledAlready { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let sleeper = lock.withLock { sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due: [CheckedContinuation<Void, any Error>] = lock.withLock {
            now += duration
            let ready = sleepers.filter { $0.value.deadline <= now }.sorted { $0.value.deadline < $1.value.deadline }
            for entry in ready { sleepers[entry.key] = nil }
            return ready.map(\.value.continuation)
        }
        for continuation in due { continuation.resume() }
    }
}

/// An executor whose calls finish only when the test finishes them.
final class ScriptedExecutor: ToolExecutor, @unchecked Sendable {
    // @unchecked: all mutable state is guarded by `lock`.
    let name: String
    let policy: ToolPolicy
    /// When true, `execute` ignores cancellation (a badly behaved tool).
    let ignoresCancellation: Bool
    private let lock = NSLock()
    private var waiting: [(token: UInt64, input: JSONValue, continuation: CheckedContinuation<ToolOutput, any Error>)] = []
    private var nextToken: UInt64 = 0
    private var started = 0
    private var running = 0
    private var maxRunning = 0

    init(name: String, policy: ToolPolicy = ToolPolicy(), ignoresCancellation: Bool = true) {
        self.name = name
        self.policy = policy
        self.ignoresCancellation = ignoresCancellation
    }

    var callCount: Int { lock.withLock { started } }
    var inFlight: Int { lock.withLock { waiting.count } }
    var peakConcurrency: Int { lock.withLock { maxRunning } }
    var inputs: [JSONValue] { lock.withLock { waiting.map(\.input) } }

    func execute(_ input: JSONValue) async throws -> ToolOutput {
        lock.withLock {
            started += 1
            running += 1
            maxRunning = max(maxRunning, running)
        }
        defer { lock.withLock { running -= 1 } }
        let token: UInt64 = lock.withLock {
            nextToken += 1
            return nextToken
        }
        if ignoresCancellation {
            return try await withCheckedThrowingContinuation { continuation in
                lock.withLock { waiting.append((token, input, continuation)) }
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelledAlready: Bool = lock.withLock {
                    if Task.isCancelled { return true }
                    waiting.append((token, input, continuation))
                    return false
                }
                if cancelledAlready { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            // Only this call's continuation: other calls of the same tool keep running.
            let mine: CheckedContinuation<ToolOutput, any Error>? = lock.withLock {
                guard let index = waiting.firstIndex(where: { $0.token == token }) else { return nil }
                return waiting.remove(at: index).continuation
            }
            mine?.resume(throwing: CancellationError())
        }
    }

    /// Finishes the oldest in-flight call. Returns false if none is in flight.
    @discardableResult
    func completeNext(with result: Result<ToolOutput, any Error>) -> Bool {
        let next: CheckedContinuation<ToolOutput, any Error>? = lock.withLock {
            guard !waiting.isEmpty else { return nil }
            return waiting.removeFirst().continuation
        }
        guard let next else { return false }
        next.resume(with: result)
        return true
    }

    /// Finishes the calls in flight right now, and only those. Finishing one can
    /// free a slot for a queued call; that call must not be finished by the same
    /// sweep, or a test waiting for it to be in flight would wait forever.
    func completeAll() {
        let count = inFlight
        for _ in 0..<count {
            completeNext(with: .success(ToolOutput("drained")))
        }
    }
}

/// A journal whose writes can be made to fail.
final class FlakyJournal: ToolJournal, @unchecked Sendable {
    // @unchecked: all mutable state is guarded by `lock`.
    private let lock = NSLock()
    private var stored: [ToolJobRecord] = []
    private var failing = false
    private var saves = 0

    init(records: [ToolJobRecord] = []) { stored = records }

    var saveCount: Int { lock.withLock { saves } }
    var records: [ToolJobRecord] { lock.withLock { stored } }
    func setFailing(_ value: Bool) { lock.withLock { failing = value } }

    struct WriteFailed: Error {}

    func load() throws -> [ToolJobRecord] { lock.withLock { stored } }
    func save(_ records: [ToolJobRecord]) throws {
        try lock.withLock {
            if failing { throw WriteFailed() }
            saves += 1
            stored = records
        }
    }
}

struct VisibleFailure: ModelVisibleError {
    let modelVisibleMessage: String
}

struct SecretFailure: Error, CustomStringConvertible {
    var description: String { "/private/var/mobile/patient-1234.json not found" }
}

let mainCursor = ConversationCursor(sessionID: "s1", branchID: "b1")

func toolID(_ raw: String) -> ToolUseID {
    guard let id = ToolUseID(raw) else {
        // Only reachable if a test passes an empty or over-long literal: a bug in the test itself.
        preconditionFailure("invalid tool_use id literal in a test: \(raw)")
    }
    return id
}

func call(_ id: String, _ tool: String, _ input: JSONValue = .object([:])) -> ToolCall {
    ToolCall(id: toolID(id), toolName: tool, input: input)
}

/// Polls `condition` until it holds or the budget runs out: about ten seconds by
/// default (generous, for a loaded CI runner under Thread Sanitizer; a passing
/// condition returns at once). `scripts/mutation-check.sh` sets
/// `EVENTUALLY_BUDGET_MS` lower so each mutant fails fast; its unmutated baseline
/// runs with the same budget and must pass.
func eventually(
    _ message: String = "condition never became true",
    file: StaticString = #filePath, line: UInt = #line,
    _ condition: @Sendable () async -> Bool
) async {
    let budget = ProcessInfo.processInfo.environment["EVENTUALLY_BUDGET_MS"].flatMap(Int.init) ?? 10_000
    for _ in 0..<max(1, budget) {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    XCTFail(message, file: file, line: line)
}

extension ToolRuntime {
    func phase(of id: String) -> JobPhase? {
        snapshot().first { $0.id.rawValue == id }?.phase
    }

    func outcome(of id: String) -> ToolOutcome? {
        snapshot().first { $0.id.rawValue == id }?.outcome
    }

    func delivery(of id: String) -> DeliveryState? {
        snapshot().first { $0.id.rawValue == id }?.delivery
    }
}

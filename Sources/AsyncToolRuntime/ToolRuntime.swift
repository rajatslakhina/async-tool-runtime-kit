import Foundation

/// Runs an in-app agent's slow, local tools while the model keeps working.
///
/// The flow, with Claude async tools:
/// 1. A response contains a `tool_use` block. Call `submit(_:)`. The call is
///    written to the journal *before* `submit` returns, then you send the
///    model `reply.immediateReply` (the "running" placeholder) at once.
/// 2. The tool runs in the background under its own concurrency limit and
///    timeout, after the user approves it if its policy asks.
/// 3. When it settles, its one final result shows up in `pendingDeliveries()`.
///    Send it, then call `acknowledge(_:)`. Until you do, it is offered again,
///    across relaunches, with the same payload every time.
///
/// Guarantees (each has a test and a mutant in `scripts/mutation-check.sh`):
/// - **One outcome per call.** The first outcome wins; a result that arrives
///   after a timeout or cancellation is discarded and counted.
/// - **No silent promises.** Every accepted call ends in exactly one final
///   result, or is dropped only because its branch or session is gone. A call
///   that was running when the process died settles as `.interrupted` (or is
///   rerun, if its tool says that is safe) when the runtime is next created.
/// - **No cross-conversation leaks.** A result is only offered while its
///   branch is current. It is never sent into another branch or session.
/// - **Bounded.** At most `maxPendingJobs` calls are owed at once, and at most
///   `maxRetainedHandedOffJobs` finished records are kept.
///
/// Every public method is synchronous on the actor (no `await` inside), so no
/// check-then-act sequence is split by a suspension point.
public actor ToolRuntime {
    private let executors: [String: any ToolExecutor]
    private let gates: [String: ConcurrencyGate]
    private let journal: any ToolJournal
    private let clock: any RuntimeClock
    private let configuration: RuntimeConfiguration

    private var records: [ToolUseID: ToolJobRecord]
    private var cursor: ConversationCursor
    private var nextSequence: UInt64
    private var workers: [ToolUseID: Task<Void, Never>] = [:]
    private var timers: [ToolUseID: Task<Void, Never>] = [:]
    private var observers: [UInt64: AsyncStream<[ToolJobRecord]>.Continuation] = [:]
    private var nextObserverID: UInt64 = 0
    private var isShutDown = false
    private var resumed = false

    /// What the journal held when this runtime was created, after repair.
    public nonisolated let recovery: RecoveryReport
    public private(set) var metrics = RuntimeMetrics()

    /// Loads the journal, repairs calls the last process left unfinished, and
    /// saves the repaired state. Throws if the journal cannot be read or written:
    /// the runtime will not run tools it cannot account for.
    ///
    /// Requeued calls wait until `resumeRecoveredWork()`, so the app decides when
    /// background work restarts after launch.
    public init(
        executors: [any ToolExecutor],
        journal: any ToolJournal,
        cursor: ConversationCursor,
        clock: any RuntimeClock = SystemRuntimeClock(),
        configuration: RuntimeConfiguration = RuntimeConfiguration()
    ) throws {
        var byName: [String: any ToolExecutor] = [:]
        // First registration wins if two executors share a name.
        for executor in executors where byName[executor.name] == nil {
            byName[executor.name] = executor
        }
        self.executors = byName
        self.gates = byName.mapValues { ConcurrencyGate(limit: $0.policy.maxConcurrent) }
        self.journal = journal
        self.clock = clock
        self.configuration = configuration
        self.cursor = cursor

        let loaded = try journal.load()
        var nextSequence: UInt64 = 0
        for record in loaded {
            nextSequence = max(nextSequence, Saturating.increment(record.submittedSequence))
            if let settled = record.settledSequence {
                nextSequence = max(nextSequence, Saturating.increment(settled))
            }
        }
        let repaired = Self.recover(
            loaded, executors: byName, cursor: cursor,
            cancelAbandoned: configuration.cancelAbandonedWork, nextSequence: nextSequence)
        self.records = repaired.records
        self.nextSequence = repaired.nextSequence
        self.recovery = repaired.report
        try journal.save(Array(repaired.records.values))
    }

    // MARK: - Submitting

    /// Records a `tool_use` and starts it (or parks it for approval).
    /// Send `reply.immediateReply` to the model straight away.
    public func submit(_ call: ToolCall, cursor callCursor: ConversationCursor) -> SubmitReply {
        guard !isShutDown else { return .rejected(call.id, .shutDown) }
        if let existing = records[call.id] {
            guard existing.toolName == call.toolName, existing.input == call.input else {
                return .rejected(call.id, .conflictingDuplicate)
            }
            return .duplicate(call.id, phase: existing.phase)
        }
        guard callCursor == cursor else { return .rejected(call.id, .notCurrentConversation) }
        guard let executor = executors[call.toolName] else { return .rejected(call.id, .unknownTool) }
        guard call.input.isEncodableAsJSON else { return .rejected(call.id, .unencodableInput) }
        let pending = records.values.reduce(0) { $1.delivery == .pending ? $0 + 1 : $0 }
        guard pending < configuration.maxPendingJobs else { return .rejected(call.id, .overCapacity) }

        let needsApproval = executor.policy.requiresApproval
        let record = ToolJobRecord(
            id: call.id, toolName: call.toolName, input: call.input, cursor: callCursor,
            phase: needsApproval ? .awaitingApproval : .queued,
            submittedSequence: takeSequence())
        var proposed = records
        proposed[call.id] = record
        do {
            // Durable before the model is told "running": never promise a result
            // the next process would not know it owes.
            try journal.save(Array(proposed.values))
        } catch {
            return .rejected(call.id, .journalUnavailable)
        }
        records = proposed
        publish()
        if needsApproval { return .awaitingApproval(call.id) }
        launchWorker(for: call.id)
        return .accepted(call.id)
    }

    /// Starts the calls recovery put back in the queue. Idempotent.
    public func resumeRecoveredWork() {
        guard !isShutDown, !resumed else { return }
        resumed = true
        for record in records.values.sorted(by: { $0.submittedSequence < $1.submittedSequence })
        where record.phase == .queued {
            launchWorker(for: record.id)
        }
    }

    // MARK: - User decisions

    public func approve(_ id: ToolUseID) throws {
        try apply(.approve, to: id)
        launchWorker(for: id)
    }

    public func deny(_ id: ToolUseID) throws {
        try apply(.settle(.denied, sequence: takeSequence()), to: id)
        reconcileDelivery(of: id)
    }

    /// Stops a call the user no longer wants. Its result is a cancellation notice.
    public func cancel(_ id: ToolUseID) throws {
        try apply(.settle(.cancelled(.user), sequence: takeSequence()), to: id)
        stopTasks(for: id)
        reconcileDelivery(of: id)
    }

    // MARK: - Conversation changes

    /// Call when the user edits or regenerates a message at or before a tool call
    /// (new branch), or opens a different conversation (new session). Results of
    /// the old branch are dropped and never offered; unfinished calls are
    /// cancelled if `cancelAbandonedWork` is set.
    public func advance(to newCursor: ConversationCursor) {
        guard !isShutDown, newCursor != cursor else { return }
        cursor = newCursor
        reconcileAll()
    }

    public var currentCursor: ConversationCursor { cursor }

    // MARK: - Delivery

    /// Final results owed to the current branch, oldest settlement first.
    /// The same call is offered again until it is acknowledged.
    public func pendingDeliveries() -> [OutgoingToolResult] {
        records.values
            .filter { $0.phase == .settled && $0.delivery == .pending && $0.cursor == cursor }
            .sorted { ($0.settledSequence ?? 0, $0.submittedSequence) < ($1.settledSequence ?? 0, $1.submittedSequence) }
            .compactMap { record in
                record.outcome.map { OutgoingToolResult(id: record.id, toolName: record.toolName, outcome: $0) }
            }
    }

    /// Marks results as sent. Ids that are not owed to the current branch are
    /// ignored. Returns how many were newly marked.
    @discardableResult
    public func acknowledge(_ ids: [ToolUseID]) -> Int {
        guard !isShutDown else { return 0 }
        var count = 0
        for id in Set(ids) {
            guard let record = records[id], record.cursor == cursor,
                  case .success(let next) = record.applying(.markDelivered) else { continue }
            records[id] = next
            count += 1
        }
        guard count > 0 else { return 0 }
        compact()
        persist()
        return count
    }

    // MARK: - Observing

    /// Every record, in submission order.
    public func snapshot() -> [ToolJobRecord] {
        records.values.sorted { $0.submittedSequence < $1.submittedSequence }
    }

    /// The current snapshot, then a new one after every change. Only the newest
    /// snapshot is buffered, so a slow observer skips states instead of piling
    /// them up.
    public func observe() -> AsyncStream<[ToolJobRecord]> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: [ToolJobRecord].self, bufferingPolicy: .bufferingNewest(1))
        guard !isShutDown else {
            continuation.finish()
            return stream
        }
        let id = nextObserverID
        nextObserverID &+= 1  // unique among live observers; wrapping is harmless
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        continuation.yield(snapshot())
        return stream
    }

    /// Stops all work and observers. Records stay in the journal as they are,
    /// exactly as if the process had been killed; a new runtime on the same
    /// journal recovers them. Nothing is written after this returns.
    public func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        for task in workers.values { task.cancel() }
        for task in timers.values { task.cancel() }
        workers.removeAll()
        timers.removeAll()
        for continuation in observers.values { continuation.finish() }
        observers.removeAll()
    }

    // MARK: - Workers

    private func launchWorker(for id: ToolUseID) {
        guard !isShutDown, workers[id] == nil,
              let record = records[id], record.phase == .queued,
              let executor = executors[record.toolName],
              let gate = gates[record.toolName] else { return }
        let input = record.input
        workers[id] = Task { [weak self] in
            do {
                try await gate.acquire()
            } catch {
                return  // Cancelled while waiting: whoever cancelled already settled the call.
            }
            guard !Task.isCancelled, let attempt = await self?.markRunning(id) else {
                await gate.release()
                return
            }
            let outcome: ToolOutcome
            do {
                outcome = .succeeded(try await executor.execute(input))
            } catch {
                outcome = Self.outcome(for: error)
            }
            // Released only now that `execute` has really returned, even if the
            // call already timed out: the slot tracks work, not bookkeeping.
            await gate.release()
            await self?.finish(id, attempt: attempt, outcome: outcome)
        }
    }

    /// queued → running, and arms the timeout. Returns the attempt number, or nil
    /// if the call was settled while it waited for a slot.
    private func markRunning(_ id: ToolUseID) -> Int? {
        guard !isShutDown, let record = records[id],
              case .success(let next) = record.applying(.start),
              let executor = executors[record.toolName] else { return nil }
        records[id] = next
        persist()
        let attempt = next.attempt
        let timeout = executor.policy.timeout
        let clock = self.clock
        timers[id] = Task { [weak self] in
            do {
                try await clock.sleep(for: timeout)
            } catch {
                return  // The call settled first and cancelled this timer.
            }
            await self?.timeOut(id, attempt: attempt)
        }
        return attempt
    }

    private func finish(_ id: ToolUseID, attempt: Int, outcome: ToolOutcome) {
        guard !isShutDown, let record = records[id] else { return }
        guard record.phase == .running, record.attempt == attempt,
              case .success(let next) = record.applying(.settle(outcome, sequence: takeSequence())) else {
            metrics.lateResultsDiscarded = Self.bump(metrics.lateResultsDiscarded)
            workers[id] = nil
            return
        }
        records[id] = next
        stopTasks(for: id)
        reconcileDelivery(of: id)
    }

    private func timeOut(_ id: ToolUseID, attempt: Int) {
        guard !isShutDown, let record = records[id], record.phase == .running, record.attempt == attempt,
              let executor = executors[record.toolName] else { return }
        let outcome = ToolOutcome.timedOut(afterMilliseconds: executor.policy.timeoutMilliseconds)
        guard case .success(let next) = record.applying(.settle(outcome, sequence: takeSequence())) else { return }
        records[id] = next
        // Asks the tool to stop. Its slot is freed when `execute` actually returns.
        stopTasks(for: id)
        reconcileDelivery(of: id)
    }

    private func stopTasks(for id: ToolUseID) {
        workers.removeValue(forKey: id)?.cancel()
        timers.removeValue(forKey: id)?.cancel()
    }

    // MARK: - State helpers

    private func apply(_ event: JobEvent, to id: ToolUseID) throws {
        guard !isShutDown else { throw ToolRuntimeError.shutDown }
        guard let record = records[id] else { throw ToolRuntimeError.unknownJob(id) }
        switch record.applying(event) {
        case .success(let next):
            records[id] = next
            persist()
        case .failure(let error):
            throw ToolRuntimeError.refused(id, error)
        }
    }

    /// A settled call whose branch is gone is dropped instead of offered.
    private func reconcileDelivery(of id: ToolUseID) {
        if let record = records[id], record.phase == .settled, record.cursor != cursor,
           case .success(let next) = record.applying(.drop(Self.dropReason(record.cursor, current: cursor))) {
            records[id] = next
        }
        compact()
        persist()
    }

    private func reconcileAll() {
        let reconciled = Self.reconcile(
            records, cursor: cursor, cancelAbandoned: configuration.cancelAbandonedWork,
            nextSequence: nextSequence)
        for id in reconciled.cancelled { stopTasks(for: id) }
        records = reconciled.records
        nextSequence = reconciled.nextSequence
        compact()
        persist()
    }

    private func compact() {
        let handedOff = records.values.filter { $0.delivery.isHandedOff }
        let excess = handedOff.count - configuration.maxRetainedHandedOffJobs
        guard excess > 0 else { return }
        let oldest = handedOff
            .sorted { ($0.settledSequence ?? 0, $0.submittedSequence) < ($1.settledSequence ?? 0, $1.submittedSequence) }
            .prefix(excess)
        for record in oldest { records[record.id] = nil }
        metrics.recordsCompacted = Self.bump(metrics.recordsCompacted, by: excess)
    }

    private func persist() {
        guard !isShutDown else { return }
        do {
            try journal.save(Array(records.values))
        } catch {
            metrics.journalWriteFailures = Self.bump(metrics.journalWriteFailures)
        }
        publish()
    }

    private func publish() {
        guard !observers.isEmpty else { return }
        let current = snapshot()
        for continuation in observers.values { continuation.yield(current) }
    }

    private func removeObserver(_ id: UInt64) {
        observers[id] = nil
    }

    private func takeSequence() -> UInt64 {
        let value = nextSequence
        nextSequence = Saturating.increment(nextSequence)
        return value
    }

    // MARK: - Pure policy (static so it is testable without an actor)

    static func outcome(for error: any Error) -> ToolOutcome {
        if let visible = error as? any ModelVisibleError {
            return .failed(message: String(visible.modelVisibleMessage.prefix(ToolOutcome.maxMessageLength)))
        }
        return .failed(message: "The tool failed on the device.")
    }

    static func dropReason(_ recordCursor: ConversationCursor, current: ConversationCursor) -> DropReason {
        recordCursor.sessionID == current.sessionID ? .branchAbandoned : .sessionEnded
    }

    static func bump(_ value: Int, by amount: Int = 1) -> Int {
        let (sum, overflow) = value.addingReportingOverflow(amount)
        return overflow ? .max : sum
    }

    struct Reconciled {
        var records: [ToolUseID: ToolJobRecord]
        var cancelled: [ToolUseID]
        var nextSequence: UInt64
    }

    /// Applies the current cursor to every record: settled results of other
    /// branches are dropped; unfinished calls of other branches are cancelled
    /// (and then dropped) when `cancelAbandoned` is set.
    static func reconcile(
        _ records: [ToolUseID: ToolJobRecord], cursor: ConversationCursor,
        cancelAbandoned: Bool, nextSequence: UInt64
    ) -> Reconciled {
        var result = Reconciled(records: records, cancelled: [], nextSequence: nextSequence)
        for record in records.values.sorted(by: { $0.submittedSequence < $1.submittedSequence })
        where record.cursor != cursor && record.delivery == .pending {
            let reason = dropReason(record.cursor, current: cursor)
            var current = record
            if current.phase != .settled {
                guard cancelAbandoned else { continue }
                let cancelReason: CancelReason = reason == .sessionEnded ? .sessionEnded : .branchAbandoned
                let sequence = result.nextSequence
                guard case .success(let cancelled) = current.applying(.settle(.cancelled(cancelReason), sequence: sequence))
                else { continue }
                result.nextSequence = Saturating.increment(sequence)
                current = cancelled
                result.cancelled.append(record.id)
            }
            if case .success(let dropped) = current.applying(.drop(reason)) {
                current = dropped
            }
            result.records[record.id] = current
        }
        return result
    }

    struct Recovered {
        var records: [ToolUseID: ToolJobRecord]
        var report: RecoveryReport
        var nextSequence: UInt64
    }

    /// Repairs what a dead process left behind. Pure, so the crash paths are
    /// testable without killing anything.
    static func recover(
        _ loaded: [ToolJobRecord], executors: [String: any ToolExecutor],
        cursor: ConversationCursor, cancelAbandoned: Bool, nextSequence: UInt64
    ) -> Recovered {
        var records: [ToolUseID: ToolJobRecord] = [:]
        var report = RecoveryReport()
        var sequence = nextSequence
        func settle(_ record: ToolJobRecord, _ outcome: ToolOutcome) -> ToolJobRecord {
            guard case .success(let next) = record.applying(.settle(outcome, sequence: sequence)) else { return record }
            sequence = Saturating.increment(sequence)
            return next
        }
        for record in loaded.sorted(by: { $0.submittedSequence < $1.submittedSequence }) {
            var repaired = record
            if record.phase != .settled, executors[record.toolName] == nil {
                repaired = settle(record, .failed(message: "This tool is no longer available in the app."))
                report.unknownTool.append(record.id)
            } else if let executor = executors[record.toolName] {
                switch record.phase {
                case .running:
                    if executor.policy.interruption == .rerunFromStart,
                       case .success(let requeued) = record.applying(.requeue) {
                        repaired = requeued
                        report.requeued.append(record.id)
                    } else {
                        repaired = settle(record, .interrupted)
                        report.interrupted.append(record.id)
                    }
                case .awaitingApproval:
                    report.awaitingApproval.append(record.id)
                case .queued, .settled:
                    break  // A queued call never started, so starting it now is safe.
                }
            }
            records[record.id] = repaired
        }
        let reconciled = reconcile(records, cursor: cursor, cancelAbandoned: cancelAbandoned, nextSequence: sequence)
        // Report what is still owed after reconciliation, not before.
        for id in loaded.map(\.id) {
            guard let record = reconciled.records[id] else { continue }
            if record.phase == .settled, record.delivery == .pending { report.undelivered.append(id) }
        }
        report.awaitingApproval.removeAll { reconciled.records[$0]?.phase != .awaitingApproval }
        report.requeued.removeAll { reconciled.records[$0]?.phase != .queued }
        return Recovered(records: reconciled.records, report: report, nextSequence: reconciled.nextSequence)
    }
}

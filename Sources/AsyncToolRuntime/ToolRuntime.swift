import CryptoKit
import Foundation

/// Runs an in-app agent's slow, local tools while the model keeps working.
///
/// The flow, with Claude async tools:
/// 1. A response contains a `tool_use` block. Call `submit(_:cursor:)`. The call
///    is written to the journal *before* `submit` returns, then you send the
///    model `reply.immediateReply` (the "running" placeholder) at once.
/// 2. The tool runs in the background under its own concurrency limit and
///    timeout, after the user approves it if its policy asks. The journal records
///    that it started *before* `execute` is called.
/// 3. When it settles, and the settlement is on disk, its one final result shows
///    up in `pendingDeliveries()` while its conversation is current. Send it, then
///    call `acknowledge(_:)`. Until you do, it is offered again, across
///    relaunches, with the same payload.
///
/// Guarantees (each has a test and a mutant in `scripts/mutation-check.sh`):
/// - **One outcome per call.** The first outcome wins; a result that arrives
///   after a timeout or cancellation is discarded and counted.
/// - **No silent promises.** Every accepted call ends in exactly one final
///   result, or is dropped only because its branch was abandoned or its session
///   ended. A call that was running when the process died settles as
///   `.interrupted` (or is rerun, if its tool says that is safe) when the runtime
///   is next created. A call is never started unless its start is on disk, and
///   no result is offered until it is on disk (while the journal cannot be
///   written, nothing is offered), so a crash can never produce a second,
///   different result for a call the model already has an answer to.
/// - **No cross-conversation leaks.** A result is only *offered* (and can only
///   be acknowledged) while its own session and branch are current.
/// - **Bounded.** At most `maxPendingJobs` calls are owed at once, inputs are
///   capped at `maxInputBytes`, and at most `maxRetainedHandedOffJobs` finished
///   records are kept.
///
/// Every public method is synchronous on the actor (no `await` inside), so no
/// check-then-act sequence is split by a suspension point.
///
/// One `ToolRuntime` per journal file per process. Call `shutdown()` before
/// replacing a runtime; releasing one also cancels its work.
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
    /// The in-memory state has changes the journal does not have yet.
    private var unsaved = false
    /// Recent rejections, so a repeated `tool_use_id` gets the same answer
    /// instead of being accepted after the model was already sent an error.
    /// Bounded (oldest first), keyed to a fixed-size fingerprint of the call so an
    /// oversized input is never kept; not journaled.
    private var rejections: [ToolUseID: (fingerprint: SHA256.Digest, reason: RejectReason)] = [:]
    private var rejectionOrder: [ToolUseID] = []
    /// Ids `pendingDeliveries()` has offered and not yet seen acknowledged. Only
    /// these can be acknowledged, so a result the model never received cannot be
    /// marked delivered.
    private var offered: Set<ToolUseID> = []

    /// What the journal held when this runtime was created, after repair.
    public nonisolated let recovery: RecoveryReport
    public private(set) var metrics = RuntimeMetrics()

    /// Loads the journal, repairs calls the last process left unfinished, and
    /// saves the repaired state. Throws if the journal cannot be read or written:
    /// the runtime will not run tools it cannot account for.
    ///
    /// Queued calls (requeued, or never started) wait until
    /// `resumeRecoveredWork()`, so the app decides when background work restarts.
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
        try Self.validate(loaded)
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

    deinit {
        // Workers and timers hold the runtime weakly, so it can be released while
        // they run. Stop them rather than let tools and 24-hour timers outlive it.
        for task in workers.values { task.cancel() }
        for task in timers.values { task.cancel() }
        for continuation in observers.values { continuation.finish() }
    }

    // MARK: - Submitting

    /// Records a `tool_use` and starts it (or parks it for approval).
    /// Send `reply.immediateReply` to the model straight away.
    public func submit(_ call: ToolCall, cursor callCursor: ConversationCursor) -> SubmitReply {
        // A known id is answered from its record even after shutdown: the next
        // runtime on this journal owes its result, so it must not get an error now.
        if let existing = records[call.id] {
            guard existing.toolName == call.toolName, existing.input == call.input else {
                return .rejected(call.id, .conflictingDuplicate)
            }
            return .duplicate(call.id, phase: existing.phase)
        }
        if let earlier = rejections[call.id] {
            // The model already has an error for this id: give the same answer,
            // even if capacity or the journal has recovered, or the runtime has
            // shut down, since.
            guard earlier.fingerprint == Self.fingerprint(call) else {
                return .rejected(call.id, .conflictingDuplicate)
            }
            return .rejected(call.id, earlier.reason)
        }
        guard !isShutDown else { return .rejected(call.id, .shutDown) }
        if let reason = admissionFailure(for: call, cursor: callCursor) {
            return reject(call, reason)
        }
        guard let executor = executors[call.toolName] else { return reject(call, .unknownTool) }

        let needsApproval = executor.policy.requiresApproval
        let record = ToolJobRecord(
            id: call.id, toolName: call.toolName, input: call.input, cursor: callCursor,
            phase: needsApproval ? .awaitingApproval : .queued,
            submittedSequence: takeSequence())
        var proposed = records
        proposed[call.id] = record
        // Durable before the model is told "running": never promise a result the
        // next process would not know it owes.
        guard commitStrictly(proposed) else { return reject(call, .journalUnavailable) }
        if needsApproval { return .awaitingApproval(call.id) }
        launchWorker(for: call.id)
        return .accepted(call.id)
    }

    private func admissionFailure(for call: ToolCall, cursor callCursor: ConversationCursor) -> RejectReason? {
        // Another chat may start tools (a response still streaming in a chat the
        // user left); its results wait for it. Only an abandoned branch of the
        // open chat may not: the turn that asked is gone.
        guard !Self.isAbandoned(callCursor, current: cursor) else { return .notCurrentConversation }
        guard executors[call.toolName] != nil else { return .unknownTool }
        guard call.input.isEncodableAsJSON else { return .unencodableInput }
        guard let encoded = try? JSONEncoder().encode(call.input),
              encoded.count <= configuration.maxInputBytes else { return .inputTooLarge }
        let pending = records.values.reduce(0) { $1.delivery == .pending ? $0 + 1 : $0 }
        guard pending < configuration.maxPendingJobs else { return .overCapacity }
        return nil
    }

    /// Remembers the rejection (bounded, oldest dropped first) and returns it.
    private func reject(_ call: ToolCall, _ reason: RejectReason) -> SubmitReply {
        if rejections[call.id] == nil { rejectionOrder.append(call.id) }
        rejections[call.id] = (Self.fingerprint(call), reason)
        let limit = max(1, configuration.maxRetainedHandedOffJobs)
        while rejectionOrder.count > limit, !rejectionOrder.isEmpty {
            let oldest = rejectionOrder.removeFirst()
            rejections[oldest] = nil
        }
        return .rejected(call.id, reason)
    }

    /// Starts the calls recovery left in the queue. Idempotent.
    public func resumeRecoveredWork() {
        guard !isShutDown, !resumed else { return }
        resumed = true
        for record in records.values.sorted(by: { $0.submittedSequence < $1.submittedSequence })
        where record.phase == .queued {
            launchWorker(for: record.id)
        }
    }

    // MARK: - User decisions

    /// Lets a call that is waiting for the user run. Throws
    /// `ToolRuntimeError.journalUnavailable` (and leaves the call waiting) if the
    /// approval cannot be recorded: an approval the next process does not know
    /// about would make the user approve, and the tool run, twice.
    public func approve(_ id: ToolUseID) throws {
        let next = try transitioned(id, .approve)
        var proposed = records
        proposed[id] = next
        guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(id) }
        launchWorker(for: id)
    }

    /// Declines a call that is waiting for the user. Throws
    /// `ToolRuntimeError.journalUnavailable` (and leaves the call waiting) if the
    /// decision cannot be recorded, so the user is never asked twice.
    public func deny(_ id: ToolUseID) throws {
        let next = try transitioned(id, .settle(.denied, sequence: nextSequence))
        var proposed = records
        proposed[id] = next
        guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(id) }
        _ = takeSequence()
        reconcileDelivery(of: id)
    }

    /// Stops a call the user no longer wants. Its result is a cancellation notice.
    /// Throws `ToolRuntimeError.journalUnavailable` (and changes nothing) if the
    /// cancellation cannot be recorded: otherwise a queued call cancelled here
    /// could be started by the next process after the model was told it would not.
    public func cancel(_ id: ToolUseID) throws {
        let next = try transitioned(id, .settle(.cancelled(.user), sequence: nextSequence))
        var proposed = records
        proposed[id] = next
        guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(id) }
        _ = takeSequence()
        stopTasks(for: id)
        reconcileDelivery(of: id)
    }

    // MARK: - Conversation changes

    /// Call when the conversation on screen changes.
    ///
    /// - A new **branch** of the same session (the user edited or regenerated a
    ///   message at or before the tool calls): the old branch's results are
    ///   dropped and never offered, and its unfinished calls are cancelled if
    ///   `cancelAbandonedWork` is set. The turn that asked for them is gone.
    /// - A different **session** (the user opened another chat): nothing is lost.
    ///   The other chat's calls keep running and their results stay owed; they are
    ///   offered again when you `advance` back to that session and branch. Use
    ///   `closeSession(_:)` when a chat is deleted.
    public func advance(to newCursor: ConversationCursor) {
        guard !isShutDown, newCursor != cursor else { return }
        cursor = newCursor
        reconcileAll()
    }

    /// The chat was deleted or closed for good: cancel its unfinished calls and
    /// drop its unsent results. Returns how many calls were affected (0 if there
    /// was nothing to close). Throws `ToolRuntimeError.journalUnavailable` (and
    /// changes nothing) if the change cannot be recorded; call it again later.
    @discardableResult
    public func closeSession(_ sessionID: String) throws -> Int {
        guard !isShutDown else { throw ToolRuntimeError.shutDown }
        var proposed = records
        var sequence = nextSequence
        var stopped: [ToolUseID] = []
        for record in records.values.sorted(by: { $0.submittedSequence < $1.submittedSequence })
        where record.cursor.sessionID == sessionID && record.delivery == .pending {
            var current = record
            if current.phase != .settled,
               case .success(let cancelled) = current.applying(.settle(.cancelled(.sessionEnded), sequence: sequence)) {
                sequence = Saturating.increment(sequence)
                current = cancelled
                stopped.append(record.id)
            }
            if case .success(let dropped) = current.applying(.drop(.sessionEnded)) {
                current = dropped
            }
            proposed[record.id] = current
        }
        let affected = proposed.values.filter { $0.cursor.sessionID == sessionID && records[$0.id] != $0 }.count
        guard affected > 0 else { return 0 }
        guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(nil) }
        nextSequence = sequence
        for id in stopped { stopTasks(for: id) }
        compact()
        persist()
        return affected
    }

    /// Like `closeSession(_:)`, but returns 0 both when there is nothing to close
    /// and when the change could not be recorded.
    @available(*, deprecated, renamed: "closeSession(_:)", message: "closeSession(_:) throws when the change cannot be recorded")
    @discardableResult
    public func endSession(_ sessionID: String) -> Int {
        (try? closeSession(sessionID)) ?? 0
    }

    public var currentCursor: ConversationCursor { cursor }

    /// True while the last journal write failed, so memory is ahead of disk and
    /// `pendingDeliveries()` offers nothing. Any later successful write clears it.
    public var hasUnsavedChanges: Bool { unsaved }

    // MARK: - Delivery

    /// Final results owed to the current session and branch, oldest settlement
    /// first. The same call is offered again until it is acknowledged.
    ///
    /// Nothing is offered while the journal is behind memory: this first retries
    /// the save, and returns an empty list if it still fails. A result is only
    /// ever offered once its settlement is on disk, so recovery can never
    /// replace it with a different one.
    ///
    /// Delivery is a pull, so serialise sending with `advance(to:)`: if the
    /// cursor may have changed since you fetched a batch, compare
    /// `currentCursor` before sending it.
    public func pendingDeliveries() -> [OutgoingToolResult] {
        pendingDeliveries(for: cursor)
    }

    /// `pendingDeliveries()`, but empty unless `expected` is still the current
    /// cursor: the check and the fetch happen in one step on the actor, so a
    /// batch can never belong to a branch the app has already left. Empty after
    /// `shutdown()`: a stopped runtime can no longer record an acknowledgement,
    /// so the next runtime on this journal delivers those results instead.
    public func pendingDeliveries(for expected: ConversationCursor) -> [OutgoingToolResult] {
        guard !isShutDown else { return [] }
        guard expected == cursor else { return [] }
        if unsaved { retrySave() }
        guard !unsaved else { return [] }
        let batch = records.values
            .filter { $0.phase == .settled && $0.delivery == .pending && $0.cursor == cursor }
            .sorted { ($0.settledSequence ?? 0, $0.submittedSequence) < ($1.settledSequence ?? 0, $1.submittedSequence) }
            .compactMap { record in
                record.outcome.map { OutgoingToolResult(id: record.id, toolName: record.toolName, outcome: $0) }
            }
        offered.formUnion(batch.map(\.id))
        return batch
    }

    /// Marks results as sent. Pass only ids `pendingDeliveries()` returned (in
    /// this process): any other id, or one not owed to the current session and
    /// branch, is ignored, so a result the model never received cannot be marked
    /// delivered. Returns how many were newly marked.
    @discardableResult
    public func acknowledge(_ ids: [ToolUseID]) -> Int {
        guard !isShutDown else { return 0 }
        var count = 0
        for id in Set(ids) where offered.contains(id) {
            guard let record = records[id], record.cursor == cursor,
                  case .success(let next) = record.applying(.markDelivered) else { continue }
            records[id] = next
            offered.remove(id)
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

    /// The current snapshot, then a new one after every change (including a
    /// late-result count and a change of `hasUnsavedChanges`). Only the newest
    /// snapshot is buffered, so a slow observer skips states instead of piling
    /// them up.
    ///
    /// Snapshots show memory, which can be ahead of disk: while
    /// `hasUnsavedChanges` is true, treat outcomes on screen as provisional (a
    /// crash before the next successful write recovers from the older state).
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

    /// Stops all work and observers. Records stay in the journal as they are, as
    /// if the process had been killed, and a new runtime on the same journal
    /// recovers them. Nothing is written after this returns. Unlike a real kill,
    /// a tool that ignores cancellation keeps running in this process: a new
    /// runtime may report it interrupted, or rerun it alongside the old attempt.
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
        let start: @Sendable () async -> Int? = { [weak self] in await self?.markRunning(id) }
        let finish: @Sendable (Int, ToolOutcome, Bool) async -> Void = { [weak self] attempt, outcome, wasCancelled in
            await self?.finish(id, attempt: attempt, outcome: outcome, wasCancelled: wasCancelled)
        }
        workers[id] = Task {
            await ToolRuntime.runAttempt(gate: gate, executor: executor, input: input, start: start, finish: finish)
        }
    }

    /// One attempt, from waiting for a slot to reporting the outcome. Static and
    /// closure-driven so the slot accounting is testable on its own.
    ///
    /// The slot is released exactly once on every path: when the attempt never
    /// starts (`start` refuses, for example because the call was cancelled while
    /// it waited and the slot was granted at the same moment), and otherwise only
    /// after `execute` has really returned, even if the call already timed out.
    /// The slot tracks work, not bookkeeping.
    ///
    /// `finish` gets `wasCancelled: true` when the tool threw `CancellationError`
    /// because this attempt was cancelled (a timeout, `cancel`, an abandoned
    /// branch): that is the tool obeying, not a late result.
    static func runAttempt(
        gate: ConcurrencyGate,
        executor: any ToolExecutor,
        input: JSONValue,
        start: @Sendable () async -> Int?,
        finish: @Sendable (Int, ToolOutcome, Bool) async -> Void
    ) async {
        do {
            try await gate.acquire()
        } catch {
            return  // Cancelled while waiting: whoever cancelled already settled the call.
        }
        guard let attempt = await start() else {
            await gate.release()
            return
        }
        let result: ToolOutcome
        var wasCancelled = false
        do {
            result = .succeeded(try await executor.execute(input))
        } catch {
            wasCancelled = error is CancellationError && Task.isCancelled
            result = Self.outcome(for: error)
        }
        await gate.release()
        await finish(attempt, result, wasCancelled)
    }

    /// queued → running, recorded on disk before `execute` runs, and arms the
    /// timeout. Returns the attempt number, or nil if the attempt must not start:
    /// the call settled while it waited for a slot, or its start could not be
    /// recorded (then it settles as failed, because a start the next process does
    /// not know about could make a tool that must not rerun run twice). That
    /// failure is only offered once it is on disk; if the process dies first, the
    /// call is still `queued` on disk, the model was never told anything, and the
    /// next process starts it.
    private func markRunning(_ id: ToolUseID) -> Int? {
        guard !isShutDown, let record = records[id],
              case .success(let next) = record.applying(.start),
              let executor = executors[record.toolName] else { return nil }
        var proposed = records
        proposed[id] = next
        guard commitStrictly(proposed) else {
            let message = "The app could not record that this tool started, so it was not run."
            if case .success(let failed) = record.applying(.settle(.failed(message: message), sequence: nextSequence)) {
                _ = takeSequence()
                records[id] = failed
                workers[id] = nil
                reconcileDelivery(of: id)
            }
            return nil
        }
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

    private func finish(_ id: ToolUseID, attempt: Int, outcome: ToolOutcome, wasCancelled: Bool) {
        guard !isShutDown, let record = records[id] else { return }
        guard record.phase == .running, record.attempt == attempt,
              case .success(let next) = record.applying(.settle(outcome, sequence: nextSequence)) else {
            // The call already settled. A tool that stopped because it was told to
            // is expected; anything else is a real late result, discarded.
            if wasCancelled {
                metrics.cancelledAttemptsReturned = Self.bump(metrics.cancelledAttemptsReturned)
            } else {
                metrics.lateResultsDiscarded = Self.bump(metrics.lateResultsDiscarded)
            }
            workers[id] = nil
            publish()
            return
        }
        _ = takeSequence()
        records[id] = next
        stopTasks(for: id)
        reconcileDelivery(of: id)
    }

    private func timeOut(_ id: ToolUseID, attempt: Int) {
        guard !isShutDown, let record = records[id], record.phase == .running, record.attempt == attempt,
              let executor = executors[record.toolName] else { return }
        let outcome = ToolOutcome.timedOut(afterMilliseconds: executor.policy.timeoutMilliseconds)
        guard case .success(let next) = record.applying(.settle(outcome, sequence: nextSequence)) else { return }
        _ = takeSequence()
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

    /// The record after `event`, without storing it.
    private func transitioned(_ id: ToolUseID, _ event: JobEvent) throws -> ToolJobRecord {
        guard !isShutDown else { throw ToolRuntimeError.shutDown }
        guard let record = records[id] else { throw ToolRuntimeError.unknownJob(id) }
        switch record.applying(event) {
        case .success(let next): return next
        case .failure(let error): throw ToolRuntimeError.refused(id, error)
        }
    }

    /// Saves `proposed` and adopts it only if the save succeeded. For changes the
    /// next process must know about before anything acts on them.
    private func commitStrictly(_ proposed: [ToolUseID: ToolJobRecord]) -> Bool {
        do {
            try journal.save(Array(proposed.values))
        } catch {
            metrics.journalWriteFailures = Self.bump(metrics.journalWriteFailures)
            return false
        }
        records = proposed
        unsaved = false
        publish()
        return true
    }

    /// A settled call whose branch was abandoned is dropped instead of offered.
    private func reconcileDelivery(of id: ToolUseID) {
        if let record = records[id], record.phase == .settled, Self.isAbandoned(record.cursor, current: cursor),
           case .success(let next) = record.applying(.drop(.branchAbandoned)) {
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
        defer { pruneOffered() }
        let handedOff = records.values.filter { $0.delivery.isHandedOff }
        let excess = handedOff.count - configuration.maxRetainedHandedOffJobs
        guard excess > 0 else { return }
        let oldest = handedOff
            .sorted { ($0.settledSequence ?? 0, $0.submittedSequence) < ($1.settledSequence ?? 0, $1.submittedSequence) }
            .prefix(excess)
        for record in oldest { records[record.id] = nil }
        metrics.recordsCompacted = Self.bump(metrics.recordsCompacted, by: excess)
    }

    /// Forgets offers that can no longer be acknowledged (dropped, delivered or
    /// compacted), so the set stays bounded and a later call reusing a compacted
    /// id must be offered again before it can be acknowledged.
    private func pruneOffered() {
        offered = offered.filter { records[$0]?.delivery == .pending }
    }

    /// Best-effort save for changes that are safe to lose in a crash, because
    /// nothing acts on them until they are on disk: a settlement is not offered
    /// while `unsaved` (lost, it comes back as `.interrupted` and the model was
    /// never told otherwise); a lost acknowledgement means the same result is
    /// offered once more.
    private func persist() {
        guard !isShutDown else { return }
        do {
            try journal.save(Array(records.values))
            unsaved = false
        } catch {
            unsaved = true
            metrics.journalWriteFailures = Self.bump(metrics.journalWriteFailures)
        }
        publish()
    }

    /// Retries the save for state that has not changed. Publishes only if the
    /// retry succeeds: a failed retry changes nothing an observer could act on,
    /// and publishing it would let an observer that delivers on every snapshot
    /// spin on a disk that stays full or locked.
    private func retrySave() {
        guard !isShutDown else { return }
        do {
            try journal.save(Array(records.values))
        } catch {
            metrics.journalWriteFailures = Self.bump(metrics.journalWriteFailures)
            return
        }
        unsaved = false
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

    /// Same session, different branch: the turn that made the call is gone.
    /// Another session is not abandoned; its results wait for it.
    static func isAbandoned(_ recordCursor: ConversationCursor, current: ConversationCursor) -> Bool {
        recordCursor.sessionID == current.sessionID && recordCursor.branchID != current.branchID
    }

    /// Every journal, not only `FileToolJournal`, must hand back records the
    /// lifecycle could have produced: one per id, and well formed.
    static func validate(_ records: [ToolJobRecord]) throws {
        var seen = Set<ToolUseID>()
        for record in records {
            guard seen.insert(record.id).inserted else { throw JournalError.duplicateRecord(record.id) }
            guard record.isWellFormed else { throw JournalError.invalidRecord(record.id) }
        }
    }

    /// A fixed-size fingerprint of a call's tool name and input, for recognising
    /// a repeat without keeping the input itself.
    static func fingerprint(_ call: ToolCall) -> SHA256.Digest {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data(call.toolName.utf8)
        data.append(0)
        data.append((try? encoder.encode(call.input)) ?? Data("unencodable".utf8))
        return SHA256.hash(data: data)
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

    /// Applies the current cursor to every record: settled results of an
    /// abandoned branch are dropped; its unfinished calls are cancelled (and then
    /// dropped) when `cancelAbandoned` is set. Other sessions are left alone.
    static func reconcile(
        _ records: [ToolUseID: ToolJobRecord], cursor: ConversationCursor,
        cancelAbandoned: Bool, nextSequence: UInt64
    ) -> Reconciled {
        var result = Reconciled(records: records, cancelled: [], nextSequence: nextSequence)
        for record in records.values.sorted(by: { $0.submittedSequence < $1.submittedSequence })
        where isAbandoned(record.cursor, current: cursor) && record.delivery == .pending {
            var current = record
            if current.phase != .settled {
                guard cancelAbandoned else { continue }
                let sequence = result.nextSequence
                guard case .success(let cancelled) = current.applying(.settle(.cancelled(.branchAbandoned), sequence: sequence))
                else { continue }
                result.nextSequence = Saturating.increment(sequence)
                current = cancelled
                result.cancelled.append(record.id)
            }
            if case .success(let dropped) = current.applying(.drop(.branchAbandoned)) {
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
                // A call that was running may already have acted, so it gets the
                // interrupted answer; one that never started is simply unavailable.
                repaired = settle(record, record.phase == .running
                    ? .interrupted
                    : .failed(message: "This tool is no longer available in the app."))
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
                case .queued:
                    // Never started: `running` is journaled before `execute` is
                    // called, so starting it now cannot run the tool twice.
                    report.notYetStarted.append(record.id)
                case .awaitingApproval:
                    report.awaitingApproval.append(record.id)
                case .settled:
                    break
                }
            }
            records[record.id] = repaired
        }
        let reconciled = reconcile(records, cursor: cursor, cancelAbandoned: cancelAbandoned, nextSequence: sequence)
        // Settled by the last process and still owed after reconciliation. Calls
        // this recovery settled itself are listed under interrupted / unknownTool.
        for loadedRecord in loaded where loadedRecord.phase == .settled {
            guard let record = reconciled.records[loadedRecord.id] else { continue }
            if record.delivery == .pending { report.undelivered.append(loadedRecord.id) }
        }
        report.awaitingApproval.removeAll { reconciled.records[$0]?.phase != .awaitingApproval }
        report.requeued.removeAll { reconciled.records[$0]?.phase != .queued }
        report.notYetStarted.removeAll { reconciled.records[$0]?.phase != .queued }
        // An abandoned branch's calls are dropped, not owed: leave them out.
        report.interrupted.removeAll { reconciled.records[$0]?.delivery != .pending }
        report.unknownTool.removeAll { reconciled.records[$0]?.delivery != .pending }
        return Recovered(records: reconciled.records, report: report, nextSequence: reconciled.nextSequence)
    }
}

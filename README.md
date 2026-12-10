# AsyncToolRuntime

**Let the agent keep thinking while the phone does the slow work.**

With Claude async tools ([reported generally available in the Messages API on 9 Dec 2026](https://dev.to/paullovelace/claude-async-tools-are-now-generally-available-and-explore-turns-artifacts-into-a-shared-library-2kk)), an app can answer a slow `tool_use` at once with a `tool_result` that says "running", let Claude carry on with the rest of the task, and send the real result later. On iOS the slow tools are local: a HealthKit export, an on-device model pass, a photo-library scan, a step that needs the user's approval. And on iOS the process can be suspended or killed at any moment.

That turns a one-line API feature into a distributed-systems problem on a single phone. Once you have told the model "running", you owe it exactly one answer, for a call the OS may kill halfway through, in a conversation the user may edit before the answer is ready. AsyncToolRuntime is the Swift package that keeps that promise.

Demo app: (added after the companion repo is pushed — see below)

**Requirements:** iOS 17 / macOS 14, `swift-tools-version` 6.0 (built and tested with Xcode 27.2, and in CI on GitHub's `macos-26` runner). No dependencies.

**At a glance**
- **Journal before promise.** Nothing is promised to the model, approved, denied, cancelled by the user or started until it is on disk, and no result is offered until it is on disk.
- **First outcome wins.** A late result after a timeout or cancellation is discarded; one *accepted* call gets one final answer, across crashes (see the limits for rejections and compaction).
- **Results stay with their conversation.** An edited request drops its old answers; another chat's answers wait for it.

```mermaid
sequenceDiagram
    participant C as Claude
    participant A as App
    participant R as ToolRuntime
    participant J as Journal (file)
    participant T as Tool
    C->>A: tool_use toolu_01 scan_photo_library
    A->>R: submit(call)
    R->>J: save "queued" (before replying)
    R-->>A: .accepted
    A-->>C: tool_result "running"
    Note over C: keeps working on the rest of the task
    R->>J: save "running" (before execute)
    R->>T: execute (own concurrency limit + timeout)
    T-->>R: output
    R->>J: save settled outcome
    A->>R: pendingDeliveries()
    A-->>C: tool_result (final, same payload every time)
    A->>R: acknowledge([toolu_01])
    R->>J: save delivered
```

## Why this matters

The naive version (a `Task` per tool call, results posted when they arrive) fails in ways that only show up in production:

- **The app is killed mid-tool.** The model was told "running" and never hears back. The next request carries a `tool_use` with no final answer.
- **A late result after a timeout.** The model gets two answers for one call, or the timeout message wins in one place and the real result in another.
- **The user edits their message.** The turn that asked for the tool is gone from the transcript, but the result is sent anyway, into a conversation that no longer asked for it.
- **A stream retry repeats a `tool_use`.** The photo scan runs twice; worse, a "share my data" tool does.
- **Ten tool calls at once.** Ten Core ML passes fight for the Neural Engine and memory.

Each of these is a decision a team lead has to make once, for every agent feature in the app. This package makes them in one place, with tests.

## What the runtime guarantees

| Guarantee | How | Proved by |
|---|---|---|
| **No promise without a record.** A call is on disk before `submit` returns `.accepted`; an approval, a denial, a cancellation and `closeSession` are on disk before they take effect; a start is on disk before `execute` is called. If one of these writes fails, that step does not happen (the call is rejected, the decision throws, or the call fails without running). | Those steps save the proposed state first and adopt it only if the save succeeded. | `testSubmitJournalsTheCallBeforeReplyingRunning`, `testJournalFailureRejectsTheCallAndNeverRunsIt`, `testApprovalThatCannotBeRecordedIsRefusedAndTheToolDoesNotRun`, `testCancelThatCannotBeRecordedChangesNothing`, `testDenyThatCannotBeRecordedChangesNothing`, `testCloseSessionThatCannotBeRecordedChangesNothing`, `testCallWhoseStartCannotBeRecordedNeverRunsAndIsSafeToStartAfterACrash` |
| **One outcome per call.** The first outcome wins. A result that arrives after a timeout or cancellation is discarded and counted in `metrics.lateResultsDiscarded`. | One pure transition function, `ToolJobRecord.applying(_:)`, refuses every change to a settled record. | `testTimeoutSettlesTheCallAndALateResultIsDiscarded`, plus a checker that fails against a deliberately broken transition function (`testCheckerCatchesAnImplementationThatLetsALateResultOverwrite`) |
| **Every accepted call is answered, or deliberately dropped.** A call that was running when the process died settles as `.interrupted` on next launch, or is rerun if its tool declares `.rerunFromStart`. A call left `queued` never started, so it is started. | `ToolRuntime.init` repairs the journal before accepting work (`RecoveryReport`); `resumeRecoveredWork()` starts requeued and never-started calls. | `testRecoveryRepairsWhatADeadProcessLeft`, `testRequeuedCallWaitsForResumeThenRunsAgain`, `testCallWhoseStartCannotBeRecordedNeverRunsAndIsSafeToStartAfterACrash` |
| **Same payload until acknowledged, never after an acknowledgement that reached disk.** Across relaunches. A result is only offered once its settlement is on disk; while the journal cannot be written, nothing is offered, so a crash can never replace an answer the model already has with a different one. | Delivery is a pull (`pendingDeliveries`, which first retries any failed write) plus an explicit `acknowledge`, both journaled. | `testDeliveryContractAcrossARelaunch`, `testJournalWriteFailureAfterAcceptanceIsCountedAndHealedByTheNextWrite`, `testCallWhoseStartCannotBeRecordedNeverRunsAndIsSafeToStartAfterACrash` (the first and third with a trace checker that also fails on a broken trace) |
| **Results stay with their conversation.** A result is only offered, and can only be acknowledged, while its own session and branch are current. Editing the request drops the old branch's results and cancels its unfinished work. Switching to another chat loses nothing: that chat's results wait until the user returns, and a response still streaming there can still start tools. | `ConversationCursor(sessionID, branchID)` on every record; `advance(to:)` and `closeSession(_:)`. | `testNewBranchCancelsUnfinishedWorkAndDropsUndeliveredResults`, `testAnotherChatKeepsItsCallsAndGetsTheResultWhenTheUserReturns`, `testAnotherChatCanStartToolsButAnAbandonedBranchCannot`, `testPendingDeliveriesForAStaleCursorIsEmpty`, `testCloseSessionCancelsUnfinishedCallsAndDropsUnsentResults` |
| **A duplicate `tool_use_id` never runs twice**; the same id with different input is a conflict, not a retry. | Lookup by id before anything else in `submit`. | `testDuplicateToolUseIDRunsTheToolOnce`, `testSameIDWithDifferentInputIsAConflictNotARetry` |
| **Bounded.** At most `maxPendingJobs` calls are owed at once (more are rejected with a visible error: backpressure the model can read), inputs over `maxInputBytes` are rejected, and at most `maxRetainedHandedOffJobs` finished records are kept. | Checked in `submit`; oldest-first compaction. | `testPendingLimitAppliesBackpressure`, `testInputLargerThanTheCapIsRejected`, `testHandedOffRecordsAreCompactedOldestFirst` |
| **Internal errors stay internal.** Only errors adopting `ModelVisibleError` reach the model; anything else becomes a generic message. | `ToolRuntime.outcome(for:)` | `testOnlyModelVisibleErrorsReachTheModel` |

Every row above also has at least one mutant in `scripts/mutation-check.sh`: the script deletes or weakens the guard, rebuilds, and requires a test to fail. CI runs it on every push to main and every pull request.

## Using it

```swift
import AsyncToolRuntime

struct PhotoScan: ToolExecutor {
    let name = "scan_photo_library"
    // Read-only and idempotent, so a scan cut short by the app dying is rerun.
    let policy = ToolPolicy(maxConcurrent: 1, timeout: .seconds(30),
                            approval: .auto, risk: .readOnly, interruption: .rerunFromStart)
    func execute(_ input: JSONValue) async throws -> ToolOutput {
        ToolOutput(try await scanLibrary(input))   // honour cancellation inside
    }
}

let runtime = try ToolRuntime(
    executors: [PhotoScan(), HealthExport()],
    journal: FileToolJournal(url: appSupport.appendingPathComponent("tool-jobs.json")),
    cursor: ConversationCursor(sessionID: chat.id, branchID: chat.branchID))
await runtime.resumeRecoveredWork()

// For each tool_use block in a response (`send` stands for your Messages API client):
let reply = await runtime.submit(ToolCall(id: id, toolName: name, input: input), cursor: chat.cursor)
switch reply {
case .accepted, .awaitingApproval:
    send(toolResult: id, running: true)                 // the async-tools placeholder
case .rejected(_, .conflictingDuplicate):
    log("tool_use \(id) reused with different input")   // owed a real answer already: send nothing
case .rejected(_, let reason):
    // A repeat of a remembered rejection looks the same: skip the send if your
    // transcript already holds a tool_result for this id.
    send(toolResult: id, content: reason.modelFacingText, isError: true)
case .duplicate(_, let phase) where phase != .settled:
    break   // still running: your earlier "running" stands (resend it only if your transcript lost it)
case .duplicate:
    break   // settled: its final result goes (or went) out through pendingDeliveries()
}

// Whenever the runtime changes (observe()) or your transport reconnects:
// Passing the cursor you are about to send into makes the check part of the fetch:
// the batch is empty if the runtime has already moved to another branch or chat.
let batch = await runtime.pendingDeliveries(for: chat.cursor)
for result in batch {
    send(toolResult: result.id, content: result.content, isError: result.isError)
}
await runtime.acknowledge(batch.map(\.id))   // only ids pendingDeliveries() returned are accepted

// The user edited a message at or before the tool calls (new branch), or opened another chat:
await runtime.advance(to: newCursor)
// A chat was deleted:
try await runtime.closeSession(deletedChat.id)
```

Approval is state, not a callback: a call whose policy asks for approval sits in `.awaitingApproval` (journaled, so it survives a relaunch) until the UI calls `approve(_:)` or `deny(_:)`. `observe()` gives the UI a snapshot stream.

Add it with Swift Package Manager:

```swift
.package(url: "https://github.com/rajatslakhina/async-tool-runtime-kit.git", from: "1.4.2")
```

## Design decisions and what I rejected

**Journal before acting, not after.** The alternative, replying "running" (or starting the tool) and journaling in the background, is faster by one file write and wrong. A kill between the two leaves the model waiting for a call the next process has never heard of, or, worse, makes the next process think a side-effecting tool never started and run it again. So every step that tells someone something, or lets a tool act, is a strict write: the call before "running", an approval before the tool may run, a denial or cancellation before it is reported, and a start before `execute`. A settlement is saved best-effort, but it is not *offered* until it is on disk: if the process dies first, recovery answers `.interrupted`, reruns the call (`.rerunFromStart`), or, if it had never started, starts it; the model heard nothing in between. A lost acknowledgement means the same result is offered once more.

**A whole-snapshot JSON file, not SwiftData or SQLite.** SwiftData is the obvious default on iOS 17 and later. I chose a protocol (`ToolJournal`) with a file implementation instead. `ModelContext` is not `Sendable`, so using it from an actor means either a dedicated model actor or hopping to the main actor for every state change; both add suspension points inside what is currently an atomic transition. Writing the whole set is O(records), but the runtime bounds the record count and the input size, and it has a property an append log lacks: any successful write repairs every earlier failed one. If your app already has a database, implement `ToolJournal` on it; the runtime does not care.

**One pure transition function.** Every change to a record goes through `ToolJobRecord.applying(_:)`, which returns a new record or a reason for refusal. The race between "the tool finished" and "the timeout fired" is not handled by timing; it is handled by the second event being refused. That makes the hardest property (first outcome wins) testable without threads, and checkable against a broken implementation.

**No `await` inside the actor's methods.** Every public method of `ToolRuntime` is synchronous on the actor. Actor reentrancy bugs come from a check, an `await`, then an act on stale state; there is nowhere for that to happen here. The only suspension points are in the worker and timer tasks (and the hop that removes a finished observer), which report back through synchronous methods that re-check the record (and its attempt number) before changing anything.

**A timed-out tool keeps its slot until it really returns.** Freeing the slot at the timeout would let the next call start while the old one is still burning CPU or holding the camera. The slot tracks work, not bookkeeping. One static function, `runAttempt`, owns the slot for an attempt and releases it exactly once on every path, which is why it is tested on its own.

**Branches drop results; sessions keep them.** A first design counted conversation revisions and treated any newer revision as "stale". That is wrong for async tools: Claude *keeps working* after "running", so the transcript grows while the tool runs, and the result is still wanted. What actually invalidates a result is the turn that asked for it disappearing (an edit or regenerate at or before the call), so the cursor carries a branch id that the app changes only then. A second draft also dropped results when the user switched chats; that just recreated the first failure in "Why this matters" for the chat they left. Now another session's results wait for it, and `closeSession` exists for a chat that is really gone.

**Rerun is opt-in per tool.** The default for a crash-interrupted call is to tell the model it was interrupted. Rerunning is only safe if `execute` is idempotent: the first attempt may have finished its side effects (a share, a write) before the process died. A photo scan opts in; a "share with my coach" tool does not.

**`.auto` approval is a local rule.** `.alwaysAsk` and `.alwaysAllow` mirror Claude Managed Agents' `always_ask` / `always_allow` permission policies. `.auto` is this package's own addition: read-only tools run, side-effecting tools ask.

**Transport-agnostic.** The runtime returns `ImmediateReply.running`, final `OutgoingToolResult`s and nothing else. It does not build Messages API JSON. That keeps it independent of SDK versions and testable without a network.

## Honest limits

### What your app has to do

- **It does not encode the wire format.** It tells you *what* to send ("running" now, this final content and `is_error` later); your client builds the `tool_result` blocks. The package was written from a public write-up of the GA release, without Anthropic's async-tools documentation or SDK source, so field names are deliberately not encoded; check them against the docs for your SDK version.
- **"Exactly once" needs your transport's help.** The runtime offers each final result, with the same payload, until an acknowledgement reaches disk, and never after. If the app dies between sending and acknowledging, or the acknowledgement could not be written before it died, the result is offered again on next launch. The receiving side must treat a second final result for the same `tool_use_id` as a duplicate.
- **Fetch for the cursor you send into.** Delivery is a pull. Use `pendingDeliveries(for:)` with the cursor your transport is about to send into (as in the example above); it returns nothing if the runtime has moved on. Do not let a send and an `advance(to:)` for the same chat interleave between that fetch and the send.
- **Branch changes are re-derived, not strictly journaled.** `advance(to:)` cancels an abandoned branch's work with a best-effort write. Persist your own cursor before calling it: on relaunch, the abandonment is re-derived from the cursor you pass to `init`.
- **Call `resumeRecoveredWork()` after launch.** Requeued and never-started calls wait for it; until you call it, their results are owed but nothing runs.
- **Rejections are remembered in memory only.** A repeated `tool_use_id` gets the same rejection while the runtime remembers it (up to `maxRetainedHandedOffJobs` of them, at least one; each kept as a fixed-size fingerprint, never the input itself). They are not journaled (a `journalUnavailable` rejection could not be), so after a relaunch a resubmitted rejected id is evaluated afresh: do not resubmit a `tool_use` you have already answered with an error.
- **Snapshots can be ahead of disk.** `observe()` shows memory. While `hasUnsavedChanges` is true, outcomes on screen are provisional: a crash before the next successful write recovers from the older state.
- **No background-execution policy.** The runtime does not request `BGContinuedProcessingTask` or background time; that is the host app's decision. What it does guarantee is that being killed is survivable: the call is answered (interrupted or rerun) on next launch.
- **No server relay.** While the app is suspended, nothing talks to the API. A relay that holds the conversation open is out of scope.

### What the journal does and does not survive

- **Durable against process death, not power loss.** `FileToolJournal` replaces its file atomically but does not `fsync`; a power loss or kernel panic right after a save can lose that save.
- **It stores tool data.** The journal holds tool inputs and outputs in plain JSON, for unfinished calls and up to `maxRetainedHandedOffJobs` finished ones. It is excluded from backups by default and readable after first unlock (or only while unlocked, with `.completeFileProtection`; then, while the device is locked, the runtime cannot start; `submit`, `approve`, `deny`, `cancel` and `closeSession` refuse; queued calls fail instead of starting; and `pendingDeliveries()` offers nothing until a write succeeds). Inputs are capped by `maxInputBytes`; outputs are not capped, because they come from your own tools.
- **One runtime per journal file.** There is no file lock. Do not open the same file from two runtimes or from an app extension.
- **An unreadable journal stops the runtime.** If `init` throws a `JournalError` (a corrupt file, or one from a newer version of this package), move the file aside rather than deleting it silently, and start a fresh runtime; calls recorded in it are not answered.
- **While the journal cannot be written, results wait.** `hasUnsavedChanges` tells you when; `pendingDeliveries()` retries the write each time you call it (a failed retry does not wake observers, so delivering on every `observe()` snapshot does not spin).
- **Call `shutdown()` before replacing a runtime.** Releasing a runtime cancels its work, but `shutdown()` is what guarantees nothing more is written, and it stops offering results: any not yet acknowledged are offered by the next runtime on the journal. Unlike a real process kill, a tool that ignores cancellation keeps running after `shutdown()`; a new runtime on the same journal may report it interrupted, or rerun it alongside the old attempt.

### Bounds and trade-offs

- **Owed results of other chats count against the limit.** Results owed to a chat the user has left wait for it, and count toward `maxPendingJobs` until they are delivered or `closeSession` drops them. A host with many chats should call `closeSession` for chats it closes.
- **Approvals do not expire.** Calls waiting for the user count toward `maxPendingJobs` until they are approved, denied or cancelled. If users may ignore approval prompts, cancel stale ones.
- **Compaction forgets.** After a finished record is compacted (oldest first, beyond `maxRetainedHandedOffJobs`), a duplicate of that `tool_use_id` is treated as new. Real duplicates come from retries within seconds; size the limit to your traffic.
- **Cancellation is cooperative.** `cancel` and timeouts cancel the tool's task, and the model is told the tool was asked to stop. A tool that ignores cancellation keeps running (and keeps its slot) until it returns, and may still act; its result is discarded and counted in `metrics.lateResultsDiscarded`.
- **Numbers are `Double`s.** `JSONValue` holds every number as a `Double`, so integers beyond ±2^53 lose precision; pass large identifiers to tools as strings.

## Verification

(Filled in after CI reports on the pushed code — see below.)

## License

MIT

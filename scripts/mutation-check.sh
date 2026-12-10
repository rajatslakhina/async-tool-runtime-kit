#!/usr/bin/env bash
# Mutation check: each `run` line deletes or weakens one guard behind a row of
# the README's "What the runtime guarantees" table (plus policy, gate, journal
# and id guards), rebuilds, runs the tests,
# and restores the file. Every mutant must
# be "killed" (a test fails, or the run exceeds 10 minutes). A mutant that
# does not compile, or a pattern that does not match the source exactly
# once, counts as a failure too. Needs python3 (installed with Xcode or the
# Command Line Tools, which swift needs anyway), perl and rsync.
# Exit code = number of mutants that were not killed, so CI enforces it;
# 255 if the setup or the unmutated baseline fails (then nothing is counted).
#
# Every mutant is applied to a temporary copy of the package, never to the
# working tree, so an interrupted run (even SIGKILL) or a concurrent
# `git add` cannot capture a mutant.
set -u
# Tests poll with `eventually`; a shorter budget makes each mutant fail fast.
# The unmutated baseline below runs with the same budget and must pass.
export EVENTUALLY_BUDGET_MS=${EVENTUALLY_BUDGET_MS:-3000}
for tool in swift python3 perl rsync; do
  command -v "$tool" > /dev/null 2>&1 || { echo "$tool is required"; exit 255; }
done
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)" || { echo "cannot find the package root"; exit 255; }
WORK="$(mktemp -d)" || { echo "mktemp -d failed"; exit 255; }
[ -n "$WORK" ] && [ -d "$WORK" ] || { echo "no temporary directory"; exit 255; }
WORK="$(cd "$WORK" && pwd -P)" || { echo "cannot resolve $WORK"; exit 255; }
BACKUP=""
CURRENT=""
# Restore the mutated file and remove the copy even if the script is
# interrupted (installed before the copy is made).
restore() { if [ -n "$CURRENT" ]; then cp "$BACKUP" "$CURRENT"; CURRENT=""; fi; }
trap 'restore; [ -n "$BACKUP" ] && rm -f "$BACKUP"; rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# A temporary directory inside the package (TMPDIR pointing into it) would
# put the mutants in the working tree after all: refuse.
case "$WORK/" in "$ROOT"/*) WORK_INSIDE=1 ;; *) WORK_INSIDE=0 ;; esac
if [ "$WORK_INSIDE" = 1 ]; then rmdir "$WORK"; WORK=""; echo "the temporary directory is inside the package; set TMPDIR elsewhere"; exit 255; fi
rsync -a --exclude .build --exclude .git --exclude .swiftpm "$ROOT/" "$WORK/" || { echo "copying the package failed"; exit 255; }
cd "$WORK" || { echo "cannot enter $WORK"; exit 255; }
BACKUP="$(mktemp)" || { echo "mktemp failed"; exit 255; }
SURVIVORS=0
# Runs the tests with a 10-minute limit. The test run gets its own process
# group, and on timeout the whole group is killed, so a hung xctest child is
# not left running while later mutants build. Exit 142 means timed out.
# Ctrl-C or TERM kills the test group too, before the script removes the copy.
run_tests() {
  perl -e '
    my $limit = shift;
    my $pid = fork // die "fork: $!";
    if ($pid == 0) { setpgrp(0, 0); exec @ARGV or exit 127; }
    local $SIG{ALRM} = sub { kill "KILL", -$pid; waitpid($pid, 0); exit 142; };
    local $SIG{INT}  = sub { kill "KILL", -$pid; waitpid($pid, 0); exit 130; };
    local $SIG{TERM} = sub { kill "KILL", -$pid; waitpid($pid, 0); exit 143; };
    alarm $limit;
    waitpid($pid, 0);
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' 600 swift test --skip-build > "${1:-/dev/null}" 2>&1
}
# Baseline: the unmutated copy must build and pass, or "killed" means nothing.
if ! swift build --build-tests > baseline-build.log 2>&1; then
  echo "baseline failed: the unmutated package does not build"; tail -n 60 baseline-build.log; exit 255
fi
if ! run_tests baseline-test.log; then
  echo "baseline failed: the unmutated tests fail"; grep -E "error|failed|Executed" baseline-test.log | tail -n 40; exit 255
fi
rm -f baseline-build.log baseline-test.log
echo "baseline: ok"
S=Sources/AsyncToolRuntime
run() {
  local name=$1 file=$2 old=$3 new=$4
  cp "$file" "$BACKUP"
  CURRENT="$file"
  if ! python3 -I -c "import sys;p=sys.argv[1];s=open(p).read();o=sys.argv[2];n=sys.argv[3];sys.exit(1) if s.count(o)!=1 else open(p,'w').write(s.replace(o,n,1))" "$file" "$old" "$new" 2>/dev/null; then
    echo "$name: PATTERN MISSING"; SURVIVORS=$((SURVIVORS+1)); restore; return
  fi
  if ! swift build --build-tests > /dev/null 2>&1; then
    echo "$name: DID NOT COMPILE"; SURVIVORS=$((SURVIVORS+1))
  # run_tests bounds a mutant that makes a test hang (10 minutes).
  elif run_tests; then
    echo "$name: SURVIVED"; SURVIVORS=$((SURVIVORS+1))
  else
    echo "$name: killed"
  fi
  restore
}

# Lifecycle state machine (ToolJob.swift)
run first-outcome-wins      $S/ToolJob.swift 'guard phase != .settled else { return .failure(.alreadySettled) }' ''
run success-needs-a-run     $S/ToolJob.swift 'case .succeeded, .timedOut:
                guard phase == .running else { return .failure(.illegal(phase: phase)) }' 'case .succeeded, .timedOut:
                break'
run denied-needs-approval   $S/ToolJob.swift 'guard phase == .awaitingApproval else { return .failure(.illegal(phase: phase)) }' 'break'
run interrupted-needs-work  $S/ToolJob.swift 'guard phase == .running || phase == .queued else' 'guard true else'
run deliver-once            $S/ToolJob.swift 'guard delivery == .pending else { return .failure(.alreadyHandedOff) }
            next.delivery = .delivered' 'next.delivery = .delivered'
run deliver-needs-settled   $S/ToolJob.swift 'guard phase == .settled else { return .failure(.notSettled) }
            guard delivery == .pending else { return .failure(.alreadyHandedOff) }
            next.delivery = .delivered' 'guard delivery == .pending else { return .failure(.alreadyHandedOff) }
            next.delivery = .delivered'

# Submit (ToolRuntime.swift)
run journal-before-reply    $S/ToolRuntime.swift 'try journal.save(Array(proposed.values))' '_ = proposed'
run duplicate-detected      $S/ToolRuntime.swift 'if let existing = records[call.id] {' 'if let existing = records[call.id], false {'
run duplicate-input-checked $S/ToolRuntime.swift 'guard existing.toolName == call.toolName, existing.input == call.input else {' 'guard true else {'
run submit-current-branch   $S/ToolRuntime.swift 'guard !Self.isAbandoned(callCursor, current: cursor) else { return .notCurrentConversation }' ''
run deliveries-for-cursor   $S/ToolRuntime.swift 'guard expected == cursor else { return [] }' ''
run offered-pruned          $S/ToolRuntime.swift 'offered = offered.filter { records[$0]?.delivery == .pending }' ''
run unknown-running-interrupted $S/ToolRuntime.swift 'repaired = settle(record, record.phase == .running
                    ? .interrupted
                    :' 'repaired = settle(record, false
                    ? .interrupted
                    :'
run submit-capacity         $S/ToolRuntime.swift 'guard pending < configuration.maxPendingJobs else' 'guard true else'
run submit-finite-input     $S/ToolRuntime.swift 'guard call.input.isEncodableAsJSON else { return .unencodableInput }' ''
run rejection-remembered    $S/ToolRuntime.swift 'if let earlier = rejections[call.id] {' 'if let earlier = rejections[call.id], false {'
run rejection-fingerprint   $S/ToolRuntime.swift 'guard earlier.fingerprint == Self.fingerprint(call) else {' 'guard true else {'
run rejection-before-shutdown $S/ToolRuntime.swift '        if let earlier = rejections[call.id] {' '        guard !isShutDown else { return .rejected(call.id, .shutDown) }
        if let earlier = rejections[call.id] {'
run ack-offered-only        $S/ToolRuntime.swift 'for id in Set(ids) where offered.contains(id) {' 'for id in Set(ids) {'
run approve-launches        $S/ToolRuntime.swift 'guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(id) }
        launchWorker(for: id)' 'guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(id) }'
run approve-journaled       $S/ToolRuntime.swift 'guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(id) }
        launchWorker(for: id)' 'records = proposed; persist()
        launchWorker(for: id)'
run deny-journaled          $S/ToolRuntime.swift 'guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(id) }
        _ = takeSequence()
        reconcileDelivery(of: id)' 'records = proposed; persist()
        _ = takeSequence()
        reconcileDelivery(of: id)'
run cancel-journaled        $S/ToolRuntime.swift 'guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(id) }
        _ = takeSequence()
        stopTasks(for: id)' 'records = proposed; persist()
        _ = takeSequence()
        stopTasks(for: id)'
run end-session-journaled   $S/ToolRuntime.swift 'guard commitStrictly(proposed) else { throw ToolRuntimeError.journalUnavailable(nil) }' 'records = proposed; persist()'
run known-id-before-shutdown $S/ToolRuntime.swift 'runtime on this journal owes its result, so it must not get an error now.
        if let existing = records[call.id] {' 'runtime on this journal owes its result, so it must not get an error now.
        guard !isShutDown else { return .rejected(call.id, .shutDown) }
        if let existing = records[call.id] {'
run conflict-sends-nothing  $S/RuntimeTypes.swift 'case .rejected(_, .conflictingDuplicate): return nil' ''
run unsaved-not-offered     $S/ToolRuntime.swift 'guard !unsaved else { return [] }' ''
run pending-retries-save    $S/ToolRuntime.swift 'if unsaved { retrySave() }' ''
run failed-retry-silent     $S/ToolRuntime.swift 'metrics.journalWriteFailures = Self.bump(metrics.journalWriteFailures)
            return
        }
        unsaved = false' 'metrics.journalWriteFailures = Self.bump(metrics.journalWriteFailures)
            publish()
            return
        }
        unsaved = false'
run recovery-owed-only      $S/ToolRuntime.swift 'report.interrupted.removeAll { reconciled.records[$0]?.delivery != .pending }' ''
run cancel-text-hedged      $S/ToolJob.swift 'if it changes anything, it may already have done so, or still do so.' 'it has stopped.'
run offered-current-only    $S/ToolRuntime.swift '$0.delivery == .pending && $0.cursor == cursor }' '$0.delivery == .pending }'
run init-validates          $S/ToolRuntime.swift 'try Self.validate(loaded)' ''
run deinit-ends-observers   $S/ToolRuntime.swift 'for continuation in observers.values { continuation.finish() }
    }

    // MARK: - Submitting' '}

    // MARK: - Submitting'
run cancel-echo-not-late    $S/ToolRuntime.swift 'wasCancelled = error is CancellationError && Task.isCancelled' 'wasCancelled = false'
run input-capped            $S/ToolRuntime.swift 'encoded.count <= configuration.maxInputBytes else {' 'encoded.count >= 0 else {'

# Workers, timeouts, cancellation (ToolRuntime.swift)
run start-journaled        $S/ToolRuntime.swift 'guard commitStrictly(proposed) else {
            let message' 'records = proposed; persist()
        guard true else {
            let message'
run granted-slot-released   $S/ToolRuntime.swift 'guard let attempt = await start() else {
            await gate.release()' 'guard let attempt = await start() else {'
run late-result-published   $S/ToolRuntime.swift 'workers[id] = nil
            publish()' 'workers[id] = nil'
run timeout-fires           $S/ToolRuntime.swift 'await self?.timeOut(id, attempt: attempt)' '_ = attempt'
run timer-cancelled         $S/ToolRuntime.swift 'timers.removeValue(forKey: id)?.cancel()' '_ = timers.removeValue(forKey: id)'
run worker-cancelled        $S/ToolRuntime.swift 'workers.removeValue(forKey: id)?.cancel()' '_ = workers.removeValue(forKey: id)'
run no-writes-after-shutdown $S/ToolRuntime.swift 'guard !isShutDown, let record = records[id] else { return }' 'guard let record = records[id] else { return }'
run errors-hidden           $S/ToolRuntime.swift 'return .failed(message: "The tool failed on the device.")' 'return .failed(message: String(describing: error))'
run error-truncated         $S/ToolRuntime.swift '.prefix(ToolOutcome.maxMessageLength)' '.prefix(Int.max)'

# Delivery and conversation changes (ToolRuntime.swift)
run delivery-order          $S/ToolRuntime.swift '.sorted { ($0.settledSequence ?? 0, $0.submittedSequence) < ($1.settledSequence ?? 0, $1.submittedSequence) }
            .compactMap' '.sorted { $0.submittedSequence < $1.submittedSequence }
            .compactMap'
run late-branch-dropped     $S/ToolRuntime.swift 'if let record = records[id], record.phase == .settled, Self.isAbandoned(record.cursor, current: cursor),' 'if let record = records[id], record.phase == .settled, false,'
run other-session-kept      $S/ToolRuntime.swift 'recordCursor.sessionID == current.sessionID && recordCursor.branchID != current.branchID' 'recordCursor != current'
run ack-current-cursor      $S/ToolRuntime.swift 'guard let record = records[id], record.cursor == cursor,
                  case .success(let next) = record.applying(.markDelivered)' 'guard let record = records[id],
                  case .success(let next) = record.applying(.markDelivered)'
run end-session-drops       $S/ToolRuntime.swift 'if case .success(let dropped) = current.applying(.drop(.sessionEnded)) {' 'if false, case .success(let dropped) = current.applying(.drop(.sessionEnded)) {'
run abandoned-cancelled     $S/ToolRuntime.swift 'guard cancelAbandoned else { continue }' 'guard false else { continue }'
run compaction              $S/ToolRuntime.swift 'for record in oldest { records[record.id] = nil }' '_ = oldest'

# Recovery (ToolRuntime.swift)
run recover-interrupted     $S/ToolRuntime.swift 'repaired = settle(record, .interrupted)' 'repaired = record'
run recover-rerun-policy    $S/ToolRuntime.swift 'if executor.policy.interruption == .rerunFromStart,' 'if false,'
run recover-unknown-tool    $S/ToolRuntime.swift 'if record.phase != .settled, executors[record.toolName] == nil {' 'if false {'
run recover-not-started     $S/ToolRuntime.swift 'report.notYetStarted.append(record.id)' 'break'
run resume-launches         $S/ToolRuntime.swift 'launchWorker(for: record.id)' '_ = record'

# Policy, gate, journal, ids
run auto-asks-for-writes    $S/ToolExecutor.swift 'case .auto: return risk == .sideEffecting' 'case .auto: return false'
run timeout-clamped         $S/ToolExecutor.swift 'self.timeout = min(max(timeout, Self.minTimeout), Self.maxTimeout)' 'self.timeout = timeout'
run gate-limit              $S/ConcurrencyGate.swift 'if inUse < limit, waiters.isEmpty {' 'if waiters.isEmpty {'
run gate-fifo               $S/ConcurrencyGate.swift 'let next = waiters.removeFirst()' 'let next = waiters.removeLast()'
run gate-no-negative        $S/ConcurrencyGate.swift 'guard inUse > 0 else { return }' ''
run journal-newer-format    $S/ToolJournal.swift 'guard probe.formatVersion <= Self.formatVersion else {' 'guard true else {'
run journal-duplicates      $S/ToolRuntime.swift 'guard seen.insert(record.id).inserted else { throw JournalError.duplicateRecord(record.id) }' ''
run journal-well-formed     $S/ToolRuntime.swift 'guard record.isWellFormed else { throw JournalError.invalidRecord(record.id) }' ''
run journal-no-backup       $S/ToolJournal.swift 'values.isExcludedFromBackup = true' 'values.isExcludedFromBackup = false'
run id-length-cap           $S/ToolCall.swift 'rawValue.utf8.count <= Self.maxLength else { return nil }' 'true else { return nil }'
run id-cap-counts-bytes     $S/ToolCall.swift 'rawValue.utf8.count <= Self.maxLength else { return nil }' 'rawValue.count <= Self.maxLength else { return nil }'
run no-offers-after-shutdown $S/ToolRuntime.swift '        guard !isShutDown else { return [] }
        guard expected == cursor else { return [] }' '        guard expected == cursor else { return [] }'

echo "survivors: $SURVIVORS"
exit $SURVIVORS

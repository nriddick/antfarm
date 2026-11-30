/++
 + Public types, options, exceptions, and `TaskHandle` for `ant_fibers`.
 +/
module ant_fibers.types;

import antfarm : avgCostForChunk;
import ant_fibers.scheduler : FiberDomain;
import ant_fibers.task : FiberTask, Phase, phaseOf;
import core.atomic;
import core.thread : Fiber;
import core.time : Duration, MonoTime;

alias Signal = ulong;
// Application signals keep the high bit clear (reserved, as it always was).
package enum Signal timerSignalBit = 1UL << 63;
/// Default `FiberDomainOptions.recordRetention`: the worst-case records of
/// 4,096 tasks that are live or terminal but not yet retired (about 1.2 MiB
/// per domain, 128 KiB of it scanned by the GC).
enum size_t defaultRecordRetention = 16_384;
package enum uint lifecycleRecordsPerTask = 4;
// Cost class of a Fiber flush table: claims of 8 entries.
package enum uint flushAvgCost = avgCostForChunk(8);

/// How a wait ended, in the low bits of a task's wait word. The word's high
/// bits count waits; see FiberTask.armWait.
package enum WaitCause : ubyte
{
    none,
    armed,      // the wait is live and unclaimed
    signalled,  // an event, semaphore, signal or join completion claimed it
    timedOut,   // its timer claimed it
    cancelled,  // cancellation claimed it
    withdrawn,  // its own fiber claimed it before parking
}
package enum uint waitCauseBits = 3;
package enum ulong waitCauseMask = (1UL << waitCauseBits) - 1;
static assert(WaitCause.max <= waitCauseMask);

enum FiberOutcome : ubyte
{
    pending,
    completed,
    failed,
    cancelled,
}

enum FiberJoinStatus : ubyte
{
    pending,
    completed,
    failed,
    cancelled,
    timedOut,
    wouldBlock,
    wrongDomain,
    staleHandle,
}

/// Generation-stable observation returned by poll and external joins.
struct FiberJoinResult
{
    TaskHandle task;
    FiberJoinStatus status;
    FiberOutcome outcome;
    CancellationDisposition cancellationDisposition;
    Throwable failure;

    @property bool terminal() const nothrow @nogc
    {
        return status == FiberJoinStatus.completed
            || status == FiberJoinStatus.failed
            || status == FiberJoinStatus.cancelled;
    }
}

enum CancellationResult : ubyte
{
    staleHandle,
    alreadyTerminal,
    alreadyRequested,
    wonBeforeEntry,
    requestedRunning,
    requestedReady,
    requestedWaiting,
}

/// Result of submitting a generation-paired request to the domain control
/// lane. Submission does not imply that cancellation beat terminal entry.
enum CancellationSubmission : ubyte
{
    queued,
    staleHandle,
}

/// Application result for one queued remote cancellation request.
struct CancellationApplication
{
    TaskHandle task;
    CancellationResult result;
}

enum CancellationDisposition : ubyte
{
    none,
    pending,
    acknowledged,
    resultAbrogated,
    cleanupFailed,
}

enum FiberLifecycleKind : ubyte
{
    admitted,
    cancellation,
    terminal,
    failure,
}

/// Immutable snapshot copied out of the ordered lifecycle lane. `sequence` is
/// domain-local and assigned by the Director-side drain in queue order.
struct FiberLifecycleEvent
{
    ulong sequence;
    FiberLifecycleKind kind;
    TaskHandle task;
    FiberOutcome outcome;
    CancellationResult cancellation;
    CancellationDisposition cancellationDisposition;
    Throwable failure;
}

/// Receives each lifecycle record during `FiberDomain.retire`, by value: the
/// copy, including its failure reference, is the handler's to keep.
alias FiberLifecycleHandler = void delegate(FiberLifecycleEvent);

/// Receives each terminal task during `FiberDomain.retire`, before the task
/// is recycled. The task is valid only for the duration of the call.
alias FiberCompletionHandler = void delegate(FiberTask);

/// Which threads may retire a domain's records and terminal tasks.
enum FiberRetirement : ubyte
{
    /// Only the constructing (Director) thread: a `FiberTask` stays valid
    /// until the Director's own `retire` hands it to `onCompletion`.
    director,
    /// Any thread running a service pass. A task may be recycled at any time
    /// after it terminates, so identify tasks by `TaskHandle`. Handlers run
    /// one at a time on whichever service thread retires, must not block,
    /// and a throwing handler fails that thread's service pass.
    serviceThreads,
}

/// Construction-time configuration of a `FiberDomain`.
struct FiberDomainOptions
{
    /// Lifecycle record capacity. Spawn reserves room for 4 records per task,
    /// held from admission until termination (unused ones are returned then)
    /// and for emitted records until they are retired, and throws
    /// `FiberLifecycleBackpressure` past this limit. It therefore bounds
    /// concurrent fibers as well as unretired ones, at retention / 4. At
    /// least 4.
    size_t recordRetention = defaultRecordRetention;
    /// Each terminal task, before it is recycled; null recycles silently.
    FiberCompletionHandler onCompletion;
    /// Each lifecycle record, in sequence order. Null: no record is emitted
    /// (there would be no reader), while admission still reserves and
    /// bounds as if they were.
    FiberLifecycleHandler onRecord;
    /// Who may retire records and terminal tasks.
    FiberRetirement retirement = FiberRetirement.director;
}

/// Parameters of one `FiberReadyLane.serve` pass.
struct FiberServicePass
{
    /// Poll timers and report the earliest deadline.
    bool responder = true;
    /// The caller consumed Farm work just before this pass: flush only a full
    /// batch, so publication accumulates while work flows.
    bool consumedWork;
    /// Ready tasks per flushed table; must be nonzero.
    size_t flushBatch = 32;
    /// Ant Farm cost class of a flushed table.
    uint avgCost = flushAvgCost;
}

/// What one service pass did.
struct FiberServiceResult
{
    /// Anything was applied, woken, delivered, flushed or retired.
    bool progress;
    /// Ready tasks published to the Farm.
    size_t flushed;
    /// Earliest armed timer deadline in MonoTime ticks (responders only),
    /// or long.max.
    long deadline = long.max;
}

enum FiberEventMode : ubyte
{
    autoReset,
    manualReset,
}

final class FiberCancelled : Exception
{
    this() pure nothrow @nogc @safe { super("fiber cancelled"); }
}

final class FiberLifecycleBackpressure : Exception
{
    immutable size_t limit;
    immutable size_t reserved;

    this(size_t limit, size_t reserved)
    {
        this.limit = limit;
        this.reserved = reserved;
        super("fiber lifecycle retention limit reached");
    }
}

package ulong taskDiagnosticId(FiberTask slot, ulong generation) nothrow @nogc
{
    // SplitMix64 finalizer over the stable slot address and logical generation.
    // This is a trace key, not an identity proof or security boundary.
    ulong x = cast(ulong) cast(void*) slot;
    x ^= generation + 0x9E37_79B9_7F4A_7C15UL + (x << 6) + (x >> 2);
    x = (x ^ (x >> 30)) * 0xBF58_476D_1CE4_E5B9UL;
    x = (x ^ (x >> 27)) * 0x94D0_49BB_1331_11EBUL;
    return x ^ (x >> 31);
}

/// Stable logical identity for recyclable task storage. Equality and validity
/// use the exact slot/generation pair; diagnosticId is only a compact trace key
/// and is never used as proof of identity.
struct TaskHandle
{
    package FiberTask slot;
    ulong generation;
    ulong diagnosticId;

    /// Non-blocking, generation-stable status and terminal-data snapshot.
    FiberJoinResult poll() const nothrow @nogc @trusted
    {
        FiberJoinResult result;
        result.task = TaskHandle(cast(FiberTask) slot, generation, diagnosticId);
        auto task = cast(FiberTask) slot;
        if (task is null || generation == 0)
        {
            result.status = FiberJoinStatus.staleHandle;
            return result;
        }
        immutable opening = atomicLoad!(MemoryOrder.acq)(
            task.state.control.generationState);
        if (opening != generation)
        {
            result.status = FiberJoinStatus.staleHandle;
            return result;
        }
        if (phaseOf(atomicLoad!(MemoryOrder.acq)(
                task.state.control.controlWord)) != Phase.terminated)
        {
            result.status = atomicLoad!(MemoryOrder.acq)(
                    task.state.control.generationState) == generation
                ? FiberJoinStatus.pending
                : FiberJoinStatus.staleHandle;
            return result;
        }
        FiberOutcome outcome;
        Throwable failure;
        CancellationDisposition disposition;
        if (!terminalSnapshot(outcome, failure, disposition))
        {
            result.status = FiberJoinStatus.staleHandle;
            return result;
        }
        result.outcome = outcome;
        result.failure = failure;
        result.cancellationDisposition = disposition;
        final switch (outcome)
        {
        case FiberOutcome.pending:
            result.status = FiberJoinStatus.pending;
            break;
        case FiberOutcome.completed:
            result.status = FiberJoinStatus.completed;
            break;
        case FiberOutcome.failed:
            result.status = FiberJoinStatus.failed;
            break;
        case FiberOutcome.cancelled:
            result.status = FiberJoinStatus.cancelled;
            break;
        }
        return result;
    }

    /// Block an external OS thread until this generation terminates or becomes
    /// stale. Managed fibers must use a scheduler-aware join instead of
    /// blocking their worker.
    FiberJoinResult join() const nothrow @nogc @trusted
    {
        return joinImpl(false, Duration.init);
    }

    /// Timed external blocking join. `timedOut` is returned only while the
    /// same generation remains live after the timeout.
    FiberJoinResult join(Duration timeout) const nothrow @nogc @trusted
    {
        return joinImpl(true, timeout);
    }

    private FiberJoinResult joinImpl(bool timed, Duration timeout)
        const nothrow @nogc @trusted
    {
        if (FiberDomain.currentTask !is null)
            return FiberJoinResult(
                TaskHandle(cast(FiberTask) slot, generation, diagnosticId),
                FiberJoinStatus.wouldBlock);
        auto initial = poll();
        if (initial.status != FiberJoinStatus.pending) return initial;
        auto task = cast(FiberTask) slot;
        if (!task.registerJoinWaiter(generation)) return poll();
        scope (exit) task.unregisterJoinWaiter();
        auto afterRegistration = poll();
        if (afterRegistration.status != FiberJoinStatus.pending)
            return afterRegistration;
        if (timed)
        {
            if (!task.state.join.terminalEvent.wait(timeout))
            {
                auto afterTimeout = poll();
                if (afterTimeout.status == FiberJoinStatus.pending)
                    afterTimeout.status = FiberJoinStatus.timedOut;
                return afterTimeout;
            }
        }
        else
            task.state.join.terminalEvent.wait();
        return poll();
    }

    /// Suspend the current managed Fiber without blocking its worker until a
    /// task in the same domain terminates. Completion registration and the
    /// terminal recheck are one target-list transaction, so no wake is lost.
    FiberJoinResult joinFiber() @trusted
    {
        return joinFiberImpl(MonoTime.init, false);
    }

    /// Scheduler-aware timed join. Timeout wakeup shares the existing indexed
    /// timer arbitration with signal waits and cancellation.
    FiberJoinResult joinFiber(Duration timeout) @trusted
    {
        return joinFiberImpl(MonoTime.currTime + timeout, true);
    }

    private FiberJoinResult joinFiberImpl(MonoTime deadline, bool timed)
    {
        auto initial = poll();
        if (initial.status != FiberJoinStatus.pending) return initial;
        auto waiter = FiberDomain.currentTask;
        if (waiter is null)
            return FiberJoinResult(
                TaskHandle(cast(FiberTask) slot, generation, diagnosticId),
                FiberJoinStatus.wouldBlock);
        auto target = cast(FiberTask) slot;
        if (target is waiter)
            return FiberJoinResult(
                TaskHandle(target, generation, diagnosticId),
                FiberJoinStatus.wouldBlock);
        if (target !is null && target.domain !is waiter.domain)
            return FiberJoinResult(
                TaskHandle(target, generation, diagnosticId),
                FiberJoinStatus.wrongDomain);

        auto domain = waiter.domain;
        while (true)
        {
            auto observed = poll();
            if (observed.status != FiberJoinStatus.pending) return observed;
            if (timed && MonoTime.currTime >= deadline)
            {
                observed.status = FiberJoinStatus.timedOut;
                return observed;
            }
            if (waiter.cancellationRequested) throw new FiberCancelled;
            immutable armed = waiter.armWait();
            if (waiter.cancellationRequested)
            {
                waiter.withdrawWait(armed);
                throw new FiberCancelled;
            }
            // False: the target finished (or was recycled) first; re-poll.
            if (!target.registerManagedJoinWaiter(waiter, generation))
            {
                waiter.withdrawWait(armed);
                continue;
            }
            if (timed)
            {
                try
                    domain.armTimer(waiter, deadline, armed);
                catch (Throwable failure)
                {
                    target.removeManagedJoinWaiter(waiter);
                    throw failure;
                }
            }
            Fiber.yield();
            // No-op when completion unlinked us; required after a timeout or
            // cancellation, before this fiber can wait again.
            target.removeManagedJoinWaiter(waiter);
            if (timed) domain.disarmTimer(waiter);
            if (waiter.cancellationRequested) throw new FiberCancelled;
        }
    }

    @property bool current() const nothrow @nogc
    {
        return slot !is null && slot.generation == generation;
    }

    /// Read a terminal outcome only if this handle still names the slot's
    /// current logical generation. False is stale or not yet terminal.
    bool tryOutcome(out FiberOutcome result) const nothrow @nogc
    {
        Throwable ignored;
        CancellationDisposition ignoredCancellation;
        FiberOutcome snapshot;
        if (!terminalSnapshot(snapshot, ignored, ignoredCancellation)) return false;
        result = snapshot;
        return true;
    }

    /// Ditto for the retained failure. A successful read may return null for
    /// completed/cancelled tasks.
    bool tryException(out Throwable result) const nothrow @nogc
    {
        FiberOutcome ignored;
        CancellationDisposition ignoredCancellation;
        Throwable snapshot;
        if (!terminalSnapshot(ignored, snapshot, ignoredCancellation)) return false;
        result = snapshot;
        return true;
    }

    bool tryCancellationDisposition(out CancellationDisposition result) const
        nothrow @nogc
    {
        FiberOutcome ignoredOutcome;
        Throwable ignoredFailure;
        CancellationDisposition snapshot;
        if (!terminalSnapshot(ignoredOutcome, ignoredFailure, snapshot))
            return false;
        result = snapshot;
        return true;
    }

    private bool terminalSnapshot(out FiberOutcome result, out Throwable error,
        out CancellationDisposition disposition)
        const nothrow @nogc
    {
        auto task = slot;
        if (task is null || generation == 0) return false;
        immutable opening = atomicLoad!(MemoryOrder.acq)(
            task.state.control.generationState);
        if (opening != generation
            || phaseOf(atomicLoad!(MemoryOrder.acq)(
                task.state.control.controlWord)) != Phase.terminated)
            return false;
        auto observedOutcome = cast(FiberOutcome)
            atomicLoad!(MemoryOrder.acq)(task.state.control.outcomeState);
        auto observedFailure = cast(Throwable)
            atomicLoad!(MemoryOrder.acq)(task.failure);
        auto observedDisposition = cast(CancellationDisposition)
            atomicLoad!(MemoryOrder.acq)(
                task.state.control.cancellationDispositionState);
        immutable closing = atomicLoad!(MemoryOrder.acq)(
            task.state.control.generationState);
        if (closing != generation) return false;
        result = observedOutcome;
        error = observedOutcome == FiberOutcome.failed ? observedFailure : null;
        disposition = observedDisposition;
        return true;
    }

    bool opEquals(const TaskHandle rhs) const nothrow @nogc
    {
        return slot is rhs.slot && generation == rhs.generation;
    }
}

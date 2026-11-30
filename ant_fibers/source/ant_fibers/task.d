/++
 + `FiberTask` and its cache-line-isolated control-word layout.
 +/
module ant_fibers.task;

import ant_fibers.cacheline;
import ant_fibers.scheduler : FiberDomain, FiberReadyLane;
import ant_fibers.types;
import core.atomic;
import core.sync.event : Event;
import core.thread : Fiber, Thread;

version (TSan)
{
    import ldc.attributes : llvmAttr;

    private extern(C) nothrow @nogc
    {
        void* __tsan_get_current_fiber();
        void* __tsan_create_fiber(uint flags);
        void __tsan_destroy_fiber(void* fiber);
        void __tsan_switch_to_fiber(void* fiber, uint flags);
    }
}

static assert(size_t.sizeof == 8, "ant_fibers is 64-bit only");

/// Exclusive-owner execution phase. Cancelled/signalled twins live in the
/// event fields of `controlWord`, not here.
package enum Phase : uint
{
    ready,
    running,
    waiting,
    terminating,
    terminated,
}

/// `FiberTaskControl.controlWord` layout (one atomic ulong):
/// [63:32] PHASE, [31:24] PARK, [23:16] WAKE, [15:8] ENTER, [7:0] CANCEL.
/// Event fields are fetch_add-only while a generation is live. Phase changes
/// are fetch_add of a shifted delta so they compose with in-flight CANCEL.
package enum ulong ctrlCancel = 1UL;
package enum ulong ctrlEnter  = 1UL << 8;
package enum ulong ctrlWake   = 1UL << 16;
package enum ulong ctrlPark   = 1UL << 24;
package enum uint  ctrlPhaseShift = 32;
package enum ulong ctrlCancelMask = 0xFFUL;
package enum ulong ctrlEnterMask  = 0xFFUL << 8;
package enum ulong ctrlWakeMask   = 0xFFUL << 16;
package enum ulong ctrlParkMask   = 0xFFUL << 24;
package enum ulong ctrlParkWake   = ctrlPark + ctrlWake;

static assert(ctrlEnter == ctrlCancel << 8);
static assert(ctrlWake == ctrlEnter << 8);
static assert(ctrlPark == ctrlWake << 8);

package ulong controlWordFor(Phase phase) pure nothrow @nogc
{
    return (cast(ulong) phase) << ctrlPhaseShift;
}

package Phase phaseOf(ulong word) pure nothrow @nogc
{
    return cast(Phase)(word >> ctrlPhaseShift);
}

package uint ctrlField(ulong word, ulong addend) pure nothrow @nogc
{
    return cast(uint)((word / addend) & 0xFFUL);
}

align(64) package struct FiberTaskControl
{
    shared ulong controlWord;
    shared ubyte outcomeState;
    shared ulong generationState;
    shared ulong cancelGeneration;
    shared ulong lastResumeIdentityState;
    shared ulong resumeCountState;
    shared ulong migrationCountState;
    shared ubyte cancellationEventEmitted;
    shared ubyte cancellationDispositionState;
}
static assert(FiberTaskControl.sizeof == cacheLineSize);

/// DRuntime's Event contains only OS synchronization storage/handles, not GC
/// references. Keep its cross-thread mutations off the task object's GC line.
align(64) package struct FiberJoinControl
{
    Event terminalEvent;
    shared uint state;
}
static assert(FiberJoinControl.sizeof % cacheLineSize == 0);

/// First line owns this task's inbound managed-join list. The second line is
/// this task's outbound membership when it joins another task. Raw task words
/// are safe outside GC scans because every participating task remains an
/// active domain root until the membership is detached.
align(64) package struct FiberManagedJoinControl
{
    shared int gate;
    ubyte[4] gateAlignment;
    shared size_t headWord;
    shared uint waiterCount;
    ubyte[44] listPadding;

    shared size_t targetWord;
    shared size_t nextWord;
    shared size_t previousWord;
    shared ulong targetGeneration;
    // This task's wait claim word (FiberTask.armWait). Every waker of any
    // container CASes it; it shares the line with the outbound membership.
    shared ulong waitWord;
    ubyte[24] membershipPadding;
}
static assert(FiberManagedJoinControl.sizeof == 2 * cacheLineSize);
static assert(FiberManagedJoinControl.targetWord.offsetof == cacheLineSize);

/// Single cache-line-aligned allocation per `FiberTask` holding all non-GC
/// control, external-join, and managed-join lines with strict 64-byte
/// isolation between every independent contention group.
align(64) package struct FiberTaskState
{
    FiberTaskControl control;
    FiberJoinControl join;
    FiberManagedJoinControl managedJoin;
}
static assert(FiberTaskState.alignof == cacheLineSize);
static assert(FiberTaskState.sizeof % cacheLineSize == 0);
static assert(FiberTaskState.control.offsetof == 0);
static assert(FiberTaskState.join.offsetof == cacheLineSize);
static assert(FiberTaskState.managedJoin.offsetof
    == cacheLineSize + FiberJoinControl.sizeof);
static assert(FiberTaskState.managedJoin.offsetof % cacheLineSize == 0);
static assert(FiberTaskState.managedJoin.offsetof
    + FiberManagedJoinControl.targetWord.offsetof
    == FiberTaskState.managedJoin.offsetof + cacheLineSize);
static assert((FiberTaskState.managedJoin.offsetof
    + FiberManagedJoinControl.targetWord.offsetof) % cacheLineSize == 0);
version (Windows)
    static assert(FiberTaskState.sizeof == 4 * cacheLineSize);

/// A resumable unit. Fiber objects may migrate between worker threads while
/// suspended, as permitted by druntime. Carrying TLS-derived state across a
/// suspension is undefined behavior: callers and their dependencies must not
/// retain TLS addresses, references, cached accesses, or thread-relative
/// resources across scheduler boundaries.
final class FiberTask
{
    package enum uint joinClosed = 1u << 31;
    package enum uint joinWaiterMask = joinClosed - 1;
    package FiberTaskState* state;
    private bool joinEventInitialized;
    package FiberDomain domain;
    package FiberReadyLane readyLane;
    package Fiber fiber;
    version (TSan) private void* tsanContext;
    package Signal waitSignal;
    package shared(Throwable) failure;
    /// Publish chain link; owned by a PublishAccumulator or its drainer.
    package shared(FiberTask) queueNext;
    /// Waiter-queue link (WaitSet bucket, FiberEvent, FiberSemaphore), and
    /// pool freelist link; each container holds a task at disjoint times,
    /// under its own lock. A waker that claimed a detached waiter also uses
    /// it as a private chain until it adds WAKE.
    package FiberTask waitNext;
    /// Waiter-queue predecessor, for O(1) unlink by the waiter itself.
    package FiberTask waitPrev;
    /// The container whose waiter queue links this task, or null. Written
    /// only under that container's lock. The waiter unlinks itself after
    /// every wait, before it can arm another, so a linked task's current
    /// wait word is the one it linked with.
    package Object waitOwner;
    /// Timer heap position, protected by TimerSet.mutex. size_t.max means the
    /// task has no live timer registration.
    package size_t timerIndex = size_t.max;
    /// The task IS its Ant Farm payload: flush publishes this word verbatim.
    package ulong payloadWord;
    /// Requested stack size; recycled tasks keep their original stack.
    package size_t stackSize;
    /// Position in the domain's roots array; maintained under rootsMutex so
    /// completion draining is an O(1) swap-removal per task.
    package size_t rootsIndex;
    /// Double-release guard for the recycling pool (pool mutex held).
    package bool pooledFlag;
    package bool rootedFlag;

    package ulong loadControl() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(state.control.controlWord);
    }

    package Phase phase() const nothrow @nogc
    {
        return phaseOf(loadControl());
    }

    /// fetch_add an event addend. Returns the previous word.
    package ulong addCtrl(ulong addend) nothrow @nogc
    {
        debug
        {
            immutable before = ctrlField(loadControl(), addend);
            if (addend == ctrlEnter || addend == ctrlPark || addend == ctrlWake)
                assert(before == 0, "ant_fibers: control field already raised");
            else if (addend == ctrlCancel)
                assert(before < 2,
                    "ant_fibers: more than local+external CANCEL sources");
        }
        return atomicFetchAdd!(MemoryOrder.acq_rel)(
            state.control.controlWord, addend);
    }

    /// Exclusive-owner phase change. Composes with concurrent event adds.
    package ulong addPhase(Phase from, Phase to) nothrow @nogc
    {
        debug assert(phaseOf(loadControl()) == from,
            "ant_fibers: phase add from mismatched current phase");
        immutable delta = (cast(ulong) to << ctrlPhaseShift)
            - (cast(ulong) from << ctrlPhaseShift);
        return atomicFetchAdd!(MemoryOrder.acq_rel)(
            state.control.controlWord, delta);
    }

    /// Recycle/construct only: the slot is unpublished.
    package void storeControl(ulong word) nothrow @nogc
    {
        atomicStore!(MemoryOrder.rel)(state.control.controlWord, word);
    }

    package void subParkWake() nothrow @nogc
    {
        debug
        {
            immutable word = loadControl();
            assert(ctrlField(word, ctrlPark) == 1);
            assert(ctrlField(word, ctrlWake) == 1);
        }
        atomicFetchAdd!(MemoryOrder.acq_rel)(
            state.control.controlWord, 0UL - ctrlParkWake);
    }

    this(FiberDomain domain, FiberReadyLane readyLane,
         void delegate() body, size_t stackSize = 0)
    {
        initializeTask(domain, readyLane, stackSize);
        fiber = stackSize == 0 ? new Fiber(body) : new Fiber(body, stackSize);
    }

    this(FiberDomain domain, FiberReadyLane readyLane,
         void function() body, size_t stackSize = 0)
    {
        initializeTask(domain, readyLane, stackSize);
        fiber = stackSize == 0 ? new Fiber(body) : new Fiber(body, stackSize);
    }

    /// PublishAccumulator stub node: never resumed, never published.
    package this() nothrow @nogc
    {
        initializeState();
    }

    ~this() nothrow @nogc
    {
        version (TSan) clearTsanContext();
        if (state !is null)
        {
            if (joinEventInitialized)
            {
                state.join.terminalEvent.terminate();
                joinEventInitialized = false;
            }
            freeCacheLine(state);
            state = null;
        }
    }

    version (TSan)
    {
        // LDC 1.43's druntime switches native stacks, but only has ASan hooks.
        // TSan must retain its shadow call stack with the task on migration.
        // Nothing instrumented may run between the TSan and native switches:
        // use druntime's non-template call overload (already compiled without
        // TSan), and keep this bridge uninlined and wholly uninstrumented.
        @llvmAttr("disable_sanitizer_instrumentation")
        pragma(inline, false)
        package Throwable callWithTsan() nothrow @nogc
        {
            if (tsanContext is null) tsanContext = __tsan_create_fiber(0);
            auto caller = __tsan_get_current_fiber();
            // The caller and task run sequentially: carry that ordering across
            // the switch, including the caller's currentTask TLS assignment.
            __tsan_switch_to_fiber(tsanContext, 0);
            // Rethrow.no cannot throw or allocate; the runtime-argument overload
            // cannot express these attributes because Rethrow.yes can throw.
            auto call = cast(Throwable delegate(Fiber.Rethrow) nothrow @nogc)
                &fiber.call;
            auto failure = call(Fiber.Rethrow.no);
            __tsan_switch_to_fiber(caller, 0);
            return failure;
        }

        package void clearTsanContext() nothrow @nogc
        {
            if (tsanContext is null) return;
            __tsan_destroy_fiber(tsanContext);
            tsanContext = null;
        }
    }

    private void initializeState() nothrow @nogc
    {
        state = allocateCacheLine!FiberTaskState();
        atomicStore!(MemoryOrder.raw)(
            state.control.controlWord, controlWordFor(Phase.ready));
        atomicStore!(MemoryOrder.raw)(
            state.control.outcomeState, FiberOutcome.pending);
    }

    private void initializeTask(FiberDomain domain, FiberReadyLane readyLane,
                                size_t stackSize)
    {
        initializeState();
        state.join.terminalEvent.initialize(true, false);
        joinEventInitialized = true;
        this.domain = domain;
        this.readyLane = readyLane;
        this.stackSize = stackSize;
        payloadWord = cast(ulong) cast(void*) this;
    }

    package bool registerJoinWaiter(ulong expectedGeneration) nothrow @nogc
    {
        auto observed = atomicLoad!(MemoryOrder.acq)(state.join.state);
        while (true)
        {
            if ((observed & joinClosed) != 0
                || (observed & joinWaiterMask) == joinWaiterMask)
                return false;
            immutable replacement = observed + 1;
            if (cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                    &state.join.state, observed, replacement))
                break;
            observed = atomicLoad!(MemoryOrder.acq)(state.join.state);
        }
        if (atomicLoad!(MemoryOrder.acq)(state.control.generationState)
                == expectedGeneration)
            return true;
        unregisterJoinWaiter();
        return false;
    }

    package void unregisterJoinWaiter() nothrow @nogc
    {
        immutable previous = atomicFetchSub!(MemoryOrder.acq_rel)(
            state.join.state, 1u);
        assert((previous & joinWaiterMask) != 0);
    }

    package void closeJoinWaiters() nothrow @nogc
    {
        auto observed = atomicLoad!(MemoryOrder.acq)(state.join.state);
        while ((observed & joinClosed) == 0)
        {
            immutable replacement = observed | joinClosed;
            if (cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                    &state.join.state, observed, replacement))
                return;
            observed = atomicLoad!(MemoryOrder.acq)(state.join.state);
        }
    }

    package void lockManagedJoinList() nothrow @nogc
    {
        int expected;
        while (!cas!(MemoryOrder.acq, MemoryOrder.raw)(
                &state.managedJoin.gate, expected, 1))
        {
            expected = 0;
            Thread.yield();
        }
    }

    package void unlockManagedJoinList() nothrow @nogc
    {
        atomicStore!(MemoryOrder.rel)(state.managedJoin.gate, 0);
    }

    package FiberTask managedJoinTarget() nothrow @nogc
    {
        return cast(FiberTask) cast(void*) atomicLoad!(MemoryOrder.acq)(
            state.managedJoin.targetWord);
    }

    package bool registerManagedJoinWaiter(FiberTask waiter,
        ulong expectedGeneration) nothrow @nogc
    {
        lockManagedJoinList();
        scope (exit) unlockManagedJoinList();
        if (atomicLoad!(MemoryOrder.acq)(state.control.generationState)
                != expectedGeneration
            || phaseOf(atomicLoad!(MemoryOrder.acq)(state.control.controlWord))
                == Phase.terminated)
            return false;
        // The waiter armed its wait first; this only links it.
        assert(atomicLoad!(MemoryOrder.raw)(
            waiter.state.managedJoin.targetWord) == 0);
        immutable oldHeadWord = atomicLoad!(MemoryOrder.raw)(
            state.managedJoin.headWord);
        atomicStore!(MemoryOrder.raw)(waiter.state.managedJoin.targetWord,
            cast(size_t) cast(void*) this);
        atomicStore!(MemoryOrder.raw)(waiter.state.managedJoin.targetGeneration,
            expectedGeneration);
        atomicStore!(MemoryOrder.raw)(waiter.state.managedJoin.nextWord,
            oldHeadWord);
        atomicStore!(MemoryOrder.raw)(waiter.state.managedJoin.previousWord,
            size_t.init);
        if (oldHeadWord != 0)
        {
            auto oldHead = cast(FiberTask) cast(void*) oldHeadWord;
            atomicStore!(MemoryOrder.raw)(
                oldHead.state.managedJoin.previousWord,
                cast(size_t) cast(void*) waiter);
        }
        atomicStore!(MemoryOrder.raw)(state.managedJoin.headWord,
            cast(size_t) cast(void*) waiter);
        atomicFetchAdd!(MemoryOrder.rel)(state.managedJoin.waiterCount, 1u);
        return true;
    }

    package bool removeManagedJoinWaiter(FiberTask waiter) nothrow @nogc
    {
        lockManagedJoinList();
        scope (exit) unlockManagedJoinList();
        if (atomicLoad!(MemoryOrder.raw)(
                waiter.state.managedJoin.targetWord)
                != cast(size_t) cast(void*) this
            || atomicLoad!(MemoryOrder.raw)(
                waiter.state.managedJoin.targetGeneration) != generation)
            return false;
        immutable nextWord = atomicLoad!(MemoryOrder.raw)(
            waiter.state.managedJoin.nextWord);
        immutable previousWord = atomicLoad!(MemoryOrder.raw)(
            waiter.state.managedJoin.previousWord);
        if (previousWord == 0)
        {
            if (atomicLoad!(MemoryOrder.raw)(state.managedJoin.headWord)
                    != cast(size_t) cast(void*) waiter)
                return false;
            atomicStore!(MemoryOrder.raw)(state.managedJoin.headWord, nextWord);
        }
        else
        {
            auto previous = cast(FiberTask) cast(void*) previousWord;
            atomicStore!(MemoryOrder.raw)(
                previous.state.managedJoin.nextWord, nextWord);
        }
        if (nextWord != 0)
        {
            auto next = cast(FiberTask) cast(void*) nextWord;
            atomicStore!(MemoryOrder.raw)(
                next.state.managedJoin.previousWord, previousWord);
        }
        clearManagedJoinMembership(waiter);
        immutable previousCount = atomicFetchSub!(MemoryOrder.rel)(
            state.managedJoin.waiterCount, 1u);
        assert(previousCount != 0);
        return true;
    }

    package static void clearManagedJoinMembership(FiberTask waiter)
        nothrow @nogc
    {
        atomicStore!(MemoryOrder.rel)(waiter.state.managedJoin.targetWord,
            size_t.init);
        atomicStore!(MemoryOrder.raw)(waiter.state.managedJoin.nextWord,
            size_t.init);
        atomicStore!(MemoryOrder.raw)(waiter.state.managedJoin.previousWord,
            size_t.init);
        atomicStore!(MemoryOrder.raw)(
            waiter.state.managedJoin.targetGeneration, 0UL);
    }

    @property bool terminated() const nothrow @nogc
    {
        return phase() == Phase.terminated;
    }

    @property FiberOutcome outcome() const nothrow @nogc
    {
        return cast(FiberOutcome) atomicLoad!(MemoryOrder.acq)(
            state.control.outcomeState);
    }

    /// Non-null only when `outcome == FiberOutcome.failed` and publication of
    /// the terminal state has acquired.
    @property Throwable exception() nothrow @nogc
    {
        if (outcome != FiberOutcome.failed) return null;
        return cast(Throwable) atomicLoad!(MemoryOrder.acq)(failure);
    }

    @property bool cancellationRequested() const nothrow @nogc
    {
        immutable word = loadControl();
        immutable g = generation;
        // Once terminal entry has taken its atomic cutoff, a later external
        // add is counted but semantically ineffective. Only an accepted,
        // generation-tagged request remains observable in that phase.
        if (phaseOf(word) == Phase.terminating
            || phaseOf(word) == Phase.terminated)
            return g != 0
                && atomicLoad!(MemoryOrder.acq)(
                    state.control.cancelGeneration) == g;
        if ((word & ctrlCancelMask) != 0)
            return true;
        return g != 0
            && atomicLoad!(MemoryOrder.acq)(
                state.control.cancelGeneration) == g;
    }

    @property CancellationDisposition cancellationDisposition() const
        nothrow @nogc
    {
        return cast(CancellationDisposition) atomicLoad!(MemoryOrder.acq)(
            state.control.cancellationDispositionState);
    }

    @property ulong generation() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(state.control.generationState);
    }

    /// Capture this logical generation. The raw FiberTask remains recyclable;
    /// callers retaining identity across release should retain this value.
    @property TaskHandle handle() nothrow @nogc
    {
        immutable g = generation;
        return TaskHandle(this, g, taskDiagnosticId(this, g));
    }

    /// Number of successful scheduler entries, including the first one.
    @property ulong resumeCount() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(state.control.resumeCountState);
    }

    /// Number of entries whose OS-thread identity differed from the previous
    /// entry. This is observational only: Farm tasks have no thread affinity.
    @property ulong migrationCount() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(state.control.migrationCountState);
    }

    /// Opaque identity of the OS thread which most recently resumed the task.
    @property ulong lastResumeIdentity() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(
            state.control.lastResumeIdentityState);
    }

    /// Running fiber only: start a wait and return its armed word. Exactly
    /// one `claimWait` on that word succeeds, and only its winner adds WAKE,
    /// so containers, timers and cancellation need no removal protocol among
    /// themselves. The count in the high bits never resets (not even on
    /// recycling), so a stale container entry or timer can never claim a
    /// later wait. The fence pairs with the one cancellation issues between
    /// its CANCEL add and its claim: either the canceller claims this wait,
    /// or the caller's next `cancellationRequested` check sees the request.
    package ulong armWait() nothrow @nogc
    {
        immutable old = atomicLoad!(MemoryOrder.raw)(
            state.managedJoin.waitWord);
        assert((old & waitCauseMask) != WaitCause.armed);
        immutable word = ((old & ~waitCauseMask) + (1UL << waitCauseBits))
            | WaitCause.armed;
        addPhase(Phase.running, Phase.waiting);
        atomicFetchAdd!(MemoryOrder.rel)(domain.control.waitingCount, 1L);
        atomicStore!(MemoryOrder.rel)(state.managedJoin.waitWord, word);
        atomicFence!(MemoryOrder.seq)();
        return word;
    }

    /// Any waker: claim the wait `armed` names. True means the caller owns
    /// the wait's single WAKE and must deliver it (`makeWaiterReady`).
    package bool claimWait(ulong armed, WaitCause cause) nothrow @nogc
    {
        assert((armed & waitCauseMask) == WaitCause.armed);
        auto expected = armed;
        if (!cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                &state.managedJoin.waitWord, expected,
                (armed & ~waitCauseMask) | cause))
            return false;
        atomicFetchSub!(MemoryOrder.rel)(domain.control.waitingCount, 1L);
        return true;
    }

    /// Claim whatever wait is armed now. Used under a container lock (where
    /// a linked task's current wait is its linked one) and by cancellation.
    package bool claimCurrentWait(WaitCause cause) nothrow @nogc
    {
        immutable word = atomicLoad!(MemoryOrder.acq)(
            state.managedJoin.waitWord);
        return (word & waitCauseMask) == WaitCause.armed
            && claimWait(word, cause);
    }

    /// The cause that ended the most recent wait; the waiter reads it after
    /// it resumes.
    @property package WaitCause waitCause() const nothrow @nogc
    {
        return cast(WaitCause)(atomicLoad!(MemoryOrder.acq)(
            state.managedJoin.waitWord) & waitCauseMask);
    }

    /// Running fiber only: end the armed wait `armed` without parking. If a
    /// waker claimed it first, consume that waker's WAKE by suspending once.
    /// Either way the task is running again with no wake outstanding. Returns
    /// true when a waker had claimed the wait.
    package bool withdrawWait(ulong armed)
    {
        if (claimWait(armed, WaitCause.withdrawn))
        {
            addPhase(Phase.waiting, Phase.running);
            return false;
        }
        Fiber.yield();
        return true;
    }
}

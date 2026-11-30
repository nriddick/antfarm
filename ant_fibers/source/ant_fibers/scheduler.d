/++
 + DRuntime Fiber scheduling layer for Ant Farm.
 +
 + Ant Farm is only the ready-work transport. Waits are arbitrated by a claim
 + word per task (see FiberTask.armWait) and never enter the Farm,
 + and newly-ready fibers collect in `PublishAccumulator` until a producer
 + flushes a useful table. No external thread-pool package is required.
 +
 + Attributes: the entry points a Fiber body or a waker calls (`spawn` and
 + `spawnHandle`, the joins, `FiberEvent`, `FiberSemaphore`,
 + `FiberGenerationTrigger`, `yieldReady` and the sleeps) are `@trusted`, so
 + that `@safe` code can spawn, wait and post. None of them takes a pointer
 + or a length from the caller, so no argument can make them unsafe; what
 + they trust is the scheduler itself, which the suite and the
 + ThreadSanitizer lane exercise. The scheduler's internals stay `@system`.
 +/
module ant_fibers.scheduler;

public import ant_fibers.types;
public import ant_fibers.queues;
public import ant_fibers.task;
public import ant_fibers.sync;

import antfarm;
import ant_fibers.cacheline;
import core.atomic;
import core.memory : GC;
import core.sync.mutex : Mutex;
import core.thread : Fiber, Thread;
import core.time : Duration, MonoTime;

/// Preallocated so the Farm callback can fail a protocol-breaking `Fiber.yield`
/// without allocating.
private Exception rawYieldFailure;

shared static this()
{
    rawYieldFailure = new Exception(
        "ant_fibers: Fiber.yield without scheduler suspend");
}

version (unittest)
{
    // TLS scheduling seams for the wait-race tests: after a signal detaches
    // its waiters and before it wakes them, and after timer expiry claims a
    // wait and before it publishes the waiter.
    package void delegate(Signal) wakeAfterTakeHook;
    package void delegate(FiberTask) timerAfterClaimHook;
}

align(64) package struct FiberDomainControl
{
    shared int accepting;
    ubyte[60] acceptingPadding;
    shared long activeCount;
    ubyte[56] activePadding;
    shared ulong timerSequence;
    ubyte[56] timerPadding;
    shared int fatalState;
    ubyte[60] fatalPadding;
    shared long waitingCount; // armed, unclaimed waits of every kind
    ubyte[56] waitingPadding;
    shared long lifecycleReservationCount;
    ubyte[56] lifecycleReservationPadding;
    shared size_t cancellationRequestCount;
    ubyte[cacheLineSize - size_t.sizeof] cancellationRequestPadding;
    // Retirement: one gate holder; the backlog count is read by any thread.
    shared int retireGate;
    shared uint retireBacklogCount;
    ubyte[56] retirePadding;
}
static assert(FiberDomainControl.sizeof == 8 * cacheLineSize);
static assert(FiberDomainControl.waitingCount.offsetof
    == 4 * cacheLineSize);
static assert(FiberDomainControl.lifecycleReservationCount.offsetof
    == 5 * cacheLineSize);

align(64) private struct FiberReadyLaneControl
{
    shared long publishedCount;
    ubyte[56] publishedPadding;
}
static assert(FiberReadyLaneControl.sizeof == cacheLineSize);

/// One ready-work transport owned by an LLC-local scheduler lane. A lane owns
/// its Farm and accumulation queue; it does not own task generations, waits,
/// timers, roots, completions, or lifecycle records.
class FiberReadyLane
{
    package AntFarm* farm;
    package FiberDomain ownerDomain;
    private FiberReadyLaneControl* readyControl;
    private PublishAccumulator publishable;
    private Callback resumeHeader;
    private enum snapshotCap = 256;

    this(AntFarm* farm)
    {
        if (farm is null)
            throw new Exception("ant_fibers: ready lane requires a farm");
        this.farm = farm;
        readyControl = allocateCacheLine!FiberReadyLaneControl();
        publishable = new PublishAccumulator;

        resumeHeader = &resumeCallback;
    }

    ~this() nothrow @nogc { freeCacheLine(readyControl); }

    package void push(FiberTask task) nothrow @nogc
    {
        assert(task !is null && task.readyLane is this);
        publishable.push(task);
    }

    /// Called when readiness originates outside the lane's current worker
    /// flow (signal, timer, cancellation, or a cross-lane join completion).
    /// Threadpool lanes override this to wake their own responder set.
    protected void noteExternalReady() nothrow @nogc {}

    /// Queued cancellation must wake domain service even when an embedding
    /// delegates ordinary readiness wakes to a control thread.
    protected void noteCancellationRequested() nothrow @nogc {}

    /// Called by a running fiber of this lane after it armed its domain's
    /// earliest timer deadline. No ready transition happens until the timer
    /// is polled, so threadpool lanes override this to wake a worker which
    /// polls the domain's timers.
    protected void noteTimerArmed() nothrow @nogc {}

    /// Retirement is pending under `FiberRetirement.director` on a thread
    /// that may not retire. No worker is woken for it; the Director polls
    /// `retirementPending`. A lane may record it for diagnostics.
    protected void noteRetirementPending() nothrow @nogc {}

    /// After `flush` wrote `written` activations and the Farm refused the
    /// rest (`refused`). Pool lanes wake consumers here: a parked worker's
    /// idle view pins ring reclamation, so a refused write with every peer
    /// parked would otherwise never succeed (the flusher parks too, and the
    /// ring stays full of consumed, unreleased tables), and a batch written
    /// while peers sleep needs one of them awake to be consumed.
    protected void noteFlushed(size_t written, bool refused) nothrow @nogc {}

    private enum size_t retirePerPass = 256;

    /// One service pass of this lane by a thread holding `token` on its Farm.
    /// In order: apply queued cancellation requests, poll timers (responders),
    /// deliver generation triggers, flush ready tasks, retire (when this
    /// thread may: `serviceThreads`, or the Director), and report the
    /// earliest deadline (responders). It never consumes Farm work: a host's
    /// loop is `service`, consume its views, and park until `deadline` when
    /// neither made progress. Throws the domain's fatal failure.
    FiberServiceResult serve(ref Token token,
        FiberServicePass pass = FiberServicePass.init)
    {
        if (pass.flushBatch == 0)
            throw new Exception("ant_fibers: flushBatch must be greater than zero");
        auto domain = ownerDomain;
        FiberServiceResult result;
        if (domain.pendingCancellationRequests != 0
            && domain.drainCancellationRequestsCounted() != 0)
            result.progress = true;
        if (pass.responder && domain.pollTimers() != 0)
            result.progress = true;
        if (domain.pollGenerationTriggers() != 0)
            result.progress = true;
        if (domain.fatal)
            throw domain.fatalException;
        // Accumulate while Farm work flows: flush a full batch, or a short
        // tail when this thread would otherwise idle.
        immutable waiting = ready;
        if (waiting >= pass.flushBatch || (!pass.consumedWork && waiting != 0))
            result.flushed = flush(token, pass.flushBatch, pass.avgCost);
        if (result.flushed != 0)
            result.progress = true;
        if (domain.retirementPending)
        {
            if (domain.options_.retirement == FiberRetirement.serviceThreads
                || domain.isDirectorThread)
            {
                size_t recordsRetired;
                if (domain.retireUnchecked(retirePerPass, recordsRetired) != 0
                    || recordsRetired != 0)
                    result.progress = true;
            }
            else
                noteRetirementPending();
        }
        long deadline;
        if (pass.responder && domain.nextTimerDeadline(deadline))
            result.deadline = deadline;
        return result;
    }

    /// Publish up to `maximum` accumulated activations using a caller-owned
    /// producer token for this lane's Farm.
    size_t flush(ref Token token, size_t maximum = 32, uint avgCost = flushAvgCost)
    {
        if (maximum > snapshotCap) maximum = snapshotCap;
        size_t written;
        auto chain = publishable.stealChain(maximum);
        if (chain.first !is null)
        {
            FiberTask[snapshotCap] nodes = void;
            size_t n;
            for (auto task = chain.first; task !is null; ++n)
            {
                assert(n < snapshotCap && task.readyLane is this);
                nodes[n] = task;
                auto next = cast(FiberTask) atomicLoad!(MemoryOrder.raw)(
                    task.queueNext);
                atomicStore!(MemoryOrder.raw)(task.queueNext,
                    cast(shared(FiberTask)) null);
                task = next;
            }
            auto bodies = TaskBodySnapshotRange(nodes[0 .. n]);
            // Count before publishing: a consumer may enter an activation
            // (noteEntered) before write() returns. Counting afterwards let
            // that decrement run first and drive the count negative. A
            // transient overcount only makes `published` conservative.
            notePublished(n);
            written = cast(size_t) farm.write(
                resumeHeader, bodies, 1, token, avgCost);
            if (written < n)
            {
                foreach (i; written .. n - 1)
                    atomicStore!(MemoryOrder.raw)(nodes[i].queueNext,
                        cast(shared(FiberTask)) nodes[i + 1]);
                publishable.putBackChain(nodes[written], nodes[n - 1], n - written);
                retractPublished(n - written);
            }
            noteFlushed(written, written < n);
        }
        return written;
    }

    @property size_t ready() nothrow @nogc { return publishable.length; }

    /// Activations written to this lane's Farm and not yet entered. A hole
    /// (`consumeNext` false) is not emptiness while this is nonzero.
    @property size_t published() nothrow @nogc
    {
        immutable n = atomicLoad!(MemoryOrder.acq)(readyControl.publishedCount);
        return n < 0 ? 0 : cast(size_t) n;
    }

    private void notePublished(size_t count) nothrow @nogc
    {
        atomicFetchAdd!(MemoryOrder.rel)(
            readyControl.publishedCount, cast(long) count);
    }

    private void retractPublished(size_t count) nothrow @nogc
    {
        immutable previous = atomicFetchSub!(MemoryOrder.acq_rel)(
            readyControl.publishedCount, cast(long) count);
        assert(previous >= cast(long) count);
    }

    package void noteEntered() nothrow @nogc
    {
        immutable previous = atomicFetchSub!(MemoryOrder.acq_rel)(
            readyControl.publishedCount, 1L);
        assert(previous > 0);
    }

    private static extern(C) void resumeCallback(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
    {
        auto body = bodyPtr[0 .. bodyWords];
        if (body.length != 1) return;
        auto task = cast(FiberTask) cast(void*) body[0];
        task.readyLane.noteEntered();
        task.domain.resume(task);
        return;
    }
}

/// Owns task generations, roots, waits, timers, cancellation, completion, and
/// lifecycle delivery across one or more ready lanes. Worker creation,
/// affinity, Farm consumption, cadence, and parking remain the embedding's
/// responsibility.
final class FiberDomain
{
    package FiberDomainControl* control;
    private WaitSet waits;
    private TimerSet timers;
    private FiberReadyLane[] readyLanes;
    private FiberReadyLane defaultReadyLane;
    private shared(FiberGenerationTrigger) deferredTriggerHead;
    private PublishAccumulator completions;
    // Completions taken but not yet retired after a throwing handler: a FIFO
    // through queueNext, owned by the retirement gate holder.
    private FiberTask retireBacklogFirst;
    private FiberTask retireBacklogLast;
    private RecordRing records;
    package FiberDomainOptions options_; // set once by the constructor
    private shared(Throwable) fatalFailure;
    private Mutex admissionMutex;
    private Thread directorThread;
    private Mutex cancellationRequestMutex;
    private TaskHandle[] cancellationRequests;
    private Mutex rootsMutex;
    package FiberTask[] roots; // keep tasks alive while only ring pointers exist
    private bool domainRooted; // roots this owner while roots[] is nonempty
    private Mutex poolMutex;
    private FiberTask[size_t] pool; // stack size → freelist of terminated tasks
    package static FiberTask currentTask;

    /// A domain without a lane; lanes attach before admission. The
    /// constructing thread is the Director.
    this(FiberDomainOptions options = FiberDomainOptions.init)
    {
        if (options.recordRetention < lifecycleRecordsPerTask
            || options.recordRetention > (size_t(1) << 40))
            throw new Exception(
                "ant_fibers: recordRetention must be 4 .. 2^40 records");
        options_ = options;
        size_t capacity = 1;
        while (capacity < options.recordRetention) capacity <<= 1;
        records = new RecordRing(capacity);
        control = allocateCacheLine!FiberDomainControl();
        atomicStore!(MemoryOrder.raw)(control.accepting, 1);
        directorThread = Thread.getThis();
        cancellationRequestMutex = new Mutex;
        waits = new WaitSet;
        timers = new TimerSet;
        completions = new PublishAccumulator;
        admissionMutex = new Mutex;
        rootsMutex = new Mutex;
        poolMutex = new Mutex;
    }

    /// A one-lane domain over `farm`.
    this(AntFarm* farm, FiberDomainOptions options = FiberDomainOptions.init)
    {
        this(options);
        defaultReadyLane = new FiberReadyLane(farm);
        attachReadyLane(defaultReadyLane);
    }

    ~this() nothrow @nogc { freeCacheLine(control); }

    /// Attach a ready lane during setup, before admission. The first lane is
    /// the default used by `spawn`, `flush` and `serve`; multi-lane
    /// embeddings (`ant_fibers.groups`, or a custom one with a
    /// `FiberReadyLane` per Farm) spawn on and serve the selected lane.
    void attachReadyLane(FiberReadyLane lane)
    {
        if (lane is null)
            throw new Exception("ant_fibers: cannot attach a null lane");
        synchronized (admissionMutex)
        {
            if (active != 0 || roots.length != 0)
                throw new Exception(
                    "ant_fibers: attach ready lanes before spawning");
            if (lane.ownerDomain !is null && lane.ownerDomain !is this)
                throw new Exception(
                    "ant_fibers: ready lane already belongs to a domain");
            foreach (existing; readyLanes)
                if (existing is lane) return;
            lane.ownerDomain = this;
            readyLanes ~= lane;
            if (defaultReadyLane is null) defaultReadyLane = lane;
        }
    }

    /// Pre-size the GC roots array so a known spawn burst does not realloc it.
    void reserve(size_t n)
    {
        synchronized (rootsMutex) roots.reserve(n);
    }

    @property size_t laneCount() const nothrow @nogc
    {
        return readyLanes.length;
    }

    package FiberReadyLane laneFor(TaskHandle handle) nothrow @nogc
    {
        auto task = handle.slot;
        return task !is null && task.domain is this
            && task.generation == handle.generation
            ? task.readyLane : null;
    }

    /// This domain's construction-time configuration.
    @property FiberDomainOptions options() nothrow @nogc
    {
        return options_;
    }

    /// Lifecycle records published or being written and not yet retired.
    @property size_t pendingRecords() const nothrow @nogc
    {
        return records.length;
    }

    /// Record slots reserved by admitted tasks or held by unretired records;
    /// spawn refuses past `options.recordRetention`.
    @property size_t reservedRecords() const nothrow @nogc
    {
        immutable count = atomicLoad!(MemoryOrder.acq)(
            control.lifecycleReservationCount);
        return count < 0 ? 0 : cast(size_t) count;
    }

    /// Terminal tasks not yet retired.
    @property size_t pendingCompletions() nothrow @nogc
    {
        return completions.length
            + atomicLoad!(MemoryOrder.acq)(control.retireBacklogCount);
    }

    /// Records or terminal tasks await `retire`.
    @property bool retirementPending() nothrow @nogc
    {
        return pendingRecords != 0 || pendingCompletions != 0;
    }

    @property bool fatal() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(control.fatalState) != 0;
    }

    @property Throwable fatalException() const nothrow @nogc
    {
        if (!fatal) return null;
        return cast(Throwable) atomicLoad!(MemoryOrder.acq)(fatalFailure);
    }

    /// Spawn reuses a released task of matching stack size when the pool has
    /// one: no GC allocation, no fiber stack mmap. The recycled task's Fiber
    /// is reset in place, so it retains (and is bounded by) its original
    /// stack; stackSize only steers pool matching on the reuse path.
    /// Accepts both `void delegate()` and `void function()` (the latter avoids
    /// constructing a delegate or closure for a module-level/static body).
    FiberTask spawn(Body)(Body body, size_t stackSize = 0) @trusted
        if (is(Body : void delegate()) || is(Body : void function()))
    {
        return spawnOn(defaultReadyLane, body, stackSize);
    }

    /// Admit a task whose runnable activations prefer `lane`, one of this
    /// domain's attached lanes.
    FiberTask spawnOn(Body)(FiberReadyLane lane, Body body,
                            size_t stackSize = 0)
        if (is(Body : void delegate()) || is(Body : void function()))
    {
        TaskHandle unused;
        return admit(lane, body, stackSize, unused);
    }

    // `handle` is captured before publication: under serviceThreads
    // retirement the task can terminate and be recycled before admit returns.
    private FiberTask admit(Body)(FiberReadyLane lane, Body body,
        size_t stackSize, out TaskHandle handle)
    {
        if (lane is null || lane.ownerDomain !is this)
            throw new Exception(
                "ant_fibers: spawn requires a lane in this domain");
        FiberTask task;
        bool recycled;
        synchronized (admissionMutex)
        {
            if (atomicLoad!(MemoryOrder.acq)(control.accepting) == 0)
                throw new Exception("ant_fibers: domain is shutting down");
            immutable reserved = reservedRecords;
            if (reserved > options_.recordRetention - lifecycleRecordsPerTask)
                throw new FiberLifecycleBackpressure(
                    options_.recordRetention, reserved);
            synchronized (poolMutex)
            {
                // An emptied size class keeps its key (null head), so a
                // steady spawn/retire cycle never deletes and reinserts it.
                auto head = stackSize in pool;
                if (head !is null && *head !is null)
                {
                    task = *head;
                    *head = task.waitNext;
                    task.waitNext = null;
                    task.pooledFlag = false;
                    recycled = true;
                }
            }
            if (task is null)
                task = new FiberTask(this, lane, body, stackSize);
            auto nextGeneration = task.generation + 1;
            // Generation zero is reserved for an unadmitted slot.
            if (nextGeneration == 0) nextGeneration = 1;
            // Invalidate old handles before touching recyclable terminal data.
            atomicStore!(MemoryOrder.rel)(
                task.state.control.generationState, nextGeneration);
            if (recycled)
            {
                assert(atomicLoad!(MemoryOrder.acq)(
                        task.state.managedJoin.waiterCount) == 0
                    && atomicLoad!(MemoryOrder.acq)(
                        task.state.managedJoin.headWord) == 0
                    && task.managedJoinTarget() is null);
                assert(atomicLoad!(MemoryOrder.acq)(task.state.join.state)
                    == FiberTask.joinClosed);
                task.state.join.terminalEvent.reset();
                atomicStore!(MemoryOrder.rel)(task.state.join.state, 0u);
                atomicStore!(MemoryOrder.rel)(task.failure,
                    cast(shared(Throwable)) null);
                task.waitSignal = 0;
                task.waitPrev = null;
                assert(task.waitOwner is null && task.waitCause != WaitCause.armed);
                task.timerIndex = size_t.max;
                atomicStore!(MemoryOrder.rel)(
                    task.state.control.outcomeState, FiberOutcome.pending);
                task.storeControl(controlWordFor(Phase.ready));
                atomicStore!(MemoryOrder.rel)(
                    task.state.control.lastResumeIdentityState, 0UL);
                atomicStore!(MemoryOrder.rel)(
                    task.state.control.resumeCountState, 0UL);
                atomicStore!(MemoryOrder.rel)(
                    task.state.control.migrationCountState, 0UL);
                atomicStore!(MemoryOrder.rel)(
                    task.state.control.cancellationEventEmitted, cast(ubyte) 0);
                atomicStore!(MemoryOrder.rel)(
                    task.state.control.cancellationDispositionState,
                    cast(ubyte) CancellationDisposition.none);
                task.readyLane = lane;
                if (task.fiber.state == Fiber.State.TERM)
                    task.fiber.reset(body);
                else
                    // A task cancelled before first entry still has a HOLD
                    // Fiber. druntime only resets TERM Fibers, so replace this
                    // rare stack rather than ever running the rejected body.
                    task.fiber = stackSize == 0
                        ? new Fiber(body) : new Fiber(body, stackSize);
            }
            synchronized (rootsMutex)
            {
                if (!domainRooted)
                {
                    // The Farm stores task addresses as integer payload words,
                    // so root this GC owner before the first such publication.
                    GC.addRoot(cast(void*) this);
                    domainRooted = true;
                }
                task.rootsIndex = roots.length;
                task.rootedFlag = true;
                roots ~= task;
                // Worst case: admitted, cancellation, terminal, failure.
                // finishTerminal returns the unused part.
                atomicFetchAdd!(MemoryOrder.rel)(
                    control.lifecycleReservationCount,
                    cast(long) lifecycleRecordsPerTask);
                atomicFetchAdd(control.activeCount, 1L);
            }
            emitLifecycle(task, FiberLifecycleKind.admitted);
            handle = task.handle;
            // Publication is inside the admission transaction. Shutdown either
            // precedes this entire generation or observes it in roots.
            task.readyLane.push(task);
        }
        return task;
    }

    /// Spawn and capture the admitted generation in one API operation. Under
    /// `FiberRetirement.serviceThreads` this is the safe form: the task may
    /// be recycled as soon as it terminates.
    TaskHandle spawnHandle(Body)(Body body, size_t stackSize = 0) @trusted
        if (is(Body : void delegate()) || is(Body : void function()))
    {
        return spawnHandleOn(defaultReadyLane, body, stackSize);
    }

    /// `spawnOn` returning the generation handle.
    TaskHandle spawnHandleOn(Body)(FiberReadyLane lane,
        Body body, size_t stackSize = 0)
        if (is(Body : void delegate()) || is(Body : void function()))
    {
        TaskHandle handle;
        cast(void) admit(lane, body, stackSize, handle);
        return handle;
    }

    /// Retire up to `maximum` lifecycle records, then up to `maximum`
    /// terminal tasks, and return the number of tasks recycled. Records go to
    /// `options.onRecord` (or are discarded) in sequence order. Each terminal
    /// task goes to `options.onCompletion` while it is still valid and is
    /// recycled when the handler returns; the task, and any `FiberTask`
    /// reference to it, must not be used afterwards.
    ///
    /// A task is retirable a moment after `terminated` reads true: its worker
    /// publishes the terminal phase, wakes joiners and emits the terminal
    /// record before it pushes the completion. `pendingCompletions` counts
    /// the tasks this call can retire, and `drained` turns true only after
    /// the last completion is pushed.
    ///
    /// Under `FiberRetirement.director` only the Director may call this. One
    /// retirer runs at a time: a concurrent call returns 0 at once. A handler
    /// that throws leaves its record or task, and everything after it, queued
    /// in order for the next call; tasks already handled are recycled.
    /// Handlers run without scheduler locks and may spawn, but must not call
    /// `retire`.
    size_t retire(size_t maximum = size_t.max)
    {
        if (options_.retirement == FiberRetirement.director)
            requireDirector();
        size_t recordsRetired;
        return retireUnchecked(maximum, recordsRetired);
    }

    package size_t retireUnchecked(size_t maximum, out size_t recordsRetired)
    {
        int expected = 0;
        if (!cas!(MemoryOrder.acq, MemoryOrder.raw)(
                &control.retireGate, expected, 1))
            return 0;
        scope (exit) atomicStore!(MemoryOrder.rel)(control.retireGate, 0);
        // Requests for these generations then apply before reuse and report
        // alreadyTerminal rather than a stale handle.
        if (pendingCancellationRequests != 0)
            cast(void) drainCancellationRequestsCounted();
        recordsRetired = retireRecords(maximum);
        return retireCompletions(maximum);
    }

    private size_t retireRecords(size_t maximum)
    {
        auto handler = options_.onRecord;
        FiberLifecycleEvent event;
        size_t n;
        for (; n < maximum && records.front(event); ++n)
        {
            if (handler !is null) handler(event);
            records.popFront();
            releaseRecordBudget(1);
        }
        return n;
    }

    private size_t retireCompletions(size_t maximum)
    {
        enum batchSize = 64;
        auto handler = options_.onCompletion;
        size_t retired;
        while (retired < maximum)
        {
            immutable want = maximum - retired < batchSize
                ? maximum - retired : batchSize;
            FiberTask first, last;
            immutable taken = takeRetirementBatch(want, first, last);
            if (taken == 0) break;
            auto task = first;
            size_t handled;
            try
            {
                for (; handled < taken; ++handled)
                {
                    auto next = cast(FiberTask) atomicLoad!(MemoryOrder.raw)(
                        task.queueNext);
                    if (handler !is null) handler(task);
                    task = next;
                }
            }
            catch (Throwable failure)
            {
                // `task` threw: it and the rest of the batch go back first.
                restoreRetirementBacklog(task, last, taken - handled);
                recycle(first, handled);
                throw failure;
            }
            recycle(first, handled);
            retired += handled;
        }
        return retired;
    }

    // Oldest first: a backlog left by a throwing handler, then new
    // completions. The batch is a chain through queueNext ending in null.
    private size_t takeRetirementBatch(size_t want, out FiberTask first,
        out FiberTask last) nothrow @nogc
    {
        if (retireBacklogFirst is null)
        {
            auto chain = completions.stealChain(want);
            first = chain.first;
            last = chain.last;
            return chain.length;
        }
        first = last = retireBacklogFirst;
        size_t n = 1;
        for (FiberTask next; n < want
            && (next = cast(FiberTask) atomicLoad!(MemoryOrder.raw)(
                last.queueNext)) !is null; ++n)
            last = next;
        retireBacklogFirst = cast(FiberTask) atomicLoad!(MemoryOrder.raw)(
            last.queueNext);
        if (retireBacklogFirst is null) retireBacklogLast = null;
        atomicStore!(MemoryOrder.raw)(last.queueNext, cast(shared(FiberTask)) null);
        atomicFetchSub!(MemoryOrder.rel)(
            control.retireBacklogCount, cast(uint) n);
        return n;
    }

    private void restoreRetirementBacklog(FiberTask first, FiberTask last,
        size_t count) nothrow @nogc
    {
        if (count == 0) return;
        atomicStore!(MemoryOrder.raw)(last.queueNext,
            cast(shared(FiberTask)) retireBacklogFirst);
        if (retireBacklogFirst is null) retireBacklogLast = last;
        retireBacklogFirst = first;
        atomicFetchAdd!(MemoryOrder.rel)(
            control.retireBacklogCount, cast(uint) count);
    }

    // Unroot and pool `count` handled tasks from a queueNext chain. Admission
    // excludes generation reuse while a detached cancellation still applies.
    private void recycle(FiberTask first, size_t count)
    {
        if (count == 0) return;
        synchronized (admissionMutex)
        {
            synchronized (rootsMutex)
            {
                auto task = first;
                foreach (_; 0 .. count)
                {
                    releaseTaskRootLocked(task);
                    task = cast(FiberTask) atomicLoad!(MemoryOrder.raw)(
                        task.queueNext);
                }
            }
            synchronized (poolMutex)
            {
                auto task = first;
                foreach (_; 0 .. count)
                {
                    auto next = cast(FiberTask) atomicLoad!(MemoryOrder.raw)(
                        task.queueNext);
                    atomicStore!(MemoryOrder.raw)(task.queueNext,
                        cast(shared(FiberTask)) null);
                    recycleLocked(task);
                    task = next;
                }
            }
        }
    }

    private void recycleLocked(FiberTask task)
    {
        if (task.domain !is this || !task.terminated)
            antfarm.fatal("ant_fibers: retired a task that is not terminal in this domain");
        if (task.pooledFlag)
            antfarm.fatal("ant_fibers: task retired twice");
        task.closeJoinWaiters();
        while (atomicLoad!(MemoryOrder.acq)(task.state.join.state)
                != FiberTask.joinClosed)
            Thread.yield();
        task.pooledFlag = true;
        task.waitNext = pool.get(task.stackSize, null);
        pool[task.stackSize] = task;
    }

    /// Tasks currently held by the recycling pool.
    @property size_t pooled()
    {
        synchronized (poolMutex)
        {
            size_t n;
            foreach (head; pool.byValue)
                for (auto t = head; t !is null; t = t.waitNext) ++n;
            return n;
        }
    }

    /// Called by a running managed fiber. The wait registration precedes the
    /// yield; the state handshake makes a concurrent signal either publish
    /// after the yield completes or wake an already-parked task exactly once.
    static void await(Signal signal)
    {
        if ((signal & timerSignalBit) != 0)
            throw new Exception("ant_fibers: high-bit signals are reserved for timers");
        parkOn(signal);
    }

    /// Park the current fiber until `signal` is delivered or cancellation.
    package static void parkOn(Signal signal)
    {
        auto task = currentTask;
        assert(task !is null && task.fiber is Fiber.getThis());
        if (task.cancellationRequested)
            throw new FiberCancelled;
        task.waitSignal = signal;
        auto waits = task.domain.waits;
        immutable armed = waits.linkArmed(task); // may allocate a bucket
        if (task.cancellationRequested)
        {
            task.withdrawWait(armed);
            waits.unlink(task);
            throw new FiberCancelled;
        }
        Fiber.yield();
        waits.unlink(task);
        if (task.cancellationRequested)
            throw new FiberCancelled;
    }

    /// Cooperative yield without entering the long-wait container.
    static void yieldReady() @trusted
    {
        auto task = currentTask;
        assert(task !is null && task.fiber is Fiber.getThis());
        if ((task.loadControl() & ctrlCancelMask) != 0)
            throw new FiberCancelled;
        task.addPhase(Phase.running, Phase.ready);
        Fiber.yield();
        if (task.cancellationRequested)
            throw new FiberCancelled;
    }

    /// Suspend the current managed fiber until an absolute monotonic deadline.
    static void sleepUntil(MonoTime deadline) @trusted
    {
        auto task = currentTask;
        assert(task !is null && task.fiber is Fiber.getThis());
        if (task.cancellationRequested)
            throw new FiberCancelled;
        immutable armed = task.armWait();
        if (task.cancellationRequested)
        {
            task.withdrawWait(armed);
            throw new FiberCancelled;
        }
        task.domain.armTimer(task, deadline, armed);
        Fiber.yield();
        task.domain.disarmTimer(task);
        if (task.cancellationRequested)
            throw new FiberCancelled;
    }

    /// Running fiber only, after `armWait`: let the timer claim `armed` at
    /// `deadline`. On failure (heap growth) the wait is withdrawn.
    package void armTimer(FiberTask task, MonoTime deadline, ulong armed)
    {
        immutable seq = atomicFetchAdd(control.timerSequence, 1UL);
        bool earliest;
        try
            earliest = timers.insert(task, deadline.ticks, seq, armed);
        catch (Throwable failure)
        {
            task.withdrawWait(armed);
            throw failure;
        }
        if (earliest)
            task.readyLane.noteTimerArmed();
    }

    /// The waiter, after it resumes from a wait it armed a timer for. A timer
    /// that claimed the wait has already left the heap.
    package void disarmTimer(FiberTask task) nothrow @nogc
    {
        if (task.waitCause != WaitCause.timedOut)
            timers.remove(task);
    }

    /// Suspend the current managed fiber for `duration`.
    static void sleepFor(Duration duration) @trusted
    {
        sleepUntil(MonoTime.currTime + duration);
    }

    /// True when the current managed fiber has a cancellation request pending.
    static bool currentCancellationRequested() nothrow @nogc @trusted
    {
        auto task = currentTask;
        return task !is null && task.cancellationRequested;
    }

    /// Opaque identity of the current OS thread. It deliberately follows the
    /// worker rather than the fiber and is intended for diagnostics/tests.
    static ulong currentWorkerIdentity() nothrow @nogc
    {
        return cast(ulong) cast(void*) Thread.getThis();
    }

    /// Wake all fibers registered on a signal. Returns the number matched.
    size_t signal(Signal signal)
    {
        if ((signal & timerSignalBit) != 0)
            throw new Exception("ant_fibers: high-bit signals are reserved for timers");
        return wakeWaiters(signal);
    }

    /// Deliver generation advances which originated inside `nothrow @nogc`
    /// payload callbacks. Managed threadpool workers call this after payload
    /// consumption; custom pumps must call it as part of their service loop.
    size_t pollGenerationTriggers()
    {
        if (atomicLoad!(MemoryOrder.acq)(deferredTriggerHead) is null)
            return 0;
        auto trigger = cast(FiberGenerationTrigger) atomicExchange!(
            MemoryOrder.acq_rel)(&deferredTriggerHead,
                cast(shared(FiberGenerationTrigger)) null);
        size_t delivered;
        while (trigger !is null)
        {
            auto next = cast(FiberGenerationTrigger) atomicLoad!(
                MemoryOrder.acq)(trigger.queueNext_);
            atomicStore!(MemoryOrder.raw)(trigger.queueNext_,
                cast(shared(FiberGenerationTrigger)) null);
            // Permit a concurrent later generation to enqueue this node
            // before delivering the generation(s) already represented here.
            atomicStore!(MemoryOrder.rel)(trigger.queued_, 0);
            trigger.deliver();
            trigger = next;
            ++delivered;
        }
        return delivered;
    }

    package void enqueueGenerationTrigger(FiberGenerationTrigger trigger)
        nothrow @nogc
    {
        auto observed = atomicLoad!(MemoryOrder.acq)(deferredTriggerHead);
        while (true)
        {
            atomicStore!(MemoryOrder.raw)(trigger.queueNext_, observed);
            if (cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                    &deferredTriggerHead, observed,
                    cast(shared(FiberGenerationTrigger)) trigger))
                break;
            observed = atomicLoad!(MemoryOrder.acq)(deferredTriggerHead);
        }
        // The worker currently dispatching a payload will observe the queue
        // on return. This edge also wakes a responder if delivery originated
        // elsewhere or the worker is about to park.
        foreach (lane; readyLanes)
            lane.noteExternalReady();
    }

    package size_t wakeWaiters(Signal signal)
    {
        size_t matched;
        auto chain = waits.claimAll(signal, matched);
        version (unittest)
            if (wakeAfterTakeHook !is null)
                wakeAfterTakeHook(signal);
        wakeClaimed(chain);
        return matched;
    }

    /// Deliver WAKE to a chain of claimed waiters (WaiterQueue.claimFront).
    /// Read each link before the wake: a woken task may run and wait again.
    package void wakeClaimed(FiberTask chain) nothrow @nogc
    {
        while (chain !is null)
        {
            auto task = chain;
            chain = task.waitNext;
            task.waitNext = null;
            makeWaiterReady(task);
        }
    }

    /// Turn expired timers into ordinary ready fibers. Called by managed lane
    /// workers before consuming/publishing work.
    size_t pollTimers()
    {
        // Every responder calls this on every pump: an empty heap costs one
        // load, with no clock read and no mutex.
        if (timers.earliest == long.max) return 0;
        return pollTimers(MonoTime.currTime);
    }

    /// ditto
    size_t pollTimers(MonoTime now)
    {
        if (timers.earliest > now.ticks) return 0;
        size_t woken;
        FiberTask task;
        ulong armed;
        while (timers.takeExpired(now.ticks, task, armed))
        {
            // A lost claim is a wait some other waker already ended.
            if (!task.claimWait(armed, WaitCause.timedOut)) continue;
            version (unittest)
                if (timerAfterClaimHook !is null)
                    timerAfterClaimHook(task);
            makeWaiterReady(task);
            ++woken;
        }
        return woken;
    }

    bool nextTimerDeadline(out long ticks) nothrow @nogc
    {
        return timers.nextDeadline(ticks);
    }

    /// The calling thread constructed this domain.
    @property bool isDirectorThread() const nothrow @nogc
    {
        return Thread.getThis() is directorThread;
    }

    private void requireDirector()
    {
        if (!isDirectorThread)
            throw new Exception(
                "ant_fibers: Director operation from a non-owner thread");
    }

    /// Queue a remote, generation-paired cancellation request. Any thread may
    /// submit; a worker pump or explicit drainer applies the request.
    CancellationSubmission requestCancel(TaskHandle handle)
    {
        auto task = handle.slot;
        if (task is null || task.domain !is this || handle.generation == 0
            || task.generation != handle.generation)
            return CancellationSubmission.staleHandle;
        synchronized (cancellationRequestMutex)
        {
            cancellationRequests ~= handle;
            // Publish the empty-queue hint after append. The mutex owns the
            // array; acquire readers use the count only to avoid an empty lock.
            atomicStore!(MemoryOrder.rel)(control.cancellationRequestCount,
                cancellationRequests.length);
        }
        // The lane list is fixed at setup. Do not read task.readyLane here:
        // the unlocked generation check can race release/reuse on another lane.
        foreach (lane; readyLanes)
            lane.noteCancellationRequested();
        return CancellationSubmission.queued;
    }

    CancellationSubmission requestCancel(FiberTask task)
    {
        return task is null ? CancellationSubmission.staleHandle
                            : requestCancel(task.handle);
    }

    /// Apply a snapshot of queued requests from any thread. Concurrent drains
    /// serialize; each caller receives only the requests it applied.
    CancellationApplication[] drainCancellationRequests()
    {
        CancellationApplication[] results;
        applyCancellationRequests(&results);
        return results;
    }

    /// Same drain without per-request results; returns how many requests it
    /// applied and allocates nothing. The managed pump and other discarding
    /// callers use this; lifecycle records retain accepted cancels.
    package(ant_fibers) size_t drainCancellationRequestsCounted()
    {
        return applyCancellationRequests(null);
    }

    private size_t applyCancellationRequests(CancellationApplication[]* results)
    {
        // Empty service passes cost one acquire load, no lock or allocation.
        // A racing append publishes before waking the pump; the pool arms its
        // wait before a final service pass, so that race cannot lose a wake.
        if (pendingCancellationRequests == 0) return 0;
        synchronized (admissionMutex)
        {
            // Serialize external CANCEL adds (at most one plus cancelCurrent),
            // generation validation, and application against spawn/release.
            // Never run a fiber under this lock. Wake notifiers are signal-only.
            TaskHandle[] requests;
            synchronized (cancellationRequestMutex)
            {
                requests = cancellationRequests;
                cancellationRequests = null;
                atomicStore!(MemoryOrder.rel)(control.cancellationRequestCount, 0);
            }
            if (results !is null)
                *results = new CancellationApplication[requests.length];
            foreach (i, handle; requests)
            {
                immutable result = applyCancellation(handle, true);
                if (results !is null)
                    (*results)[i] = CancellationApplication(handle, result);
            }
            return requests.length;
        }
    }

    /// Queued requests, excluding a batch currently being applied. Release
    /// holds admissionMutex, so its check also waits for in-flight application.
    @property size_t pendingCancellationRequests() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(control.cancellationRequestCount);
    }

    /// Direct cancellation by the currently executing managed Fiber. The
    /// external applier serializes separately; only this local owner may race it.
    static CancellationResult cancelCurrent()
    {
        auto task = currentTask;
        if (task is null)
            return CancellationResult.staleHandle;
        return task.domain.applyCancellation(task.handle, false);
    }

    /// Director-only synchronous cancellation, also used for shutdown.
    bool directorCancel(TaskHandle handle)
    {
        immutable result = directorCancelDetailed(handle);
        return result != CancellationResult.staleHandle
            && result != CancellationResult.alreadyTerminal;
    }

    bool directorCancel(FiberTask task)
    {
        return task !is null && directorCancel(task.handle);
    }

    CancellationResult directorCancelDetailed(TaskHandle handle)
    {
        requireDirector();
        synchronized (admissionMutex)
            return applyCancellation(handle, true);
    }

    /// Counted fetch_add arbitration shared by the local owner and the
    /// serialized external applier (Director or request drainer).
    /// The old phase returned by the add decides whether this request beat the
    /// terminal cutoff. A late external add is harmless and is not rolled back.
    private CancellationResult applyCancellation(TaskHandle handle,
                                                   bool external)
    {
        auto task = handle.slot;
        immutable requestedGeneration = handle.generation;
        if (task is null || task.domain !is this || requestedGeneration == 0
            || task.generation != requestedGeneration)
            return CancellationResult.staleHandle;

        immutable opening = task.loadControl();
        immutable openingPhase = phaseOf(opening);
        if (openingPhase == Phase.terminating
            || openingPhase == Phase.terminated)
            return CancellationResult.alreadyTerminal;

        // An accepted request from this generation already owns the semantic
        // cancellation. At most a simultaneously racing local/external pair
        // can pass this check and contribute two counted addends.
        if (atomicLoad!(MemoryOrder.acq)(task.state.control.cancelGeneration)
                == requestedGeneration)
            return CancellationResult.alreadyRequested;

        immutable old = task.addCtrl(ctrlCancel);
        immutable ph = phaseOf(old);
        if (ph == Phase.terminating || ph == Phase.terminated)
            return CancellationResult.alreadyTerminal;

        immutable entered = (old & ctrlEnterMask) != 0;
        CancellationResult result;
        if (!entered)
            result = CancellationResult.wonBeforeEntry;
        else if (ph == Phase.waiting)
            result = CancellationResult.requestedWaiting;
        else if (ph == Phase.ready)
            result = CancellationResult.requestedReady;
        else
            result = CancellationResult.requestedRunning;

        acceptCancellation(task, requestedGeneration, result);
        if (external)
        {
            // Pairs with the fence in armWait. The CANCEL add above precedes
            // it, so a wait armed after this load sees the request and
            // withdraws; one armed before is claimed here. The claim is
            // exactly-once against every other waker, whichever container
            // the wait is in, so the cancelled waiter unlinks itself.
            atomicFence!(MemoryOrder.seq)();
            if (task.claimCurrentWait(WaitCause.cancelled))
            {
                makeWaiterReady(task);
                // The destination lane may have parked after the enqueue wake
                // but before this drain. Cancellation service also wakes it
                // under a Director-owned ordinary readiness policy.
                task.readyLane.noteCancellationRequested();
            }
        }
        return result;
    }

    private static void tagCancellation(FiberTask task, ulong generation)
        nothrow @nogc
    {
        // Atomic max without a global counter. Generations are per slot.
        auto observed = atomicLoad!(MemoryOrder.acq)(
            task.state.control.cancelGeneration);
        while (observed < generation)
        {
            if (cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                    &task.state.control.cancelGeneration, observed, generation))
                return;
            observed = atomicLoad!(MemoryOrder.acq)(
                task.state.control.cancelGeneration);
        }
    }

    private CancellationResult acceptCancellation(FiberTask task,
        ulong generation, CancellationResult result) nothrow @nogc
    {
        tagCancellation(task, generation);
        ubyte expected;
        if (cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                &task.state.control.cancellationEventEmitted,
                expected, cast(ubyte) 1))
        {
            atomicStore!(MemoryOrder.rel)(
                task.state.control.cancellationDispositionState,
                cast(ubyte) CancellationDisposition.pending);
            emitLifecycle(task, FiberLifecycleKind.cancellation,
                FiberOutcome.pending, result, null,
                CancellationDisposition.pending);
            atomicStore!(MemoryOrder.rel)(
                task.state.control.cancellationEventEmitted, cast(ubyte) 2);
        }
        return result;
    }

    private void emitLifecycle(FiberTask task, FiberLifecycleKind kind,
        FiberOutcome outcome = FiberOutcome.pending,
        CancellationResult cancellation = CancellationResult.staleHandle,
        Throwable failure = null,
        CancellationDisposition disposition = CancellationDisposition.none)
        nothrow @nogc
    {
        // Without a handler every record would be discarded unread at
        // retirement, so none is emitted: the reservation accounting (and
        // the live-task bound) is unchanged, the ring traffic is not paid.
        if (options_.onRecord is null) return;
        // The slot was reserved at admission; emission cannot fail.
        records.emit(kind, task.handle, outcome, cancellation, disposition,
            failure);
    }

    private void releaseRecordBudget(uint count) nothrow @nogc
    {
        if (count == 0) return;
        immutable previous = atomicFetchSub!(MemoryOrder.acq_rel)(
            control.lifecycleReservationCount, cast(long) count);
        assert(previous >= count);
    }

    /// Reject future spawns. With cancellation, request cancellation for all
    /// active tasks and wake parked ones so fiber cleanup scopes can run.
    void beginShutdown(bool cancelActive = false)
    {
        requireDirector();
        cast(void) drainCancellationRequestsCounted();
        synchronized (admissionMutex)
            atomicStore!(MemoryOrder.rel)(control.accepting, 0);
        if (!cancelActive) return;
        FiberTask[] snapshot;
        synchronized (rootsMutex) snapshot = roots.dup;
        foreach (task; snapshot) directorCancel(task);
    }

    @property bool drained() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(control.activeCount) == 0;
    }

    @property long active() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(control.activeCount);
    }

    /// `FiberReadyLane.serve` on a one-lane domain's lane.
    FiberServiceResult serve(ref Token token,
        FiberServicePass pass = FiberServicePass.init)
    {
        if (defaultReadyLane is null)
            throw new Exception("ant_fibers: domain has no ready lane");
        return defaultReadyLane.serve(token, pass);
    }

    /// Compatibility flush for a one-lane domain. Multi-lane embeddings flush
    /// each selected `FiberReadyLane` with a token registered on its Farm.
    size_t flush(ref Token token, size_t maximum = 32, uint avgCost = flushAvgCost)
    {
        if (defaultReadyLane is null)
            throw new Exception("ant_fibers: domain has no ready lane");
        return defaultReadyLane.flush(token, maximum, avgCost);
    }

    /// Armed waits not yet claimed by a wake, timeout or cancellation.
    @property size_t waiting() const nothrow @nogc
    {
        immutable n = atomicLoad!(MemoryOrder.acq)(control.waitingCount);
        return n < 0 ? 0 : cast(size_t) n;
    }

    @property size_t ready() nothrow @nogc
    {
        size_t total;
        foreach (lane; readyLanes) total += lane.ready;
        return total;
    }

    private void releaseTaskRootLocked(FiberTask task)
    {
        assert(task.rootedFlag && roots.length != 0);
        immutable i = task.rootsIndex;
        auto moved = roots[$ - 1];
        roots[i] = moved;
        moved.rootsIndex = i;
        // Clear the vacated slot (the GC scans the whole block), then keep
        // the block: no other slice aliases roots (shutdown copies it), and
        // without assumeSafeAppend the next spawn's append would copy the
        // entire array into a new block.
        roots[$ - 1] = null;
        roots.length = roots.length - 1;
        roots.assumeSafeAppend();
        task.rootedFlag = false;
        if (roots.length == 0 && domainRooted)
        {
            GC.removeRoot(cast(void*) this);
            domainRooted = false;
        }
    }

    private void resume(FiberTask task) nothrow @nogc
    {
        auto word = task.loadControl();
        auto ph = phaseOf(word);
        if (ph == Phase.terminating || ph == Phase.terminated)
            return;

        if ((word & ctrlEnterMask) == 0)
        {
            immutable old = task.addCtrl(ctrlEnter);
            if ((old & ctrlCancelMask) != 0 && (old & ctrlEnterMask) == 0)
            {
                task.addPhase(Phase.ready, Phase.terminating);
                finishTerminal(task, null, true, true);
                return;
            }
            ph = Phase.ready;
        }

        if (ph != Phase.ready)
            return;
        task.addPhase(Phase.ready, Phase.running);

        immutable identity = currentWorkerIdentity();
        immutable previous = atomicExchange!(MemoryOrder.acq_rel)(
            &task.state.control.lastResumeIdentityState, identity);
        if (previous != 0 && previous != identity)
            atomicFetchAdd!(MemoryOrder.rel)(
                task.state.control.migrationCountState, 1UL);
        atomicFetchAdd!(MemoryOrder.rel)(
            task.state.control.resumeCountState, 1UL);
        currentTask = task;
        scope (exit) currentTask = null;
        version (TSan)
            auto failure = task.callWithTsan();
        else
            auto failure = task.fiber.call!(Fiber.Rethrow.no)();

        word = task.loadControl();
        ph = phaseOf(word);
        if (task.fiber.state == Fiber.State.TERM)
        {
            assert(ph == Phase.running);
            immutable terminalOld = task.addPhase(
                Phase.running, Phase.terminating);
            finishTerminal(task, failure,
                (terminalOld & ctrlCancelMask) != 0);
            return;
        }
        if (ph == Phase.ready)
        {
            task.readyLane.push(task);
        }
        else if (ph == Phase.waiting)
        {
            immutable old = task.addCtrl(ctrlPark);
            if (ctrlField(old, ctrlWake) != 0)
                publishParkedWaiter(task);
        }
        else if (ph == Phase.running)
        {
            // HOLD without a scheduler suspend (raw Fiber.yield). Fail rather
            // than drop the only activation.
            immutable terminalOld = task.addPhase(
                Phase.running, Phase.terminating);
            finishTerminal(task, rawYieldFailure,
                (terminalOld & ctrlCancelMask) != 0);
        }
    }

    private void finishTerminal(FiberTask task, Throwable failure,
                                bool cancellationWon, bool preEntry = false)
        nothrow @nogc
    {
        // Also discard suspended shadow frames after a rejected raw yield.
        // Recycled tasks start with a fresh context, including pre-entry cancel.
        version (TSan) task.clearTsanContext();
        // CANCEL can become visible before acceptCancellation has published
        // even its pending disposition. Wait for the entire cancellation
        // record, not merely an in-progress publisher, so it cannot overwrite
        // the terminal disposition after this function.
        if (cancellationWon)
            while (atomicLoad!(MemoryOrder.acq)(
                    task.state.control.cancellationEventEmitted) != 2)
                Thread.yield();
        atomicStore!(MemoryOrder.rel)(task.failure,
            cast(shared(Throwable)) failure);
        FiberOutcome outcome;
        if (failure !is null && cast(FiberCancelled) failure is null)
            outcome = FiberOutcome.failed;
        else if (cancellationWon || failure !is null)
            outcome = FiberOutcome.cancelled;
        else
            outcome = FiberOutcome.completed;
        CancellationDisposition disposition;
        immutable requested = cancellationWon
            || cast(FiberCancelled) failure !is null;
        if (requested)
        {
            if (failure !is null && cast(FiberCancelled) failure is null)
                disposition = CancellationDisposition.cleanupFailed;
            else if (preEntry || cast(FiberCancelled) failure !is null)
                disposition = CancellationDisposition.acknowledged;
            else
                disposition = CancellationDisposition.resultAbrogated;
        }
        atomicStore!(MemoryOrder.rel)(
            task.state.control.cancellationDispositionState,
            cast(ubyte) disposition);
        atomicStore!(MemoryOrder.rel)(
            task.state.control.outcomeState, outcome);
        task.addPhase(Phase.terminating, Phase.terminated);
        task.state.join.terminalEvent.setIfInitialized();
        wakeManagedJoiners(task);
        if (cast(Error) failure !is null)
        {
            atomicStore!(MemoryOrder.rel)(fatalFailure,
                cast(shared(Throwable)) failure);
            atomicStore!(MemoryOrder.rel)(control.accepting, 0);
            atomicStore!(MemoryOrder.rel)(control.fatalState, 1);
        }
        emitLifecycle(task, FiberLifecycleKind.terminal, outcome,
            CancellationResult.staleHandle, null, disposition);
        if (outcome == FiberOutcome.failed)
            emitLifecycle(task, FiberLifecycleKind.failure, outcome,
                CancellationResult.staleHandle, failure, disposition);
        // Return the unused part of the admission reservation: the task holds
        // no record slot from here on, so recycling never waits on records.
        uint emitted;
        if (options_.onRecord !is null)
        {
            emitted = 2; // admitted + terminal
            if (atomicLoad!(MemoryOrder.acq)(
                    task.state.control.cancellationEventEmitted) == 2)
                ++emitted;
            if (outcome == FiberOutcome.failed) ++emitted;
            assert(emitted <= lifecycleRecordsPerTask);
        }
        releaseRecordBudget(lifecycleRecordsPerTask - emitted);
        // Publish completion after its terminal record and before dropping
        // activeCount, so an observer of drained can retire every task.
        completions.push(task);
        atomicFetchSub(control.activeCount, 1L);
    }

    private void wakeManagedJoiners(FiberTask target) nothrow @nogc
    {
        target.lockManagedJoinList();
        auto word = atomicLoad!(MemoryOrder.raw)(
            target.state.managedJoin.headWord);
        atomicStore!(MemoryOrder.raw)(target.state.managedJoin.headWord,
            size_t.init);
        atomicStore!(MemoryOrder.rel)(target.state.managedJoin.waiterCount, 0u);
        // Unlink and claim every joiner before dropping the list lock. A
        // joiner a timer or cancellation already claimed loses here and, on
        // resume, finds itself unlinked. Winners are rechained through
        // nextWord; each stays suspended until its WAKE below.
        size_t winners;
        size_t winnersTail;
        while (word != 0)
        {
            auto waiter = cast(FiberTask) cast(void*) word;
            word = atomicLoad!(MemoryOrder.raw)(
                waiter.state.managedJoin.nextWord);
            FiberTask.clearManagedJoinMembership(waiter);
            if (!waiter.claimCurrentWait(WaitCause.signalled)) continue;
            if (winnersTail != 0)
                atomicStore!(MemoryOrder.raw)((cast(FiberTask) cast(void*)
                    winnersTail).state.managedJoin.nextWord,
                    cast(size_t) cast(void*) waiter);
            else
                winners = cast(size_t) cast(void*) waiter;
            winnersTail = cast(size_t) cast(void*) waiter;
        }
        target.unlockManagedJoinList();

        while (winners != 0)
        {
            auto waiter = cast(FiberTask) cast(void*) winners;
            winners = atomicLoad!(MemoryOrder.raw)(
                waiter.state.managedJoin.nextWord);
            atomicStore!(MemoryOrder.raw)(waiter.state.managedJoin.nextWord,
                size_t.init);
            waiter.domain.makeWaiterReady(waiter);
        }
    }

    private void makeWaiterReady(FiberTask task) nothrow @nogc
    {
        immutable old = task.addCtrl(ctrlWake);
        if (ctrlField(old, ctrlPark) != 0)
            publishParkedWaiter(task);
    }

    /// Unique publisher for the PARK/WAKE handshake. Both addends have already
    /// been raised; this side owns the ready publication.
    private void publishParkedWaiter(FiberTask task) nothrow @nogc
    {
        task.addPhase(Phase.waiting, Phase.ready);
        task.subParkWake();
        task.readyLane.push(task);
        task.readyLane.noteExternalReady();
    }
}

/// Subscribe a unique ConsumerView and keep the failure check in optimized
/// builds. The caller must unsubscribe the same instance.
long subscribeOrThrow(ref ConsumerView consumer, AntFarm* farm)
{
    // subscribe retries a moving frontier itself; capacity and misuse are not transient.
    immutable subscription = consumer.subscribe(farm);
    if (subscription == SUBSCRIBE_FULL)
        throw new Exception("ant_fibers: Farm already has MAX_CONSUMERS_LIMIT subscribers");
    if (subscription < 0)
        throw new Exception("ant_fibers: invalid consumer subscription (null Farm or view already subscribed)");
    return subscription;
}

/// Drive a one-lane domain on the calling thread until every admitted task is
/// terminal, retiring as it goes when this thread may (the Director, or any
/// thread under `serviceThreads`), and once more at the end. Inspect results
/// through `options.onCompletion`, `options.onRecord` or a `TaskHandle`, not
/// a `FiberTask` reference kept across the drain. `consumer` is passed by
/// reference because a ConsumerView is a unique cursor and must never be
/// copied.
void drainUntilEmpty(FiberDomain domain, ref Token token,
                     ref ConsumerView consumer, size_t flushBatch = 32,
                     uint avgCost = flushAvgCost)
{
    if (domain is null)
        throw new Exception("ant_fibers: cannot drain a null domain");
    auto pass = FiberServicePass(true, false, flushBatch, avgCost);
    while (!domain.drained)
    {
        immutable progress = domain.serve(token, pass).progress;
        if (!consumer.consumeNext() && !progress)
            Thread.yield();
    }
    if (domain.options.retirement == FiberRetirement.serviceThreads
        || domain.isDirectorThread)
    {
        size_t recordsRetired;
        cast(void) domain.retireUnchecked(size_t.max, recordsRetired);
    }
}

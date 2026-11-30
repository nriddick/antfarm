/++
 + Scheduler-aware synchronization primitives: `FiberEvent`,
 + `FiberGenerationTrigger`, and `FiberSemaphore`.
 +/
module ant_fibers.sync;

import antfarm : fatal;
import ant_fibers.queues : WaiterQueue;
import ant_fibers.scheduler : FiberDomain;
import ant_fibers.task : FiberTask;
import ant_fibers.types;
import core.atomic;
import core.sync.mutex : Mutex;
import core.thread : Fiber;
import core.time : Duration, MonoTime;

version (unittest)
{
    // TLS scheduling seams; absent from production and from object layouts.
    package void delegate(FiberEvent) eventAfterRegisterHook;
    package void delegate(FiberSemaphore) semaphoreAfterRegisterHook;
}

/// The waiter queue of a FiberEvent or FiberSemaphore: a FIFO under its own
/// mutex, so waits need no signal key, bucket or map allocation.
private struct UnitWaiters
{
    Mutex lock;
    WaiterQueue queue;

    void initialize() { lock = new Mutex; }

    void link(FiberTask task, Object owner) nothrow @nogc
    {
        lock.lock_nothrow();
        queue.pushBack(task, owner);
        lock.unlock_nothrow();
    }

    void unlink(FiberTask task, Object owner) nothrow @nogc
    {
        lock.lock_nothrow();
        if (task.waitOwner is owner) queue.unlink(task);
        lock.unlock_nothrow();
    }

    /// Wake up to `limit` waiters, oldest first, skipping any whose wait
    /// another waker already ended.
    void wake(FiberDomain domain, size_t limit) nothrow @nogc
    {
        size_t claimed;
        lock.lock_nothrow();
        auto chain = queue.claimFront(limit, claimed);
        lock.unlock_nothrow();
        domain.wakeClaimed(chain);
    }
}

/// Shared wait of FiberEvent and FiberSemaphore. `Owner` supplies tryTake
/// (consume one unit), refund (return a unit taken by a cancelled wait),
/// passOn (wake another waiter if units remain) and its waiter queue.
///
/// Each wake goes to one claimed waiter, so a woken waiter that leaves
/// without a unit (cancelled, or its timer arm failed) passes the wake on.
/// Returns false only for a timed wait whose deadline passed with no unit
/// taken.
private bool waitForUnit(Owner)(Owner owner, string misuse, bool timed,
    MonoTime deadline)
{
    auto task = FiberDomain.currentTask;
    auto domain = owner.domain;
    if (task is null || task.domain !is domain)
        throw new Exception(misuse);
    while (true)
    {
        if (owner.tryTake()) return true;
        if (task.cancellationRequested)
            throw new FiberCancelled;
        if (timed && MonoTime.currTime >= deadline)
            return false;
        immutable armed = task.armWait();
        if (task.cancellationRequested)
        {
            task.withdrawWait(armed);
            throw new FiberCancelled;
        }
        owner.waiters.link(task, owner);
        owner.afterRegister();
        if (owner.tryTake())
        {
            // A waker that claimed this wait first spent one wake, and this
            // waiter took one unit: nothing is owed onward. Every unit's wake
            // went to a waiter linked when it arrived, and a waiter that
            // linked later rechecks the units itself.
            task.withdrawWait(armed);
            owner.waiters.unlink(task, owner);
            if (task.cancellationRequested)
            {
                // Return the unit with release publication; the refund wakes
                // a waiter that parked meanwhile.
                owner.refund();
                throw new FiberCancelled;
            }
            return true;
        }
        if (timed)
        {
            try
                domain.armTimer(task, deadline, armed);
            catch (Throwable failure)
            {
                // armTimer withdrew the wait, consuming any wake that beat it.
                owner.waiters.unlink(task, owner);
                if (task.waitCause == WaitCause.signalled) owner.passOn();
                throw failure;
            }
        }
        Fiber.yield();
        owner.waiters.unlink(task, owner);
        if (timed) domain.disarmTimer(task);
        immutable cause = task.waitCause;
        if (task.cancellationRequested)
        {
            if (cause == WaitCause.signalled) owner.passOn();
            throw new FiberCancelled;
        }
        // A wake that lost to this timeout went to another waiter, or left
        // its unit for this last attempt.
        if (cause == WaitCause.timedOut)
            return owner.tryTake();
    }
}

/// Scheduler-aware event. `wait` parks a managed fiber; `set`/`reset` may run
/// on any thread. Auto-reset consumes the posted state for one waiter and
/// wakes one waiter per `set`. Manual-reset stays posted until `reset` and
/// wakes every waiter.
final class FiberEvent
{
    private FiberDomain domain;
    private FiberEventMode mode;
    private shared int posted;
    private UnitWaiters waiters;

    this(FiberDomain domain, FiberEventMode mode = FiberEventMode.autoReset) @trusted
    {
        if (domain is null)
            throw new Exception("ant_fibers: FiberEvent requires a domain");
        this.domain = domain;
        this.mode = mode;
        waiters.initialize();
    }

    /// True while posted.
    @property bool isSet() const nothrow @nogc @safe
    {
        return atomicLoad!(MemoryOrder.acq)(posted) != 0;
    }

    /// Post from any thread: wake one waiter (auto-reset) or all of them.
    void set() nothrow @nogc @trusted
    {
        atomicStore!(MemoryOrder.rel)(posted, 1);
        waiters.wake(domain,
            mode == FiberEventMode.manualReset ? size_t.max : 1);
    }

    /// Clear the posted state.
    void reset() nothrow @nogc @safe
    {
        atomicStore!(MemoryOrder.rel)(posted, 0);
    }

    /// Park the current managed fiber until this event is posted.
    void wait() @trusted
    {
        cast(void) waitForUnit(this, misuse, false, MonoTime.init);
    }

    /// Park until posted or `timeout` elapses; false on timeout.
    bool wait(Duration timeout) @trusted
    {
        return waitUntil(MonoTime.currTime + timeout);
    }

    /// Park until posted or `deadline`; false if the deadline passed first.
    bool waitUntil(MonoTime deadline) @trusted
    {
        return waitForUnit(this, misuse, true, deadline);
    }

    private enum misuse =
        "ant_fibers: FiberEvent.wait requires a managed fiber of this domain";

    private bool tryTake() nothrow @nogc
    {
        if (mode == FiberEventMode.manualReset)
            return atomicLoad!(MemoryOrder.acq)(posted) != 0;
        int expected = 1;
        return cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(&posted, expected, 0);
    }

    // A manual-reset wait consumes nothing. An auto-reset refund may coalesce
    // with another set or follow a concurrent reset.
    private void refund() nothrow @nogc
    {
        if (mode == FiberEventMode.autoReset) set();
    }

    private void passOn() nothrow @nogc
    {
        if (mode == FiberEventMode.autoReset && isSet)
            waiters.wake(domain, 1);
    }

    private void afterRegister()
    {
        version (unittest)
            if (eventAfterRegisterHook !is null)
                eventAfterRegisterHook(this);
    }
}

/// Single-consumer, monotonically counted trigger for completions originating
/// in an allocation-free payload callback. `advance` only performs atomics and
/// enqueues this preallocated node. A scheduler pump later converts that edge
/// into an ordinary FiberEvent wake outside the payload callback.
///
/// Calls to `waitNext` must be serialized by one managed Fiber. Advances may
/// precede waits and may coalesce in the deferred queue without being lost.
final class FiberGenerationTrigger
{
    private FiberDomain domain_;
    private FiberEvent event_;
    private shared ulong completed_;
    private ulong awaited_;
    package shared int queued_;
    package shared(FiberGenerationTrigger) queueNext_;

    this(FiberDomain domain) @trusted
    {
        if (domain is null)
            throw new Exception(
                "ant_fibers: generation trigger requires a domain");
        domain_ = domain;
        event_ = new FiberEvent(domain, FiberEventMode.autoReset);
    }

    /// Completions recorded so far.
    @property ulong completed() const nothrow @nogc @safe
    {
        return atomicLoad!(MemoryOrder.acq)(completed_);
    }

    /// Record one completion from any thread or payload callback.
    void advance() nothrow @nogc @trusted
    {
        immutable before = atomicFetchAdd!(MemoryOrder.acq_rel)(completed_, 1UL);
        if (before == ulong.max)
            fatal("ant_fibers: generation trigger counter wrapped");
        if (atomicExchange!(MemoryOrder.acq_rel)(&queued_, 1) == 0)
            domain_.enqueueGenerationTrigger(this);
    }

    /// Wait for exactly the next generation assigned to this consumer.
    void waitNext() @trusted
    {
        auto task = FiberDomain.currentTask;
        if (task is null || task.domain !is domain_)
            throw new Exception(
                "ant_fibers: generation trigger requires a managed fiber of this domain");
        immutable target = awaited_ + 1;
        if (target == 0)
            throw new Exception(
                "ant_fibers: generation trigger waiter wrapped");
        while (completed < target)
            event_.wait();
        awaited_ = target;
    }

    package void deliver()
    {
        event_.set();
    }
}

/// Counting semaphore. `wait` parks a managed fiber when the count is zero;
/// `post` may run on any thread and wakes one waiter per permit.
final class FiberSemaphore
{
    private FiberDomain domain;
    private shared long permits;
    private UnitWaiters waiters;

    this(FiberDomain domain, long initial = 0) @trusted
    {
        if (domain is null)
            throw new Exception("ant_fibers: FiberSemaphore requires a domain");
        if (initial < 0)
            throw new Exception("ant_fibers: semaphore count must be >= 0");
        this.domain = domain;
        waiters.initialize();
        atomicStore!(MemoryOrder.raw)(permits, initial);
    }

    /// Permits available now.
    @property long available() const nothrow @nogc @safe
    {
        immutable n = atomicLoad!(MemoryOrder.acq)(permits);
        return n < 0 ? 0 : n;
    }

    /// Add `count` permits from any thread, waking one waiter per permit.
    void post(long count = 1) nothrow @nogc @trusted
    {
        if (count <= 0) return;
        atomicFetchAdd!(MemoryOrder.rel)(permits, count);
        waiters.wake(domain, cast(size_t) count);
    }

    /// Park the current managed fiber until a permit is available, and take it.
    void wait() @trusted
    {
        cast(void) waitForUnit(this, misuse, false, MonoTime.init);
    }

    /// Wait for a permit or until `timeout` elapses; false on timeout.
    bool wait(Duration timeout) @trusted
    {
        return waitUntil(MonoTime.currTime + timeout);
    }

    /// Wait for a permit until `deadline`; false if it passed first.
    bool waitUntil(MonoTime deadline) @trusted
    {
        return waitForUnit(this, misuse, true, deadline);
    }

    private enum misuse =
        "ant_fibers: FiberSemaphore.wait requires a managed fiber of this domain";

    private bool tryTake() nothrow @nogc
    {
        auto observed = atomicLoad!(MemoryOrder.acq)(permits);
        while (observed > 0)
        {
            if (cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                    &permits, observed, observed - 1))
                return true;
            observed = atomicLoad!(MemoryOrder.acq)(permits);
        }
        return false;
    }

    private void refund() nothrow @nogc { post(); }

    private void passOn() nothrow @nogc
    {
        if (available > 0) waiters.wake(domain, 1);
    }

    private void afterRegister()
    {
        version (unittest)
            if (semaphoreAfterRegisterHook !is null)
                semaphoreAfterRegisterHook(this);
    }
}

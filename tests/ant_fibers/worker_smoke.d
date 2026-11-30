module worker_smoke;

import ant_fibers;
import antfarm;
import core.atomic;
import core.memory : GC;
import core.stdc.stdio : printf;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs;
import std.string : toStringz;
import test_rig : RetireLog, Rig;
import threadpool.bins : home;
import threadpool.groups : GroupHost, GroupHostOptions, GroupSlot;
import threadpool.host : HostGroups;

version (TSan)
    private extern(C) void* __tsan_get_current_fiber() nothrow @nogc;

private final class MigrationBox
{
    int value;
    this(int value) { this.value = value; }
}

/// Consume the next single-activation table from a fresh OS thread. Publishing
/// one resume per table and using a new sole consumer for every step makes
/// migration deterministic rather than relying on the threadpool race to
/// happen to choose another worker.
private void consumeOnFreshThread(AntFarm* farm, FiberTask task,
                                  ulong expectedResumes,
                                  ref Thread[] retainedThreads)
{
    Throwable failure;
    auto thread = new Thread({
        try
        {
            version (TSan) auto nativeContext = __tsan_get_current_fiber();
            ConsumerView view;
            subscribeOrThrow(view, farm);
            scope (exit) view.unsubscribe();
            foreach (_; 0 .. 100_000)
            {
                view.consumeNext();
                version (TSan) assert(__tsan_get_current_fiber() == nativeContext);
                if (task.resumeCount >= expectedResumes) return;
                Thread.yield();
            }
            assert(false, "fresh consumer did not resume the fiber");
        }
        catch (Throwable t)
            failure = t;
    });
    // currentWorkerIdentity() is the druntime Thread object's address. Keep
    // completed wrappers alive so the GC cannot recycle an address and make
    // two deliberately distinct workers look identical under optimization.
    retainedThreads ~= thread;
    thread.start();
    thread.join();
    if (failure !is null) throw failure;
}

void migrationSmoke()
{
    Rig rig;
    rig.openLogged(subscribe: false);
    scope (exit) rig.close();
    auto domain = rig.domain;

    ulong[5] identities;
    Thread[] retainedThreads;
    int preservedValue;
    auto task = domain.spawn({
        // `box` is deliberately not stored outside the fiber: across each
        // suspension its only root is on the suspended stack.
        auto box = new MigrationBox(41);
        version (TSan) auto taskContext = __tsan_get_current_fiber();
        identities[0] = FiberDomain.currentWorkerIdentity();
        FiberDomain.yieldReady();
        version (TSan) assert(__tsan_get_current_fiber() == taskContext);
        assert(box.value++ == 41);
        identities[1] = FiberDomain.currentWorkerIdentity();
        FiberDomain.await(77);
        version (TSan) assert(__tsan_get_current_fiber() == taskContext);
        assert(box.value++ == 42);
        identities[2] = FiberDomain.currentWorkerIdentity();
        FiberDomain.sleepFor(msecs(2));
        version (TSan) assert(__tsan_get_current_fiber() == taskContext);
        assert(box.value++ == 43);
        identities[3] = FiberDomain.currentWorkerIdentity();
        scope (exit)
        {
            version (TSan) assert(__tsan_get_current_fiber() == taskContext);
            preservedValue = box.value;
            identities[4] = FiberDomain.currentWorkerIdentity();
        }
        FiberDomain.await(88); // cancellation wakes and unwinds this wait
    });

    assert(domain.flush(rig.token) == 1);
    consumeOnFreshThread(rig.farm, task, 1, retainedThreads);
    GC.collect();

    assert(domain.flush(rig.token) == 1);
    consumeOnFreshThread(rig.farm, task, 2, retainedThreads);
    GC.collect();

    assert(domain.signal(77) == 1);
    assert(domain.flush(rig.token) == 1);
    consumeOnFreshThread(rig.farm, task, 3, retainedThreads);
    GC.collect();

    Thread.sleep(msecs(4));
    assert(domain.pollTimers() == 1);
    assert(domain.flush(rig.token) == 1);
    consumeOnFreshThread(rig.farm, task, 4, retainedThreads);

    assert(domain.directorCancel(task));
    assert(domain.flush(rig.token) == 1);
    consumeOnFreshThread(rig.farm, task, 5, retainedThreads);

    assert(task.outcome == FiberOutcome.cancelled);
    assert(task.resumeCount == 5 && task.migrationCount == 4);
    assert(preservedValue == 44);
    foreach (i; 0 .. identities.length)
    {
        assert(identities[i] != 0);
        if (i != 0) assert(identities[i] != identities[i - 1]);
    }
    auto completed = rig.log.retire(domain);
    assert(completed.length == 1 && completed[0].task is task);

    // An exception retained by druntime must cross back from a migrated
    // fiber without escaping the @nogc/nothrow Ant Farm callback. `failed`
    // reuses the storage `task` was retired to.
    auto failed = domain.spawn({
        FiberDomain.yieldReady();
        throw new Exception("failure after migration");
    });
    assert(domain.flush(rig.token) == 1);
    consumeOnFreshThread(rig.farm, failed, 1, retainedThreads);
    assert(domain.flush(rig.token) == 1);
    consumeOnFreshThread(rig.farm, failed, 2, retainedThreads);
    assert(failed.migrationCount == 1);
    assert(failed.outcome == FiberOutcome.failed);
    assert(failed.exception !is null
        && failed.exception.msg == "failure after migration");
    completed = rig.log.retire(domain);
    assert(completed.length == 1 && completed[0].task is failed);
}

/// `GroupHostOptions` for the Fiber pool tests: every group, one Farm per
/// group when there are several, and workers that park until woken so only
/// the lanes' wakes and the earliest timer deadline can end a park.
private GroupHostOptions fiberHostOptions()
{
    GroupHostOptions o;
    o.groups = HostGroups.all();
    o.farmPerGroup = GroupHost.resolve(o).groups.length > 1;
    o.idleTimeout = Duration.max;
    o.farm.ringMiB = 2;
    return o;
}

/// True after printing SKIP when the default resolution starts no pool worker.
private bool skipWithoutPoolWorkers(string test)
{
    GroupHostOptions probe;
    probe.groups = HostGroups.all();
    if (GroupHost.resolve(probe).workers.length != 0) return false;
    printf("SKIP %s: no pool workers\n", test.toStringz);
    return true;
}

private void waitTerminated(FiberTask task)
{
    foreach (_; 0 .. 400)
    {
        if (task.terminated) return;
        Thread.sleep(msecs(5));
    }
}

// A worker publishes a task's terminal phase, wakes its joiners and emits its
// terminal record before it pushes the completion, its last touch of the
// task. So `terminated` can be observed about a microsecond before the task
// is retirable: wait for the completion (or for `drained`, which drops after
// the push) before counting or retiring under `director` retirement.
private void waitCompletions(FiberDomain domain, size_t count)
{
    foreach (_; 0 .. 2_000)
    {
        if (domain.pendingCompletions >= count) return;
        Thread.sleep(msecs(1));
    }
}

private void waitDrained(FiberDomain domain)
{
    foreach (_; 0 .. 2_000)
    {
        if (domain.drained) return;
        Thread.sleep(msecs(1));
    }
}

// Fibers on a GroupHost through `FiberGroups`: activations run on the workers
// consuming the target group's Farm; an await is released by a Director
// signal; a timer wakes a parked worker (no idle timeout) and fires on time; a
// fiber joins one spawned on another group's lane; a failing fiber records its
// exception without failing its worker; under `director` retirement the
// workers leave every terminal task for the Director; and `beginShutdown(true)`
// unwinds a parked waiter through the workers' service passes.
void threadpoolSmoke()
{
    if (skipWithoutPoolWorkers("threadpool smoke")) return;
    auto log = new RetireLog;
    auto domain = new FiberDomain(log.options);
    auto fibers = new FiberGroups(domain);
    auto o = fiberHostOptions();
    o.attachments = [fibers.attachment];
    auto host = new GroupHost(o);
    scope (exit) host.close();
    assert(host.managedLane && host.workers != 0);
    assert(fibers.host is host && fibers.domain is domain);
    assert(fibers.lanes.length == host.farms.length);
    assert(domain.laneCount == host.farms.length);
    foreach (llc; host.groups)
    {
        auto lane = fibers.laneOf(llc);
        assert(lane !is null);
        // One Farm per group maps each group to its own lane; one shared Farm
        // maps every group to the home group's lane.
        assert(lane.llc == (host.farms.length > 1 ? llc : host.groups[0]));
    }
    immutable ushort groupA = host.groups[0];
    immutable ushort groupB = host.groups[$ - 1];

    // A spawn on a group's lane runs on a worker whose home Farm is that
    // group's Farm.
    shared int ran;
    shared bool homeFarmMatched;
    auto onA = fibers.spawnOn(groupA, {
        auto slot = home!GroupSlot();
        atomicStore(homeFarmMatched, slot !is null && slot.farm is host.farmOf(groupA));
        atomicFetchAdd(ran, 1);
    });
    waitTerminated(onA);
    assert(onA.terminated && atomicLoad(ran) == 1);
    assert(atomicLoad(homeFarmMatched), "a fiber ran on a worker of another Farm");
    assert(onA.outcome == FiberOutcome.completed);
    // Under `director` retirement workers never retire: the terminal task is
    // still valid and waits for the Director. The terminal phase is published
    // just before the completion is pushed, so wait for the push.
    // (`retirementPending` is no signal: the admitted record set it at spawn.)
    waitCompletions(domain, 1);
    assert(domain.pendingCompletions == 1 && domain.retirementPending);
    auto retired = log.retire(domain);
    assert(retired.length == 1 && retired[0].task is onA);

    // A parked waiter released by the Director's signal through the lane wake.
    shared int signalled;
    auto waiter = fibers.spawnOn(groupB, {
        FiberDomain.await(0xD04A);
        atomicFetchAdd(signalled, 1);
    });
    foreach (_; 0 .. 2_000)
    {
        if (domain.waiting == 1) break;
        Thread.sleep(msecs(1));
    }
    assert(domain.waiting == 1 && !waiter.terminated);
    Thread.sleep(msecs(10)); // let the workers park without a deadline
    assert(domain.signal(0xD04A) == 1);
    waitTerminated(waiter);
    waitCompletions(domain, 1);
    assert(waiter.terminated && atomicLoad(signalled) == 1);
    retired = log.retire(domain);
    assert(retired.length == 1 && retired[0].task is waiter);

    // A timer armed on a worker: the lane wakes a worker to adopt the
    // deadline, and the pool parks until it.
    MonoTime timerStart;
    MonoTime timerEnd;
    auto timed = fibers.spawnOn(groupB, {
        timerStart = MonoTime.currTime;
        FiberDomain.sleepFor(msecs(30));
        timerEnd = MonoTime.currTime;
    });
    waitTerminated(timed);
    waitCompletions(domain, 1);
    assert(timed.terminated && timed.outcome == FiberOutcome.completed);
    assert(timerEnd - timerStart >= msecs(20));
    retired = log.retire(domain);
    assert(retired.length == 1 && retired[0].task is timed);

    // A join across lanes: the target sleeps on group A, the joiner on group
    // B is readied by the target's completion.
    FiberJoinResult joined;
    auto sleeper = fibers.spawnHandleOn(groupA, { FiberDomain.sleepFor(msecs(20)); });
    auto joiner = fibers.spawnOn(groupB, { joined = sleeper.joinFiber(); });
    waitTerminated(joiner);
    assert(joiner.terminated && joined.status == FiberJoinStatus.completed
        && joined.task == sleeper);
    waitDrained(domain);
    assert(domain.drained);
    retired = log.retire(domain);
    assert(retired.length == 2);

    // A failing fiber: its exception is retained on the task; the worker
    // continues (no worker failure), so later work still runs.
    shared int enteredFailure;
    auto failed = fibers.spawn({
        atomicFetchAdd(enteredFailure, 1);
        throw new Exception("fiber failure");
    });
    waitTerminated(failed);
    waitCompletions(domain, 1);
    assert(failed.terminated && atomicLoad(enteredFailure) == 1);
    assert(failed.outcome == FiberOutcome.failed);
    assert(failed.exception !is null && failed.exception.msg == "fiber failure");
    retired = log.retire(domain);
    assert(retired.length == 1 && retired[0].task is failed
        && retired[0].outcome == FiberOutcome.failed);
    auto afterFailure = fibers.spawn({ atomicFetchAdd(ran, 1); });
    waitTerminated(afterFailure);
    waitCompletions(domain, 1);
    assert(afterFailure.terminated && atomicLoad(ran) == 2);
    retired = log.retire(domain);
    assert(retired.length == 1 && retired[0].task is afterFailure);

    // Cancellation by shutdown removes a long waiter, republishes it on its
    // lane, and unwinds the fiber through FiberCancelled on a worker without
    // turning it into a worker failure.
    shared bool cleaned;
    auto cancelled = fibers.spawnOn(groupB, {
        scope (exit) atomicStore(cleaned, true);
        FiberDomain.await(999);
    });
    foreach (_; 0 .. 2_000)
    {
        if (domain.waiting == 1) break;
        Thread.sleep(msecs(1));
    }
    assert(domain.waiting == 1);
    domain.beginShutdown(true);
    waitTerminated(cancelled);
    waitDrained(domain);
    assert(cancelled.terminated && cancelled.outcome == FiberOutcome.cancelled);
    assert(atomicLoad(cleaned));
    assert(domain.drained);
    retired = log.retire(domain);
    assert(retired.length == 1 && retired[0].task is cancelled
        && retired[0].outcome == FiberOutcome.cancelled);
    assert(!domain.retirementPending);

    host.stopWorkers();
    assert(host.pool.workerFailures.length == 0);
    printf("threadpool smoke: %u workers, %u Farm(s), groups %u and %u\n",
        host.workers, cast(uint) host.farms.length, cast(uint) groupA, cast(uint) groupB);
}

// T9: the constructing Director only joins the requesting third thread while
// a pool worker must apply cancellation and unwind the parked fiber itself.
// The request arrives while the workers are parked without a deadline, so the
// lane's cancellation wake is what gets it applied.
void workerCancellationSmoke()
{
    if (skipWithoutPoolWorkers("T9 worker cancellation")) return;
    foreach (throughHandle; [false, true])
    {
        auto domain = new FiberDomain;
        auto fibers = new FiberGroups(domain);
        auto o = fiberHostOptions();
        o.attachments = [fibers.attachment];
        auto host = new GroupHost(o);
        scope (exit) host.close();
        shared int observedCancellation;
        auto task = fibers.spawn({
            try FiberDomain.await(0xCA09);
            catch (FiberCancelled cancelled)
            {
                atomicStore(observedCancellation, 1);
                throw cancelled;
            }
        });
        auto handle = task.handle;
        shared int succeeded;
        auto requester = new Thread({
            immutable deadline = MonoTime.currTime + msecs(2_000);
            while (domain.waiting != 1 && MonoTime.currTime < deadline)
                Thread.sleep(msecs(1));
            if (domain.waiting != 1) return;
            // Let the idle workers park; correctness also covers a request
            // arriving between a worker's final service pass and parking.
            Thread.sleep(msecs(10));
            immutable submitted = throughHandle
                ? domain.requestCancel(handle)
                : domain.requestCancel(task);
            if (submitted != CancellationSubmission.queued) return;
            auto joined = handle.join(msecs(2_000));
            if (joined.status == FiberJoinStatus.timedOut)
                printf("T9: remote join timed out; observed cancellation = %d\n",
                    atomicLoad(observedCancellation));
            if (joined.status == FiberJoinStatus.cancelled
                && joined.outcome == FiberOutcome.cancelled
                && atomicLoad(observedCancellation) == 1)
                atomicStore(succeeded, 1);
        });
        requester.start();
        requester.join(); // No Director service while cancellation is pending.
        immutable passed = atomicLoad(succeeded) == 1;
        // Cleanup also makes a pre-fix timeout finite rather than stranding a
        // live fiber or leaking the domain root after the failed assertion.
        if (!passed) domain.beginShutdown(true);
        waitTerminated(task);
        waitDrained(domain);
        assert(task.terminated && domain.drained);
        assert(domain.retire() == 1);
        host.stopWorkers();
        assert(host.pool.workerFailures.length == 0);
        assert(passed, "worker cancellation bounded wait expired without Director service");
    }
}

// 2-LLC: a fiber on the second group's lane arms a new earliest timer while
// every worker is parked without a deadline. Every worker polls the domain's
// timers, so the lane's timer wake must reach one of them and the timer must
// fire on time.
void offResponderTimerSmoke(string test)
{
    if (skipWithoutPoolWorkers(test)) return;
    auto o = fiberHostOptions();
    if (GroupHost.resolve(o).groups.length < 2)
    {
        printf("SKIP %s (needs 2 LLCs)\n", test.toStringz);
        return;
    }
    auto domain = new FiberDomain;
    auto fibers = new FiberGroups(domain);
    o.attachments = [fibers.attachment];
    auto host = new GroupHost(o);
    scope (exit) host.close();
    assert(host.groups.length >= 2 && host.farms.length >= 2);
    immutable ushort groupA = host.groups[0];
    immutable ushort groupB = host.groups[1];
    assert(fibers.laneOf(groupB) !is fibers.laneOf(groupA));

    shared long sleptMs = -1;
    auto task = fibers.spawnOn(groupB, {
        // Outlast every wake caused by the spawn and its publication, so
        // the other workers are parked without a deadline when the timer arms.
        Thread.sleep(msecs(50));
        immutable before = MonoTime.currTime;
        FiberDomain.sleepFor(msecs(20));
        atomicStore(sleptMs, (MonoTime.currTime - before).total!"msecs");
    });
    waitTerminated(task);
    assert(task.terminated, "a timer armed on the second group's lane never fired");
    immutable slept = atomicLoad(sleptMs);
    assert(slept >= 20 && slept < 250, "the second group's timer fired late");
    waitDrained(domain);
    assert(domain.drained);
    assert(domain.retire() == 1);
    host.stopWorkers();
    assert(host.pool.workerFailures.length == 0);
    printf("%s: group %u timer fired after %lld ms beside group %u\n",
        test.toStringz, cast(uint) groupB, slept, cast(uint) groupA);
}

// A native thread and each suspended task need separate TSan call stacks.
// Without this, migration can pop frames from another thread's shadow stack.
void tsanContextSmoke()
{
    version (TSan)
    {
        auto nativeContext = __tsan_get_current_fiber();
        Rig rig;
        rig.openLogged();
        scope (exit) rig.close();
        auto domain = rig.domain;
        // drainUntilEmpty retires: results come from the completion log.
        void checkRetired(size_t expected)
        {
            auto retired = rig.log.takeCompleted();
            assert(retired.length == expected);
            foreach (task; retired)
            {
                if (task.exception !is null) throw task.exception;
                assert(task.outcome == FiberOutcome.completed);
            }
        }
        void* firstContext;
        domain.spawn({
            firstContext = __tsan_get_current_fiber();
            assert(firstContext != nativeContext,
                "scheduler fiber must have its own TSan context");
            FiberDomain.yieldReady();
            assert(__tsan_get_current_fiber() == firstContext);
        });
        domain.spawn({
            auto secondContext = __tsan_get_current_fiber();
            assert(secondContext != nativeContext && secondContext != firstContext);
            FiberDomain.yieldReady();
            assert(__tsan_get_current_fiber() == secondContext);
        });
        drainUntilEmpty(domain, rig.token, rig.view);
        assert(__tsan_get_current_fiber() == nativeContext,
            "scheduler must restore its caller's TSan context");
        checkRetired(2);
        // Reuse a task after termination as well as after suspension.
        domain.spawn({ assert(__tsan_get_current_fiber() != nativeContext); });
        drainUntilEmpty(domain, rig.token, rig.view);
        assert(__tsan_get_current_fiber() == nativeContext);
        checkRetired(1);
    }
}

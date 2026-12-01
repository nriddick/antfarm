module group_host_live;

// Live GroupHost and farmPerGroup regressions, invoked from host_live.d.

import core.atomic : MemoryOrder, atomicExchange, atomicLoad, atomicOp, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds, usecs;
import std.algorithm.searching : canFind;
import std.exception : enforce;
import std.range : popFrontN, repeat;
import std.stdio : writeln;

import antfarm;
import antfarm.actors;
import antfarm.templates : payloadRange;
import threadpool.bins : home;
import threadpool.groups : GroupAttachment, GroupHost, GroupHostOptions, GroupServiceResult, GroupSlot,
    releaseThreadTokens, stealRemoteFarm;
import threadpool.host;
import threadpool.hybrid : WorkerSelf, currentWorker;
import threadpool.pool : CacheAwarePool, PoolOptions;
import threadpool.resolution : StartState;

import host_live : expectThrow, guarded, liveCallerMask, publicReplies;

// ---- GroupHost: one Farm per group, tokens per thread, ordered teardown ----

__gshared shared(ulong) groupJobs;
__gshared shared(ulong)[8] groupJobsBy; // per llc
ConsumerView tGroupView;
bool tGroupSubscribed;

void groupJob(ulong llc) nothrow @nogc @system
{
    atomicOp!"+="(groupJobs, 1UL);
    if (llc < groupJobsBy.length) atomicOp!"+="(groupJobsBy[llc], 1UL);
}

bool groupBody(WorkerSelf* w) nothrow @nogc @system
{
    if (!tGroupSubscribed)
    {
        auto slot = home!GroupSlot();
        if (slot is null || slot.farm is null) return false;
        if (tGroupView.subscribe(slot.farm) < 0) return false;
        tGroupSubscribed = true;
    }
    return tGroupView.consumeNext();
}

void groupStopHook(WorkerSelf*) nothrow @nogc @system
{
    if (tGroupSubscribed) { tGroupView.unsubscribe(); tGroupSubscribed = false; }
}

/// Every accepted group gets its own Farm; the caller publishes a table into
/// each through its per-group token, that group's workers consume it, the
/// caller's affinity is restored and the pool is released for the next host.
void groupHostPerGroup()
{
    import antfarm.templates : payloadRange;
    import std.range : iota, repeat;
    auto before = liveCallerMask();
    GroupHostOptions o;
    o.groups = HostGroups.all();
    o.farmPerGroup = true;
    o.idleTimeout = Duration.max;
    o.farm.ringMiB = 2;
    auto host = new GroupHost(o, &groupBody, &groupStopHook);
    enforce(host.workers >= 2, "group host needs two workers");
    enforce(host.farms.length == host.groups.length, "one Farm per selected group");
    atomicStore(groupJobs, 0UL);
    foreach (ref c; groupJobsBy) atomicStore(c, 0UL);
    ulong expected;
    foreach (llc; host.groups)
    {
        auto farm = host.farmOf(llc);
        enforce(farm !is null, "each selected group has a Farm");
        auto jobs = payloadRange!groupJob(repeat(cast(ulong) llc, 3000));
        ulong left = 3000;
        while (left)
        {
            immutable w = farm.write(jobs, host.token(llc));
            if (w == 0) { host.wakeAll(); Thread.yield(); continue; }
            jobs.popFrontN(cast(size_t) w);
            left -= w;
            host.wakeOne();
        }
        expected += 3000;
    }
    auto deadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(groupJobs) < expected && MonoTime.currTime < deadline)
    {
        host.wakeAll();
        Thread.sleep(1.msecs);
    }
    enforce(atomicLoad(groupJobs) == expected, "every group's table ran");
    foreach (llc; host.groups)
        enforce(atomicLoad(groupJobsBy[llc]) == 3000, "a group's jobs ran on its own Farm");
    host.close();
    enforce(!host.isOpen, "closed");
    enforce(liveCallerMask() == before, "caller mask restored after GroupHost.close");
    // The pool is free again: a FarmHost can follow.
    auto next = new FarmHost(guarded(2));
    next.close();
    writeln("PASS group host: ", host.farms.length == 0 ? host.groups.length : host.farms.length,
        " group(s), one Farm each, tokens per thread, teardown and pool release");
}

/// Worker body that registers the worker's own token on its group Farm
/// before consuming, so a host holds worker tickets as well as the caller's.
__gshared shared(uint) groupWorkerTokens;
bool tGroupTokenTaken;

bool groupTokenBody(WorkerSelf* w) nothrow @nogc @system
{
    import threadpool.groups : groupToken;
    if (!tGroupTokenTaken)
    {
        if (!groupToken(w.llcIndex).valid) return false;
        tGroupTokenTaken = true;
        atomicOp!"+="(groupWorkerTokens, 1u);
    }
    return groupBody(w);
}

void groupTokenStopHook(WorkerSelf* w) nothrow @nogc @system
{
    tGroupTokenTaken = false;
    groupStopHook(w);
}

/// A second GroupHost is rejected before it acquires anything, so its
/// failure cleanup cannot release the first host's caller tokens or clear
/// its Farm registry: the first host's producer tickets stay registered,
/// its Farms keep running jobs, and its close (worker tokens released
/// after the stop hooks, then the Farms destroyed) does not meet a live
/// ticket. A host with no workers takes no pool claim but is rejected too,
/// because the registry is process-wide.
void groupHostSingleton()
{
    import antfarm.templates : payloadRange;
    import std.range : repeat;
    GroupHostOptions o;
    o.groups = HostGroups.all();
    o.farmPerGroup = true;
    o.idleTimeout = Duration.max;
    o.farm.ringMiB = 2;
    atomicStore(groupWorkerTokens, 0u);
    auto first = new GroupHost(o, &groupTokenBody, &groupTokenStopHook);
    auto deadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(groupWorkerTokens) < first.workers && MonoTime.currTime < deadline)
    {
        first.wakeAll();
        Thread.sleep(1.msecs);
    }
    enforce(atomicLoad(groupWorkerTokens) == first.workers, "every worker took a token");
    immutable llc = first.groups[0];
    auto farm = first.farmOf(llc);
    enforce(first.token(llc).valid, "caller token");
    immutable producers = atomicLoad(farm.Prsm);

    foreach (attempt; 0 .. 2)
    {
        auto e = expectThrow!FarmHostException(() { new GroupHost(o, &groupBody, &groupStopHook); },
            "second GroupHost");
        enforce(e.msg.canFind("another GroupHost is open") || e.msg.canFind("another host owns the pool"),
            e.msg);
    }
    enforce(first.isOpen && first.farmOf(llc) is farm, "first host's registry untouched");
    enforce(atomicLoad(farm.Prsm) == producers, "first host's tokens still registered");
    auto none = o;
    none.workers = 0;
    auto e = expectThrow!FarmHostException(() { new GroupHost(none, &groupBody, &groupStopHook); },
        "GroupHost without workers beside an open one");
    enforce(e.msg.canFind("another GroupHost is open"), e.msg);
    enforce(first.farmOf(llc) is farm && atomicLoad(farm.Prsm) == producers,
        "first host untouched by the rejected host without workers");

    atomicStore(groupJobs, 0UL);
    auto jobs = payloadRange!groupJob(repeat(cast(ulong) llc, 1000));
    ulong left = 1000;
    while (left)
    {
        immutable w = farm.write(jobs, first.token(llc));
        if (w == 0) { first.wakeAll(); Thread.yield(); continue; }
        jobs.popFrontN(cast(size_t) w);
        left -= w;
        first.wakeOne();
    }
    deadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(groupJobs) < 1000 && MonoTime.currTime < deadline)
    {
        first.wakeAll();
        Thread.sleep(1.msecs);
    }
    enforce(atomicLoad(groupJobs) == 1000, "first host still runs its group's jobs");
    first.close();
    auto next = new GroupHost(o, &groupBody, &groupStopHook); // the claim was released once
    next.close();
    writeln("PASS group host singleton: a rejected second host leaves the first's tokens, registry and close intact");
}

// ---- GroupHost attachments: raw composition, managed lane, deadline parks ----

__gshared shared(ulong) countingSteps;

bool countingBody(WorkerSelf*) nothrow @nogc @system
{
    atomicOp!"+="(countingSteps, 1UL);
    return false; // never progress of its own
}

/// Two `@nogc` attachments, one consuming: the raw lane composes them, jobs
/// still run on the consuming one's view, the other is stepped. Then a
/// GC-enabled service attachment alone: the managed lane, the host's own
/// view consumes the jobs, and with workers parked until woken the service
/// hook's deadline is the only thing that ends a park, so it keeps being
/// called while the host is otherwise idle.
void groupHostAttachments()
{
    import antfarm.templates : payloadRange;
    import std.range : repeat;

    GroupHostOptions o;
    o.groups = HostGroups.all();
    o.idleTimeout = Duration.max;
    o.farm.ringMiB = 2;
    o.attachments = [GroupAttachment("consumer", &groupBody, &groupStopHook, true),
                     GroupAttachment("counter", &countingBody, null, false)];
    atomicStore(groupJobs, 0UL);
    atomicStore(countingSteps, 0UL);
    auto raw = new GroupHost(o);
    enforce(!raw.managedLane, "only @nogc attachments: the raw lane");
    enforce(raw.attachments.length == 2);
    immutable llc = raw.groups[0];
    auto jobs = payloadRange!groupJob(repeat(cast(ulong) llc, 1000));
    ulong left = 1000;
    while (left)
    {
        immutable w = raw.farmOf(llc).write(jobs, raw.token(llc));
        if (w == 0) { raw.wakeAll(); Thread.yield(); continue; }
        jobs.popFrontN(cast(size_t) w);
        left -= w;
        raw.wakeOne();
    }
    auto deadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(groupJobs) < 1000 && MonoTime.currTime < deadline)
    {
        raw.wakeAll();
        Thread.sleep(1.msecs);
    }
    enforce(atomicLoad(groupJobs) == 1000, "composed raw lane ran the jobs");
    enforce(atomicLoad(countingSteps) != 0, "the second attachment was stepped");
    raw.close();

    shared ulong serves, started, finished, installs;
    GroupAttachment service;
    service.name = "service";
    service.install = (GroupHost h) { atomicOp!"+="(installs, 1UL); enforce(h.farms.length != 0, "Farms exist at install"); };
    service.uninstall = (GroupHost h) { atomicOp!"-="(installs, 1UL); };
    service.start = (WorkerSelf*) { atomicOp!"+="(started, 1UL); };
    service.finish = (WorkerSelf*) { atomicOp!"+="(finished, 1UL); };
    service.serve = (WorkerSelf*) {
        atomicOp!"+="(serves, 1UL);
        // Wake again in 5 ms whether or not anything happened.
        return GroupServiceResult(false, (MonoTime.currTime + 5.msecs).ticks);
    };
    o.attachments = [service];
    atomicStore(groupJobs, 0UL);
    auto managed = new GroupHost(o);
    enforce(managed.managedLane, "a GC-enabled hook selects the managed lane");
    enforce(atomicLoad(installs) == 1, "install ran once on the control thread");
    deadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(started) < managed.workers && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    enforce(atomicLoad(started) == managed.workers, "start ran once per worker");
    jobs = payloadRange!groupJob(repeat(cast(ulong) llc, 1000));
    left = 1000;
    while (left)
    {
        immutable w = managed.farmOf(llc).write(jobs, managed.token(llc));
        if (w == 0) { managed.wakeAll(); Thread.yield(); continue; }
        jobs.popFrontN(cast(size_t) w);
        left -= w;
        managed.wakeOne();
    }
    deadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(groupJobs) < 1000 && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    enforce(atomicLoad(groupJobs) == 1000, "the host's view consumed the jobs");
    // Idle: no wakes from here on. Each worker must still come back from its
    // park for the 5 ms deadline the service hook reports.
    immutable before = atomicLoad(serves);
    Thread.sleep(100.msecs);
    immutable during = atomicLoad(serves) - before;
    enforce(during >= managed.workers * 5,
        "parked workers did not wake for the service deadline");
    managed.close();
    enforce(atomicLoad(finished) == managed.workers, "finish ran once per worker");
    enforce(atomicLoad(installs) == 0, "uninstall ran at close");
    writeln("PASS group host attachments: raw lane composed 2 attachments; managed lane, ",
        managed.workers, " workers woke ", during, " times in 100 ms idle for a 5 ms deadline");
}

/// A service hook that throws on the managed lane fails its worker: the pool
/// records the failure and stops, the other workers leave, and `close()`
/// still tears the host down in order.
void groupHostServiceFailure()
{
    GroupHostOptions o;
    o.groups = HostGroups.all();
    o.idleTimeout = Duration.max;
    o.farm.ringMiB = 2;
    shared int thrown;
    GroupAttachment service;
    service.name = "throwing service";
    service.serve = (WorkerSelf* w) {
        if (w.workerIndex == 0 && atomicExchange(&thrown, 1) == 0)
            throw new Exception("service hook failure");
        return GroupServiceResult(false, (MonoTime.currTime + 5.msecs).ticks);
    };
    o.attachments = [service];
    auto host = new GroupHost(o);
    auto deadline = MonoTime.currTime + 10.seconds;
    while (!host.pool.stopRequested && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    enforce(host.pool.stopRequested, "a throwing service hook stops the pool");
    host.close();
    auto failures = host.pool.workerFailures();
    enforce(failures.length == 1 && failures[0].msg == "service hook failure",
        "the failure is recorded on its worker");
    writeln("PASS group host service failure: a throwing serve hook stops the pool and is recorded");
}

/// A FarmHost with workers runs on a GroupHost (one shared Farm, its body the
/// one raw attachment) and excludes other hosts both ways; without workers it
/// is a standalone Farm that may exist beside an open GroupHost.
void farmHostOnGroupHost()
{
    auto host = new FarmHost(guarded(2));
    auto group = host.groupHost;
    enforce(group !is null && group.isOpen, "a FarmHost with workers runs on a GroupHost");
    enforce(group.farms.length == 1 && group.farms[0] is host.farm, "one shared Farm");
    enforce(group.attachments.length == 1 && group.attachments[0].consumes && !group.managedLane,
        "the host body is the one raw attachment");
    enforce(group.pool is host.pool && group.workers == host.resolution.workers.length);
    GroupHostOptions o;
    o.groups = HostGroups.all();
    auto e = expectThrow!FarmHostException(() { new GroupHost(o, &groupBody, &groupStopHook); },
        "GroupHost beside a FarmHost with workers");
    enforce(e.msg.canFind("another GroupHost is open"), e.msg);
    auto standalone = new FarmHost(guarded(0));
    enforce(standalone.groupHost is null, "without workers: no GroupHost");
    standalone.close();
    publicReplies(host);
    host.close();
    enforce(!group.isOpen && host.pool is group.pool, "close closed the GroupHost; pool still reported");

    auto plain = new GroupHost(o, &groupBody, &groupStopHook);
    e = expectThrow!FarmHostException(() { new FarmHost(guarded(2)); }, "FarmHost beside a GroupHost");
    enforce(e.msg.canFind("another host owns the pool"), e.msg);
    auto beside = new FarmHost(guarded(0)); // no pool, no registry: allowed
    beside.close();
    plain.close();
    writeln("PASS FarmHost on GroupHost: shared Farm, one raw attachment, mutual exclusion, FarmHost(0) beside");
}

__gshared shared(int) blockedEntered, blockedRelease, blockedStops;

bool blockedBody(WorkerSelf*) nothrow @nogc @system
{
    atomicStore(blockedEntered, 1);
    while (atomicLoad(blockedRelease) == 0) Thread.yield();
    return false;
}

void blockedStop(WorkerSelf*) nothrow @nogc @system
{
    atomicOp!"+="(blockedStops, 1);
}

// ---- farmPerGroup: runtimes and parks bound to one group's Farm -------------

struct Routed
{
    AntFarm* expected; // the Farm the activation must arrive through
}

shared ulong gRoutedRuns, gRoutedMisrouted;

void noteRouted(AntFarm* expected) nothrow @nogc @system
{
    auto slot = home!GroupSlot();
    atomicOp!"+="(gRoutedRuns, 1UL);
    if (slot is null || slot.farm !is expected) atomicOp!"+="(gRoutedMisrouted, 1UL);
}

void routedServe(scope ref ActorBorrow!Routed actor, scope ref ActorContext) nothrow @nogc @system
{
    noteRouted(actor.value.expected);
}

PrivateRootDisposition routedRootStep(scope ref PrivateBorrow!Routed root, scope ref PrivateContext)
    nothrow @nogc @system
{
    noteRouted(root.value.expected);
    return PrivateRootDisposition.finish;
}

/// With `farmPerGroup`, a runtime or park created on a group runs on that
/// group's Farm and workers only; `step()` emits each through its Farm's
/// control token, extra producers are planned per Farm, and `tokenOf(llc)`
/// publishes raw tables into a chosen group.
void farmPerGroupRouting()
{
    import antfarm.templates : payloadRange;
    import std.range : repeat;

    GroupHostOptions probe;
    probe.groups = HostGroups.all();
    if (GroupHost.resolve(probe).groups.length < 2)
    {
        writeln("SKIP farmPerGroup routing: one LLC group");
        return;
    }
    FarmHostOptions o;
    o.groups = HostGroups.all();
    o.farmPerGroup = true;
    o.farm.ringMiB = 2;
    o.farm.extraSmallProducers = 1;
    o.idleTimeout = Duration.max; // every publication must wake the right group
    auto host = new FarmHost(o);
    scope (failure) host.abandon();
    enforce(host.farmPerGroup, "more than one Farm");
    enforce(host.farms.length == host.groups.length, "one Farm per group");
    enforce(host.farm is host.farmOf(host.callerGroup), "farm is the caller group's");
    foreach (llc; host.groups)
        enforce(host.farmOf(llc) !is null, "every group has a Farm");
    atomicStore(gRoutedRuns, 0UL);
    atomicStore(gRoutedMisrouted, 0UL);
    ulong expected;

    // Public actors: one runtime per group, woken repeatedly.
    ActorRuntime*[] runtimes;
    foreach (llc; host.groups)
    {
        auto farm = host.farmOf(llc);
        auto runtime = host.createRuntime(1, llc);
        runtimes ~= runtime;
        auto owner = runtime.createActor!(Routed, routedServe)(Routed(farm));
        enforce(owner.valid, "actor creation");
        foreach (_; 0 .. 40)
        {
            enforce(owner.handle.wake().accepted, "wake");
            ++expected;
            host.waitUntil(() => atomicLoad(gRoutedRuns) >= expected);
        }
        host.retire(owner);
        enforce(!owner.valid, "retired");
    }

    // Private parks: roots of a park created on a group step on that group.
    foreach (llc; host.groups)
    {
        auto farm = host.farmOf(llc);
        PrivateRootOptions po;
        po.tracking = true;
        auto park = host.createPark!(Routed, routedRootStep)(4, po, llc);
        PrivateRootHandle[4] roots;
        foreach (i; 0 .. 4)
            enforce(park.spawn(Routed(farm), roots[i]) == PrivateSpawnResult.spawned, "spawn");
        expected += 4;
        host.waitUntil(() {
            PrivateRootOutcome outcome;
            while (park.takeOutcome(outcome)) {}
            return park.live == 0;
        });
    }
    host.waitUntil(() => atomicLoad(gRoutedRuns) == expected);
    enforce(atomicLoad(gRoutedMisrouted) == 0, "every activation arrived through its group's Farm");

    // Extra producers are planned per Farm: one per group registers, a
    // second on the same group is refused, and each returns to its issuer.
    Token[] extras;
    foreach (llc; host.groups)
        extras ~= host.registerProducer(Tier.small, llc);
    expectThrow!FarmHostException(() { host.registerProducer(Tier.small, host.groups[1]); },
        "second extra producer on one group");
    foreach (ref t; extras)
        host.unregisterProducer(t);

    // Raw tables through tokenOf(llc) run on that group's workers.
    atomicStore(groupJobs, 0UL);
    foreach (ref c; groupJobsBy) atomicStore(c, 0UL);
    ulong jobsExpected;
    foreach (llc; host.groups)
    {
        auto jobs = payloadRange!groupJob(repeat(cast(ulong) llc, 500));
        ulong left = 500;
        while (left)
        {
            immutable w = host.farmOf(llc).write(jobs, host.tokenOf(llc));
            if (w == 0) { host.wake(); Thread.yield(); continue; }
            jobs.popFrontN(cast(size_t) w);
            left -= w;
            host.wake();
        }
        jobsExpected += 500;
    }
    host.waitUntil(() => atomicLoad(groupJobs) == jobsExpected);
    foreach (llc; host.groups)
        enforce(atomicLoad(groupJobsBy[llc]) == 500, "a group's raw table ran on its own Farm");
    expectThrow!FarmHostException(() { host.createRuntime(1, cast(ushort) 250); }, "group without a Farm");

    foreach (runtime; runtimes)
        host.waitUntil(() => runtime.quiescent);
    host.close();
    writeln("PASS farmPerGroup: ", host.groups.length, " groups, runtimes and parks routed to their Farm, ",
        expected, " activations, extra producers per Farm, tokenOf");
}

/// shutdown on a pool that is not the live one (here rejected by start)
/// leaves the live pool alone: it neither requests stop nor clears the
/// shared worker records and hooks while the live pool's worker is still
/// inside its body, and the live pool's own shutdown still runs the stop
/// hook and joins.
void rejectedPoolShutdown()
{
    PoolOptions options;
    options.processors = [FarmHost.resolve(guarded(1)).sets[0].processors[0]];
    options.workerBody = &blockedBody;
    options.workerStop = &blockedStop;
    atomicStore(blockedEntered, 0);
    atomicStore(blockedRelease, 0);
    atomicStore(blockedStops, 0);
    auto live = new CacheAwarePool(options);
    live.start();
    auto deadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(blockedEntered) == 0 && MonoTime.currTime < deadline)
        Thread.yield();
    enforce(atomicLoad(blockedEntered) == 1, "live pool worker entered its body");
    auto rejected = new CacheAwarePool(options);
    auto e = expectThrow!Exception(() { rejected.start(); }, "second pool start");
    enforce(e.msg.canFind("a pool is already running"), e.msg);
    rejected.shutdown();
    enforce(!live.stopRequested && live.workerCount == 1, "live pool still running");
    enforce(atomicLoad(blockedStops) == 0, "live worker not stopped by the rejected pool");
    atomicStore(blockedRelease, 1);
    live.shutdown();
    enforce(atomicLoad(blockedStops) == 1, "live pool's shutdown ran its stop hook");
    rejected.shutdown();
    live.shutdown();
    writeln("PASS pool shutdown: a rejected pool's shutdown leaves the live pool running");
}

private shared ulong stealJobsTotal;
private shared ulong[64] stealJobsByTarget;
private shared ulong[64] stealJobsByWorkerLlc;
private shared int stealPauseHome;

private void stealJob(ulong targetLlc) @nogc nothrow @system
{
    atomicOp!"+="(stealJobsTotal, 1UL);
    if (targetLlc < stealJobsByTarget.length)
        atomicOp!"+="(stealJobsByTarget[targetLlc], 1UL);
    if (auto w = currentWorker())
        if (w.llcIndex < stealJobsByWorkerLlc.length)
            atomicOp!"+="(stealJobsByWorkerLlc[w.llcIndex], 1UL);
}

private bool stealRawBody(WorkerSelf* self) @nogc nothrow
{
    // When stealPauseHome is set, group 0's own workers yield instead of
    // consuming so remote workers must steal from group 0's Farm.
    if (atomicLoad!(MemoryOrder.acq)(stealPauseHome) != 0 && self.llcIndex == 0)
        return false;
    if (!tGroupSubscribed)
    {
        if (tGroupView.subscribe(home!GroupSlot().farm) < 0) fatal("stealRawBody subscribe");
        tGroupSubscribed = true;
    }
    return tGroupView.consumeNext() || stealRemoteFarm(self);
}

/// Live OS thread IDs on WorkerDisposition and Selection.osThreadIds().
void workerOsThreadIds()
{
    ulong callerTid;
    version (Windows)
    {
        import core.sys.windows.winbase : GetCurrentThreadId;
        callerTid = cast(ulong) GetCurrentThreadId();
    }
    else version (linux)
    {
        import threadpool.sys.linux_bindings : currentOsThreadId;
        callerTid = currentOsThreadId();
    }

    auto host = new FarmHost(guarded(2));
    scope (exit) host.closeOrAbandon();
    auto res = host.resolution;
    enforce(res.workers.length >= 1, "at least one worker");
    bool[ulong] seen;
    ulong[] expected;
    foreach (ref w; res.workers)
    {
        enforce(w.start == StartState.placed, "worker placed");
        enforce(w.osThreadId != 0, "worker has non-zero OS thread ID");
        enforce(w.osThreadId != callerTid, "worker OS thread ID differs from caller");
        enforce(w.osThreadId !in seen, "worker OS thread IDs are distinct");
        seen[w.osThreadId] = true;
        expected ~= w.osThreadId;
    }
    auto allIds = host.groupHost.director.all.osThreadIds();
    enforce(allIds == expected, "Selection.osThreadIds matches WorkerDisposition.osThreadId");
    if (expected.length >= 2)
    {
        enforce(host.groupHost.director.all.take(1).osThreadIds() == expected[0 .. 1],
            "Selection.take filters osThreadIds");
        enforce(host.groupHost.director.all.skip(1).osThreadIds() == expected[1 .. $],
            "Selection.skip filters osThreadIds");
    }
    writeln("PASS osThreadIds: ", expected.length, " distinct worker OS thread IDs");
}

/// Opt-in cross-group Farm stealing: pinless Wt hint, temporary subscribe-on-
/// steal / unsubscribe-on-leave, wakeOnePrefer, and multi-producer lapping.
void crossGroupStealLive()
{
    GroupHostOptions o;
    o.groups = HostGroups.all();
    o.farmPerGroup = true;
    o.allowCrossGroupSteal = true;
    o.idleTimeout = 1.msecs;
    o.farm.ringMiB = 2;
    o.farm.extraSmallProducers = 2;

    auto host = new GroupHost(o, &stealRawBody, &groupStopHook);
    scope (exit) host.close();

    enforce(host.allowCrossGroupSteal, "allowCrossGroupSteal reported");
    if (host.groups.length < 2)
    {
        // Single-group machine: option is a safe no-op; verify normal work + wakeOnePrefer.
        atomicStore(stealJobsTotal, 0UL);
        immutable llc = host.groups[0];
        auto jobs = payloadRange!stealJob(repeat(cast(ulong) llc, 500));
        ulong left = 500;
        while (left)
        {
            immutable w = host.farmOf(llc).write(jobs, host.token(llc));
            if (w == 0) { host.wakeOnePrefer(llc); Thread.yield(); continue; }
            jobs.popFrontN(cast(size_t) w);
            left -= w;
            host.wakeOnePrefer(llc);
        }
        auto deadline = MonoTime.currTime + 10.seconds;
        while (atomicLoad(stealJobsTotal) < 500 && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        enforce(atomicLoad(stealJobsTotal) == 500, "single-group allowCrossGroupSteal ran all jobs");
        writeln("PASS crossGroupSteal: single-group safe no-op verified (500 jobs)");
        return;
    }

    // Multi-group machine: pause group 0's local workers so group 1+ workers
    // must steal from group 0's Farm across multiple ring laps, then verify
    // remote views unsubscribe cleanly (Cf returns to local workers).
    immutable g0 = host.groups[0];
    immutable g1 = host.groups[1];
    immutable g0Workers = host.resolution.workerCountIn(g0);
    atomicStore(stealJobsTotal, 0UL);
    foreach (ref c; stealJobsByTarget) atomicStore(c, 0UL);
    foreach (ref c; stealJobsByWorkerLlc) atomicStore(c, 0UL);
    atomicStore(stealPauseHome, 1);

    enum ulong perGroup = 20_000;
    auto jobs0 = payloadRange!stealJob(repeat(cast(ulong) g0, perGroup));
    auto jobs1 = payloadRange!stealJob(repeat(cast(ulong) g1, perGroup));
    ulong left0 = perGroup, left1 = perGroup;
    while (left0 || left1)
    {
        if (left0)
        {
            immutable w = host.farmOf(g0).write(jobs0, host.token(g0));
            if (w != 0) { jobs0.popFrontN(cast(size_t) w); left0 -= w; host.wakeOnePrefer(g0); }
        }
        if (left1)
        {
            immutable w = host.farmOf(g1).write(jobs1, host.token(g1));
            if (w != 0) { jobs1.popFrontN(cast(size_t) w); left1 -= w; host.wakeOnePrefer(g1); }
        }
        if (left0 || left1) { host.wakeAll(); Thread.yield(); }
    }
    auto deadline = MonoTime.currTime + 15.seconds;
    while (atomicLoad(stealJobsTotal) < perGroup * 2 && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    atomicStore(stealPauseHome, 0);
    enforce(atomicLoad(stealJobsTotal) == perGroup * 2, "all jobs completed via cross-group stealing");
    enforce(atomicLoad(stealJobsByTarget[g0]) == perGroup, "all group-0 jobs ran");
    enforce(atomicLoad(stealJobsByWorkerLlc[g1]) > perGroup,
        "remote group workers stole group-0 jobs");
    // Give thieves a moment to return to idle and verify Cf returned to local workers.
    Thread.sleep(5.msecs);
    enforce(atomicLoad(host.farmOf(g0).Cf) <= cast(long) g0Workers,
        "stolen views unsubscribed on leave");
    writeln("PASS crossGroupSteal: ", host.groups.length, " groups, remote stole ",
        atomicLoad(stealJobsByWorkerLlc[g1]) - perGroup, " group-0 jobs; Cf returned to ",
        atomicLoad(host.farmOf(g0).Cf));
}

private ulong tStealRan; // jobs run on this thread
private shared ulong stealKeepJobs, stealKeepTrue, stealKeepEmptyTrue, stealKeepFalse;

private void stealKeepJob(ulong) @nogc nothrow @system
{
    ++tStealRan;
    atomicOp!"+="(stealKeepJobs, 1UL);
}

private bool stealKeepBody(WorkerSelf* self) @nogc nothrow
{
    if (!tGroupSubscribed)
    {
        if (tGroupView.subscribe(home!GroupSlot().farm) < 0) fatal("stealKeepBody subscribe");
        tGroupSubscribed = true;
    }
    if (tGroupView.consumeNext()) return true;
    immutable before = tStealRan;
    immutable stole = stealRemoteFarm(self);
    if (stole)
    {
        atomicOp!"+="(stealKeepTrue, 1UL);
        if (tStealRan == before) atomicOp!"+="(stealKeepEmptyTrue, 1UL);
    }
    else
        atomicOp!"+="(stealKeepFalse, 1UL);
    return stole;
}

/// A thief reports progress only when it ran work. Group 0's own workers keep
/// up with a table every few microseconds, so most tables a thief meets are
/// already claimed; stepping past them is not progress. Counting it as
/// progress kept every thief out of its park (on the 5900XT, 486,426 of
/// 542,538 `true` returns in 3 s ran nothing and the other group's workers
/// used 39% of their CPUs, against 3%).
void crossGroupStealProgress()
{
    GroupHostOptions o;
    o.groups = HostGroups.all();
    o.farmPerGroup = true;
    o.allowCrossGroupSteal = true;
    o.idleTimeout = 1.msecs;
    o.farm.ringMiB = 4;
    auto host = new GroupHost(o, &stealKeepBody, &groupStopHook);
    scope (exit) host.close();
    if (host.groups.length < 2)
    {
        writeln("PASS crossGroupSteal progress: single group, nothing to steal");
        return;
    }
    immutable g0 = host.groups[0];
    foreach (c; [&stealKeepJobs, &stealKeepTrue, &stealKeepEmptyTrue, &stealKeepFalse])
        atomicStore(*c, 0UL);
    ulong written;
    auto next = MonoTime.currTime;
    immutable end = next + 300.msecs;
    while (MonoTime.currTime < end)
    {
        auto jobs = payloadRange!stealKeepJob(repeat(0UL, 16));
        ulong left = 16;
        while (left)
        {
            immutable w = host.farmOf(g0).write(jobs, host.token(g0));
            if (w == 0) { host.wakeOnePrefer(g0); Thread.yield(); continue; }
            jobs.popFrontN(cast(size_t) w);
            left -= w;
        }
        written += 16;
        host.wakeOnePrefer(g0);
        next += 5.usecs;
        while (MonoTime.currTime < next) {}
    }
    auto deadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(stealKeepJobs) < written && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    enforce(atomicLoad(stealKeepJobs) == written, "every job ran once");
    enforce(atomicLoad(stealKeepTrue) + atomicLoad(stealKeepFalse) > 0, "the thieves looked");
    enforce(atomicLoad(stealKeepEmptyTrue) == 0,
        "stealRemoteFarm returned true for a visit that ran no job");
    writeln("PASS crossGroupSteal progress: ", written, " jobs; thieves ran work on ",
        atomicLoad(stealKeepTrue), " visits and found none on ", atomicLoad(stealKeepFalse));
}

void runGroupHostTests()
{
    groupHostPerGroup();
    groupHostSingleton();
    groupHostAttachments();
    groupHostServiceFailure();
    farmHostOnGroupHost();
    farmPerGroupRouting();
    rejectedPoolShutdown();
    workerOsThreadIds();
    crossGroupStealLive();
    crossGroupStealProgress();
}

module tracking_test;

import private_common;
import cancel_test : tortureSpawned, tortureDtors, tortureTruncated, tortureCancelled, tortureFailed,
    tortureNext, TortureCohort, tortureLaunch, tortureCheck;
import antfarm.actors;
import antfarm;
import core.atomic;
import core.stdc.stdio : fprintf, stderr;
import core.thread : Thread;
import core.time : MonoTime, seconds, usecs;
import std.stdio : writeln;

// ---------------------------------------------------------------------------
// F3 root tracking, deadlines and X1a (design 170 §5, tests §12.3).
// ---------------------------------------------------------------------------

// Thread-local: only the designated foreign canceller pauses in T1's hook.
bool rtIsCanceller;
shared uint rtPaused, rtResume, rtDone, rtArmed;
shared ubyte rtResult;
__gshared PrivateRootHandle rtHandle;

// T1. Foreign canceller pauses at privateRootCancelBeforeCas while slot recycles.
struct T1Root { ubyte kind; }
shared uint t1Stop, t1SawCancelled, t1BActivations;
version (AntfarmActorTestHooks)
void t1Hook(ActorTestPoint point, ActorInboxNode*) nothrow @nogc @system
{
    if (point != ActorTestPoint.privateRootCancelBeforeCas || !rtIsCanceller) return;
    if (!cas!(MemoryOrder.raw, MemoryOrder.raw)(&rtArmed, 1u, 0u)) return;
    atomicStore!(MemoryOrder.rel)(rtPaused, 1u);
    while (atomicLoad!(MemoryOrder.acq)(rtResume) == 0) pause();
}
PrivateRootDisposition t1Root(scope ref PrivateBorrow!T1Root b, scope ref PrivateContext c)
    nothrow @nogc @system
{
    if (b.value.kind == 0) return PrivateRootDisposition.finish;
    atomicFetchAdd!(MemoryOrder.raw)(t1BActivations, 1u);
    if (c.cancelled) atomicStore!(MemoryOrder.raw)(t1SawCancelled, 1u);
    return atomicLoad!(MemoryOrder.acq)(t1Stop) != 0
        ? PrivateRootDisposition.finish : PrivateRootDisposition.again;
}
version (AntfarmActorTestHooks)
void rootTrackingT1()
{
    atomicStore(rtPaused, 0u);
    atomicStore(rtResume, 0u);
    atomicStore(rtDone, 0u);
    atomicStore(rtArmed, 1u);
    atomicStore(t1Stop, 0u);
    atomicStore(t1SawCancelled, 0u);
    atomicStore(t1BActivations, 0u);
    auto rig = InlineRig.open(); scope(exit) rig.close();
    setActorTestHook(&t1Hook);
    scope(exit) setActorTestHook(null);
    auto park = PrivateRootPark!(T1Root, t1Root).create(rig.farm, 1, trackedOptions());
    PrivateRootHandle a;
    check(park.spawn(T1Root(0), a) == PrivateSpawnResult.spawned);
    rtHandle = a;
    auto canceller = new Thread({
        rtIsCanceller = true;
        atomicStore!(MemoryOrder.rel)(rtResult, cast(ubyte) rtHandle.requestCancel());
        atomicStore!(MemoryOrder.rel)(rtDone, 1u);
    });
    canceller.start();
    auto deadline = MonoTime.currTime + hangTimeout;
    while (atomicLoad!(MemoryOrder.acq)(rtPaused) == 0)
        namedCheck(MonoTime.currTime < deadline, "t1 canceller paused");
    PrivateRootOutcome o;
    while (!park.takeOutcome(o))
    {
        park.pump(rig.token);
        rig.consumeAll();
        namedCheck(MonoTime.currTime < deadline, "t1 collect A");
    }
    namedCheck(o.root == a && o.status == PrivateOutcomeStatus.completed
        && o.cause == PrivateCancelCause.none, "t1 A completed");
    PrivateRootHandle b;
    check(park.spawn(T1Root(1), b) == PrivateSpawnResult.spawned);
    namedCheck(b.index == a.index, "t1 slot recycled");
    while (atomicLoad(t1BActivations) < 2)
    {
        park.pump(rig.token);
        rig.consumeAll();
        namedCheck(MonoTime.currTime < deadline, "t1 B running");
    }
    atomicStore!(MemoryOrder.rel)(rtResume, 1u);
    canceller.join();
    namedCheck(atomicLoad(rtDone) == 1
        && atomicLoad(rtResult) == PrivateCancelResult.staleHandle, "t1 resumed canceller is stale");
    namedCheck(b != a, "t1 new generation");
    atomicStore!(MemoryOrder.rel)(t1Stop, 1u);
    PrivateRootOutcome[] taken;
    drainTracked(park, rig.token, rig.view, taken, "t1 drain B");
    namedCheck(a.requestCancel() == PrivateCancelResult.staleHandle
        && b.requestCancel() == PrivateCancelResult.staleHandle, "t1 taken handles are stale");
    park.destroy();
    namedCheck(taken.length == 1 && taken[0].root == b
        && taken[0].status == PrivateOutcomeStatus.completed
        && taken[0].cause == PrivateCancelCause.none, "t1 B completed");
    namedCheck(atomicLoad(t1SawCancelled) == 0, "t1 B never cancelled");
}

// T2. Cancel against the emitter's terminal CAS, in both orders.
shared uint t2Point;
version (AntfarmActorTestHooks)
void t2Hook(ActorTestPoint point, ActorInboxNode*) nothrow @nogc @system
{
    if (point + 1 != atomicLoad!(MemoryOrder.raw)(t2Point)) return;
    if (!cas!(MemoryOrder.raw, MemoryOrder.raw)(&t2Point, point + 1u, 0u)) return;
    atomicStore!(MemoryOrder.rel)(rtPaused, 1u);
    while (atomicLoad!(MemoryOrder.acq)(rtDone) == 0) pause();
}
PrivateRootDisposition t2Root(scope ref PrivateBorrow!int, scope ref PrivateContext)
    nothrow @nogc @system
{
    return PrivateRootDisposition.finish;
}
version (AntfarmActorTestHooks)
PrivateRootOutcome t2Run(ActorTestPoint point, ref PrivateCancelResult result)
{
    atomicStore(rtPaused, 0u);
    atomicStore(rtDone, 0u);
    auto rig = InlineRig.open(); scope(exit) rig.close();
    setActorTestHook(&t2Hook);
    scope(exit) setActorTestHook(null);
    auto park = PrivateRootPark!(int, t2Root).create(rig.farm, 1, trackedOptions());
    PrivateRootHandle h;
    check(park.spawn(0, h) == PrivateSpawnResult.spawned);
    rtHandle = h;
    atomicStore!(MemoryOrder.rel)(t2Point, point + 1u);
    auto canceller = new Thread({
        auto deadline = MonoTime.currTime + hangTimeout;
        while (atomicLoad!(MemoryOrder.acq)(rtPaused) == 0)
            namedCheck(MonoTime.currTime < deadline, "t2 emitter paused");
        atomicStore!(MemoryOrder.rel)(rtResult, cast(ubyte) rtHandle.requestCancel());
        atomicStore!(MemoryOrder.rel)(rtDone, 1u);
    });
    canceller.start();
    PrivateRootOutcome[] taken;
    drainTracked(park, rig.token, rig.view, taken, "t2 drain");
    canceller.join();
    namedCheck(h.requestCancel() == PrivateCancelResult.staleHandle, "t2 taken handle is stale");
    park.destroy();
    namedCheck(atomicLoad(t2Point) == 0 && taken.length == 1 && taken[0].root == h, "t2 hook ran");
    result = cast(PrivateCancelResult) atomicLoad(rtResult);
    return taken[0];
}
version (AntfarmActorTestHooks)
void rootTrackingT2()
{
    PrivateCancelResult r;
    auto o = t2Run(ActorTestPoint.privateRootTerminalBeforeCas, r);
    namedCheck(r == PrivateCancelResult.requested && o.status == PrivateOutcomeStatus.cancelled
        && o.cause == PrivateCancelCause.requested, "t2 cancel before terminal CAS");
    o = t2Run(ActorTestPoint.privateTakeBeforeVacantStore, r);
    namedCheck(r == PrivateCancelResult.finished && o.status == PrivateOutcomeStatus.completed
        && o.cause == PrivateCancelCause.none, "t2 cancel after terminal CAS");
}

// T3. A deadline already past at spawn.
shared uint t3MemberRuns;
void t3Op(scope ref PrivateBorrow!uint, scope ref PrivateContext) nothrow @nogc @system
{
    atomicFetchAdd!(MemoryOrder.raw)(t3MemberRuns, 1u);
}
struct T3App { size_t participants, dispatched; bool waveCancelled, rootCancelled, saw; }
struct T3Root { PrivateChildPark!uint* kids; T3App* app; }
PrivateRootDisposition t3Root(scope ref PrivateBorrow!T3Root b, scope ref PrivateContext c)
    nothrow @nogc @system
{
    with (b.value)
    {
        if (kids is null)
        {
            kids = c.createChildren!uint(64, 4);
            namedCheck(kids !is null, "t3 cohort");
            foreach (i; 0 .. 64) namedCheck(kids.spawn(c, cast(uint) i) == PrivateSpawnResult.spawned, "t3 spawn");
            namedCheck(kids.start!t3Op(c) == PrivateStartResult.started, "t3 start");
            return PrivateRootDisposition.waitChildren;
        }
        auto o = kids.outcome(c);
        app.participants = o.participants;
        app.dispatched = o.dispatched;
        app.waveCancelled = o.cancelled;
        app.rootCancelled = c.cancelled;
        app.saw = true;
        return PrivateRootDisposition.finish;
    }
}
void rootTrackingT3()
{
    T3App app;
    atomicStore(t3MemberRuns, 0u);
    auto rig = InlineRig.open(); scope(exit) rig.close();
    auto park = PrivateRootPark!(T3Root, t3Root).create(rig.farm, 1, trackedOptions());
    PrivateRootHandle h;
    check(park.spawn(T3Root(null, &app), h, MonoTime.currTime - 1.seconds) == PrivateSpawnResult.spawned);
    PrivateRootOutcome[] taken;
    drainTracked(park, rig.token, rig.view, taken, "t3 drain");
    park.destroy();
    namedCheck(app.saw && app.participants == 64 && app.dispatched == 0
        && atomicLoad(t3MemberRuns) == 0, "t3 first emit truncates");
    namedCheck(!app.waveCancelled && app.rootCancelled, "t3 root scope, not the wave, is cancelled");
    namedCheck(taken.length == 1 && taken[0].root == h && taken[0].status == PrivateOutcomeStatus.cancelled
        && taken[0].cause == PrivateCancelCause.deadline, "t3 cause deadline");
}

// T4. Without a deadline no check reads the clock.
shared uint t4Checks, t4SawCancelled;
void t4Op(scope ref PrivateBorrow!uint, scope ref PrivateContext c) nothrow @nogc @system
{
    if (c.cancelled) atomicStore!(MemoryOrder.raw)(t4SawCancelled, 1u);
    atomicFetchAdd!(MemoryOrder.raw)(t4Checks, 1u);
}
struct T4Root { PrivateChildPark!uint* kids; uint rounds; }
PrivateRootDisposition t4Root(scope ref PrivateBorrow!T4Root b, scope ref PrivateContext c)
    nothrow @nogc @system
{
    with (b.value)
    {
        if (c.cancelled) atomicStore!(MemoryOrder.raw)(t4SawCancelled, 1u);
        atomicFetchAdd!(MemoryOrder.raw)(t4Checks, 1u);
        if (kids is null)
        {
            kids = c.createChildren!uint(8, 2);
            namedCheck(kids !is null, "t4 cohort");
            foreach (i; 0 .. 8) namedCheck(kids.spawn(c, cast(uint) i) == PrivateSpawnResult.spawned, "t4 spawn");
        }
        if (!kids.finished(c)) return PrivateRootDisposition.again;
        if (rounds++ == 3) return PrivateRootDisposition.finish;
        namedCheck(kids.start!t4Op(c) == PrivateStartResult.started, "t4 start");
        return PrivateRootDisposition.again;
    }
}
ulong t4Run(bool withDeadline)
{
    auto rig = InlineRig.open(); scope(exit) rig.close();
    auto park = PrivateRootPark!(T4Root, t4Root).create(rig.farm, 3, trackedOptions());
    PrivateRootHandle h;
    immutable before = atomicLoad(privateClockReads);
    if (withDeadline)
        check(park.spawn(T4Root.init, h, MonoTime.currTime + 3600.seconds) == PrivateSpawnResult.spawned);
    else
    {
        check(park.spawn(T4Root.init) == PrivateSpawnResult.spawned);
        check(park.spawn(T4Root.init, h) == PrivateSpawnResult.spawned);
        check(park.spawn(T4Root.init, h, MonoTime.max) == PrivateSpawnResult.spawned);
    }
    PrivateRootOutcome[] taken;
    drainTracked(park, rig.token, rig.view, taken, "t4 drain");
    park.destroy();
    foreach (o; taken)
        namedCheck(o.status == PrivateOutcomeStatus.completed && o.cause == PrivateCancelCause.none, "t4 completed");
    namedCheck(taken.length == (withDeadline ? 1 : 3), "t4 outcomes");
    return atomicLoad(privateClockReads) - before;
}
void rootTrackingT4()
{
    atomicStore(t4SawCancelled, 0u);
    atomicStore(t4Checks, 0u);
    namedCheck(t4Run(false) == 0, "t4 no clock read without a deadline");
    namedCheck(atomicLoad(t4Checks) >= 3 * (3 * 8 + 4), "t4 checks ran");
    namedCheck(t4Run(true) != 0, "t4 armed deadline reads the clock");
    namedCheck(atomicLoad(t4SawCancelled) == 0, "t4 nothing cancelled");
}

// T5. Untaken outcomes hold their slots.
shared uint t5Finished;
PrivateRootDisposition t5Root(scope ref PrivateBorrow!int, scope ref PrivateContext)
    nothrow @nogc @system
{
    atomicFetchAdd!(MemoryOrder.raw)(t5Finished, 1u);
    return PrivateRootDisposition.finish;
}
void rootTrackingT5()
{
    atomicStore(t5Finished, 0u);
    auto rig = InlineRig.open(); scope(exit) rig.close();
    auto park = PrivateRootPark!(int, t5Root).create(rig.farm, 2, trackedOptions());
    check(park.spawn(1) == PrivateSpawnResult.spawned && park.spawn(2) == PrivateSpawnResult.spawned);
    auto deadline = MonoTime.currTime + hangTimeout;
    while (atomicLoad(t5Finished) < 2)
    {
        park.pump(rig.token);
        rig.consumeAll();
        namedCheck(MonoTime.currTime < deadline, "t5 roots finish");
    }
    park.collectCompleted();
    namedCheck(park.live == 2 && park.spawn(3) == PrivateSpawnResult.capacityFull,
        "t5 capacityFull while outcomes held");
    PrivateRootOutcome o;
    namedCheck(park.takeOutcome(o) && park.live == 1, "t5 take frees one slot");
    namedCheck(park.spawn(3) == PrivateSpawnResult.spawned, "t5 spawn into the taken slot");
    PrivateRootOutcome[] taken;
    drainTracked(park, rig.token, rig.view, taken, "t5 drain");
    park.destroy();
    namedCheck(taken.length == 2, "t5 remaining outcomes");
}

// T6. X1a visibility edge under 4 free-running workers.
enum t6Roots = 2000;
__gshared ulong[t6Roots] t6Output;
void t6Op(scope ref PrivateBorrow!uint, scope ref PrivateContext) nothrow @nogc @system {}
struct T6Root { uint id; PrivateChildPark!uint* kids; }
PrivateRootDisposition t6Root(scope ref PrivateBorrow!T6Root b, scope ref PrivateContext c)
    nothrow @nogc @system
{
    with (b.value)
    {
        if (id % 2 == 0 && kids is null)
        {
            kids = c.createChildren!uint(4, 2);
            namedCheck(kids !is null, "t6 cohort");
            foreach (i; 0 .. 4) namedCheck(kids.spawn(c, cast(uint) i) == PrivateSpawnResult.spawned, "t6 spawn");
            namedCheck(kids.start!t6Op(c) == PrivateStartResult.started, "t6 start");
            return PrivateRootDisposition.waitChildren;
        }
        t6Output[id] = id * 7919UL + 1;
        return PrivateRootDisposition.finish;
    }
}
void rootTrackingT6(PrivateRootReclamation reclaim)()
{
    t6Output[] = 0;
    auto rig = WorkerRig.open(4, 4, 8, 0, 0, 1, 65536); scope(exit) rig.close();
    auto park = PrivateRootPark!(T6Root, t6Root, reclaim).create(rig.farm, 64, trackedOptions(16));
    uint[64] slotId;
    uint spawned, taken;
    auto deadline = MonoTime.currTime + hangTimeout;
    while (taken < t6Roots)
    {
        while (spawned < t6Roots && park.live < park.capacity)
        {
            PrivateRootHandle h;
            check(park.spawn(T6Root(spawned), h) == PrivateSpawnResult.spawned);
            slotId[h.index] = spawned++;
        }
        park.pump(rig.token);
        PrivateRootOutcome o;
        while (park.takeOutcome(o))
        {
            immutable id = slotId[o.root.index];
            namedCheck(o.status == PrivateOutcomeStatus.completed, "t6 completed");
            namedCheck(t6Output[id] == id * 7919UL + 1, "t6 root output visible after takeOutcome");
            ++taken;
        }
        namedCheck(MonoTime.currTime < deadline, "t6 drain");
    }
    park.destroy();
}

// T7. Shutdown with cancelAll and 1000 roots at mixed states.
enum t7Roots = 1000;
shared uint t7Final, t7AfterCancelAll;
void t7Op(scope ref PrivateBorrow!uint, scope ref PrivateContext) nothrow @nogc @system {}
struct T7Root { uint id; PrivateChildPark!uint* kids; uint activations; }
PrivateRootDisposition t7Root(scope ref PrivateBorrow!T7Root b, scope ref PrivateContext c)
    nothrow @nogc @system
{
    with (b.value)
    {
        immutable kind = id % 6;
        ++activations;
        final switch (kind)
        {
            case 0:
                atomicFetchAdd!(MemoryOrder.raw)(t7Final, 1u);
                return PrivateRootDisposition.finish;
            case 1:
                c.fail(1000 + id);
                atomicFetchAdd!(MemoryOrder.raw)(t7Final, 1u);
                return PrivateRootDisposition.finish;
            case 2:
                if (!c.cancelled) return PrivateRootDisposition.again;
                atomicFetchAdd!(MemoryOrder.raw)(t7Final, 1u);
                return PrivateRootDisposition.finish;
            case 3:
                if (kids is null)
                {
                    kids = c.createChildren!uint(4, 1);
                    namedCheck(kids !is null, "t7 cohort");
                    foreach (i; 0 .. 4) namedCheck(kids.spawn(c, cast(uint) i) == PrivateSpawnResult.spawned, "t7 spawn");
                }
                if (c.cancelled)
                {
                    atomicFetchAdd!(MemoryOrder.raw)(t7Final, 1u);
                    c.cancelChildren();
                    return PrivateRootDisposition.finishAfterChildren;
                }
                if (kids.finished(c))
                    namedCheck(kids.start!t7Op(c) == PrivateStartResult.started, "t7 start");
                return PrivateRootDisposition.again;
            case 4:
                if (activations == 1) c.fail(2000 + id);
                if (activations == 2) c.fail(3000 + id);
                if (!c.cancelled) return PrivateRootDisposition.again;
                atomicFetchAdd!(MemoryOrder.raw)(t7Final, 1u);
                return PrivateRootDisposition.finish;
            case 5:
                if (atomicLoad!(MemoryOrder.raw)(t7AfterCancelAll) == 0 || !c.cancelled)
                    return PrivateRootDisposition.again;
                atomicFetchAdd!(MemoryOrder.raw)(t7Final, 1u);
                return PrivateRootDisposition.finish;
        }
    }
}
void rootTrackingT7()
{
    atomicStore(t7Final, 0u);
    atomicStore(t7AfterCancelAll, 0u);
    auto rig = InlineRig.open(4, 8, 1, 0, 0, 1, 65536); scope(exit) rig.close();
    auto park = PrivateRootPark!(T7Root, t7Root).create(rig.farm, t7Roots, trackedOptions(64));
    auto handles = new PrivateRootHandle[t7Roots];
    auto past = MonoTime.currTime - 1.seconds;
    size_t live;
    foreach (i; 0 .. t7Roots)
    {
        check(park.spawn(T7Root(cast(uint) i), handles[i], i % 6 == 5 ? past : MonoTime.max)
            == PrivateSpawnResult.spawned);
        if (i % 6 > 1) ++live;
    }
    enum terminalEarly = (t7Roots + 5) / 6 + (t7Roots + 4) / 6;
    auto deadline = MonoTime.currTime + hangTimeout;
    while (atomicLoad(t7Final) < terminalEarly)
    {
        park.pump(rig.token);
        rig.consumeAll();
        namedCheck(MonoTime.currTime < deadline, "t7 early roots");
    }
    foreach (_; 0 .. 4) { park.pump(rig.token); rig.consumeAll(); }
    park.collectCompleted();
    namedCheck(park.live == t7Roots, "t7 early outcomes held");
    namedCheck(park.cancelAll() == live, "t7 cancelAll counts live unfinished roots");
    namedCheck(park.cancelAll() == 0, "t7 cancelAll is idempotent");
    atomicStore!(MemoryOrder.raw)(t7AfterCancelAll, 1u);
    while (atomicLoad(t7Final) < t7Roots)
    {
        park.pump(rig.token);
        rig.consumeAll();
        namedCheck(MonoTime.currTime < deadline, "t7 computations finish");
    }
    foreach (_; 0 .. 16) { park.pump(rig.token); rig.consumeAll(); }
    namedCheck(park.live == t7Roots, "t7 pumping holds outcomes");
    PrivateRootOutcome[] taken;
    drainTracked(park, rig.token, rig.view, taken, "t7 drained");
    park.destroy();
    namedCheck(taken.length == t7Roots, "t7 every root taken once");
    auto seen = new bool[t7Roots];
    foreach (o; taken)
    {
        size_t id = t7Roots;
        foreach (i, h; handles) if (h == o.root) { id = i; break; }
        namedCheck(id < t7Roots && !seen[id], "t7 outcome identity");
        seen[id] = true;
        bool ok;
        final switch (id % 6)
        {
            case 0: ok = o.status == PrivateOutcomeStatus.completed && o.cause == PrivateCancelCause.none; break;
            case 1: ok = o.status == PrivateOutcomeStatus.failed && o.code == 1000 + id; break;
            case 2: case 3:
                ok = o.status == PrivateOutcomeStatus.cancelled && o.cause == PrivateCancelCause.requested; break;
            case 4: ok = o.status == PrivateOutcomeStatus.failed && o.code == 2000 + id
                && o.cause == PrivateCancelCause.none; break;
            case 5: ok = o.status == PrivateOutcomeStatus.cancelled && o.cause == PrivateCancelCause.deadline; break;
        }
        namedCheck(ok, "t7 statuses");
    }
    foreach (o; taken[0 .. terminalEarly])
    {
        size_t id;
        foreach (i, h; handles) if (h == o.root) { id = i; break; }
        namedCheck(id % 6 <= 1, "t7 outcome FIFO order");
    }
}

// T8. Handles: equality, density of index, recycling, default handles.
PrivateRootDisposition t8Root(scope ref PrivateBorrow!int, scope ref PrivateContext)
    nothrow @nogc @system
{
    return PrivateRootDisposition.finish;
}
void rootTrackingT8()
{
    PrivateRootHandle none;
    namedCheck(!none.valid && none == PrivateRootHandle.init
        && none.requestCancel() == PrivateCancelResult.staleHandle, "t8 default handle");
    auto rig = InlineRig.open(); scope(exit) rig.close();
    auto park = PrivateRootPark!(int, t8Root).create(rig.farm, 4, trackedOptions());
    PrivateRootHandle[4] h;
    bool[4] used;
    foreach (i; 0 .. 4)
    {
        check(park.spawn(cast(int) i, h[i]) == PrivateSpawnResult.spawned);
        namedCheck(h[i].valid && h[i].index < 4 && !used[h[i].index], "t8 dense distinct index");
        used[h[i].index] = true;
        auto copy = h[i];
        namedCheck(copy == h[i], "t8 copies are equal");
        foreach (j; 0 .. i) namedCheck(h[j] != h[i], "t8 distinct roots differ");
    }
    PrivateRootHandle extra;
    namedCheck(park.spawn(9, extra) == PrivateSpawnResult.capacityFull && !extra.valid, "t8 full park issues no handle");
    PrivateRootOutcome[] taken;
    drainTracked(park, rig.token, rig.view, taken, "t8 drain");
    namedCheck(taken.length == 4, "t8 outcomes");
    foreach (o; taken)
    {
        size_t matches;
        foreach (x; h) if (x == o.root) ++matches;
        namedCheck(matches == 1 && o.status == PrivateOutcomeStatus.completed, "t8 outcome names its root");
    }
    PrivateRootHandle again;
    check(park.spawn(4, again) == PrivateSpawnResult.spawned);
    size_t sameIndex;
    foreach (x; h)
    {
        namedCheck(x != again && x.requestCancel() == PrivateCancelResult.staleHandle, "t8 recycled slot, new identity");
        if (x.index == again.index) ++sameIndex;
    }
    namedCheck(sameIndex == 1, "t8 recycled index");
    taken = null;
    drainTracked(park, rig.token, rig.view, taken, "t8 drain again");
    park.destroy();
}

// T9 (death test root-generation-wrap).
struct T9Root { ulong generation; }
PrivateRootDisposition t9Root(scope ref PrivateBorrow!T9Root b, scope ref PrivateContext c)
    nothrow @nogc @system
{
    version (AntfarmActorTestHooks)
        if (b.value.generation != 0) privateTestSetRootGeneration(c, b.value.generation);
    return PrivateRootDisposition.finish;
}
void rootGenerationWrapDeath()
{
    auto rig = InlineRig.open(); scope(exit) rig.close();
    auto park = PrivateRootPark!(T9Root, t9Root).create(rig.farm, 1, trackedOptions());
    check(park.spawn(T9Root((1UL << 48) - 2)) == PrivateSpawnResult.spawned);
    PrivateRootOutcome[] taken;
    drainTracked(park, rig.token, rig.view, taken, "t9 first generation");
    check(taken.length == 1 && park.spawn(T9Root(0)) == PrivateSpawnResult.spawned);
    drainTracked(park, rig.token, rig.view, taken, "t9 last generation");
    fprintf(stderr, "root generation wrap survived\n");
}

PrivateRootDisposition finishStep(scope ref PrivateBorrow!int, scope ref PrivateContext)
    nothrow @nogc @system
{
    return PrivateRootDisposition.finish;
}
void rootTrackingMisuse(string which)
{
    auto rig = InlineRig.open(); scope(exit) rig.close();
    auto untracked = PrivateRootPark!(int, finishStep).create(rig.farm, 1);
    PrivateRootHandle h;
    PrivateRootOutcome o;
    if (which == "spawn-handle") untracked.spawn(0, h);
    else if (which == "take") untracked.takeOutcome(o);
    else if (which == "cancel-all") untracked.cancelAll();
    else if (which == "handle-index") cast(void) h.index;
    else if (which == "destroy-untaken")
    {
        auto park = PrivateRootPark!(int, finishStep).create(rig.farm, 1, trackedOptions());
        check(park.spawn(0) == PrivateSpawnResult.spawned);
        foreach (_; 0 .. 8) { park.pump(rig.token); rig.consumeAll(); }
        park.destroy();
    }
    fprintf(stderr, "root tracking misuse survived\n");
}
void rootTrackingDeath()
{
    runDeathGroup("root tracking death tests", {
        version (linux)
        {
            static immutable DeathCase[] cases = [
                DeathCase("root-tracking-misuse:spawn-handle", "antfarm fatal: private root spawn handle: untracked park"),
                DeathCase("root-tracking-misuse:take", "antfarm fatal: private root takeOutcome: untracked park"),
                DeathCase("root-tracking-misuse:cancel-all", "antfarm fatal: private root cancelAll: untracked park"),
                DeathCase("root-tracking-misuse:handle-index", "antfarm fatal: private root handle: invalid"),
                DeathCase("root-tracking-misuse:destroy-untaken", "antfarm fatal: destroy nonempty private root park"),
            ];
            runDeathTable(cases);
            version (AntfarmActorTestHooks)
                check(diedWithMessage("root-generation-wrap", "antfarm fatal: private root generation wrap"));
            writeln("PASS tracking-only API on untracked parks, invalid handles, untaken outcomes and generation wrap are fatal");
        }
    });
}

// Tracked torture (§12.5).
struct TrackedTortureRoot
{
    ulong seed;
    void* kids;
    uint count, id;
    bool polling, live;
    ~this() nothrow @nogc @system
    {
        if (live) atomicFetchAdd!(MemoryOrder.raw)(tortureDtors, 1u);
    }
}
__gshared bool[] ttFailed, ttSawCancelled;
PrivateRootDisposition trackedTortureRoot(scope ref PrivateBorrow!TrackedTortureRoot b,
    scope ref PrivateContext c) nothrow @nogc @system
{
    with (b.value)
    {
        auto r = tortureNext(seed);
        immutable cancelled = c.cancelled;
        if (cancelled) ttSawCancelled[id] = true;
        if ((r >> 24) % 8 == 0)
        {
            c.fail(5000 + id);
            ttFailed[id] = true;
        }
        if (kids is null)
        {
            tortureLaunch(seed, 0, kids, count, c);
            polling = (r & 1) != 0;
            if (cancelled || (r >> 8) % 6 == 0) c.cancelChildren();
            return polling ? PrivateRootDisposition.again : PrivateRootDisposition.waitChildren;
        }
        auto cohort = cast(TortureCohort*) kids;
        if (!cohort.finished(c))
        {
            namedCheck(polling, "tracked torture waiting root resumed before its join");
            if (cancelled)
            {
                c.cancelChildren();
                return PrivateRootDisposition.finishAfterChildren;
            }
            if ((r >> 4) % 4 == 0) cohort.cancel(c);
            return PrivateRootDisposition.again;
        }
        tortureCheck(cohort, c);
        return PrivateRootDisposition.finish;
    }
}

void trackedTorture(size_t roots, uint seed)
{
    Counts counts;
    atomicStore!(MemoryOrder.raw)(tortureSpawned, 0u);
    atomicStore!(MemoryOrder.raw)(tortureDtors, 0u);
    atomicStore!(MemoryOrder.raw)(tortureTruncated, 0u);
    atomicStore!(MemoryOrder.raw)(tortureCancelled, 0u);
    atomicStore!(MemoryOrder.raw)(tortureFailed, 0u);
    ttFailed = new bool[roots];
    ttSawCancelled = new bool[roots];
    auto hasDeadline = new bool[roots];
    auto status = new PrivateOutcomeStatus[roots];
    auto requested = new shared(ubyte)[roots];
    auto handles = new PrivateRootHandle[roots];
    shared size_t published;
    shared uint stop;
    size_t[PrivateOutcomeStatus.max + 1] byStatus;
    size_t byDeadline, cancelAlls;
    {
        auto rig = WorkerRig.open(4, 2, 8, 0, 0, 1, 8192); scope(exit) rig.close();
        PrivateRootOptions options = trackedOptions(8);
        options.allocator = policy(counts);
        auto park = PrivateRootPark!(TrackedTortureRoot, trackedTortureRoot).create(rig.farm, 64, options);
        check(park !is null);
        auto canceller = new Thread({
            ulong r = seed * 7919UL | 1;
            while (atomicLoad!(MemoryOrder.acq)(stop) == 0)
            {
                immutable n = atomicLoad!(MemoryOrder.acq)(published);
                foreach (_; 0 .. 2000) pause();
                if (n == 0) continue;
                immutable id = cast(size_t) (tortureNext(r) % n);
                if (handles[id].requestCancel() == PrivateCancelResult.requested)
                    atomicStore!(MemoryOrder.raw)(requested[id], cast(ubyte) 1);
            }
        });
        canceller.start();
        auto slotId = new size_t[park.capacity];
        ulong s = seed | 1;
        size_t spawned, taken;
        auto deadline = MonoTime.currTime + hangTimeout;
        while (taken < roots)
        {
            while (spawned < roots && park.live < park.capacity)
            {
                immutable r = tortureNext(s);
                auto now = MonoTime.currTime;
                MonoTime due = MonoTime.max;
                switch (r % 10)
                {
                    case 5: due = now - 1.seconds; break;
                    case 6: case 7: due = now + usecs(cast(long) ((r >> 8) % 2000)); break;
                    case 8: case 9: due = now + 3600.seconds; break;
                    default: break;
                }
                hasDeadline[spawned] = due != MonoTime.max;
                PrivateRootHandle h;
                check(park.spawn(TrackedTortureRoot(tortureNext(s) | 1, null, 0, cast(uint) spawned, false, true),
                    h, due) == PrivateSpawnResult.spawned);
                atomicFetchAdd!(MemoryOrder.raw)(tortureSpawned, 1u);
                handles[spawned] = h;
                slotId[h.index] = spawned;
                atomicStore!(MemoryOrder.rel)(published, ++spawned);
            }
            if (tortureNext(s) % 2048 == 0)
            {
                park.cancelAll();
                ++cancelAlls;
            }
            park.pump(rig.token);
            PrivateRootOutcome o;
            while (park.takeOutcome(o))
            {
                immutable id = slotId[o.root.index];
                namedCheck(o.root == handles[id], "tracked torture outcome identity");
                namedCheck((o.status == PrivateOutcomeStatus.failed) == ttFailed[id]
                    && (!ttFailed[id] || o.code == 5000 + id), "tracked torture failure");
                namedCheck((o.status == PrivateOutcomeStatus.cancelled) == (o.cause != PrivateCancelCause.none),
                    "tracked torture cause");
                namedCheck(o.cause != PrivateCancelCause.deadline || hasDeadline[id], "tracked torture deadline cause");
                namedCheck(!ttSawCancelled[id] || o.status != PrivateOutcomeStatus.completed,
                    "tracked torture observed cancel never completes");
                status[id] = o.status;
                ++byStatus[o.status];
                if (o.cause == PrivateCancelCause.deadline) ++byDeadline;
                ++taken;
            }
            namedCheck(MonoTime.currTime < deadline, "tracked torture drain");
        }
        namedCheck(park.live == 0, "tracked torture live reaches zero");
        atomicStore!(MemoryOrder.rel)(stop, 1u);
        canceller.join();
        park.destroy();
    }
    foreach (id; 0 .. roots)
        namedCheck(atomicLoad(requested[id]) == 0 || status[id] != PrivateOutcomeStatus.completed,
            "tracked torture requested never completes");
    namedCheck(atomicLoad(tortureDtors) == atomicLoad(tortureSpawned), "tracked torture destroyed exactly once");
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "tracked torture allocation balance");
    namedCheck(byStatus[PrivateOutcomeStatus.failed] != 0 && byStatus[PrivateOutcomeStatus.cancelled] != 0
        && byStatus[PrivateOutcomeStatus.completed] != 0 && byDeadline != 0, "tracked torture exercised every status");
    writeln("tracked torture: ", roots, " roots (", byStatus[PrivateOutcomeStatus.completed], " completed, ",
        byStatus[PrivateOutcomeStatus.failed], " failed, ", byStatus[PrivateOutcomeStatus.cancelled], " cancelled, ",
        byDeadline, " by deadline; ", cancelAlls, " cancelAll), ", atomicLoad(tortureSpawned), " actors, ",
        atomicLoad(tortureTruncated), " truncated joined waves");
}

void phaseRootTracking()
{
    version (AntfarmActorTestHooks)
    {
        rootTrackingT1();
        rootTrackingT2();
    }
    rootTrackingT3();
    rootTrackingT4();
    rootTrackingT5();
    rootTrackingT6!(PrivateRootReclamation.emitter)();
    rootTrackingT6!(PrivateRootReclamation.consumer)();
    rootTrackingT7();
    rootTrackingT8();
    writeln("PASS private root tracking T1-T8");
    version (TSan) trackedTorture(300, 23);
    else trackedTorture(3000, 23);
    writeln("PASS private tracked torture");
}

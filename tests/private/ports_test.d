module ports_test;

import private_common;
import core_test : State, repeat, Park;
import antfarm.actors;
import antfarm;
import core.atomic;
import core.stdc.stdio : fprintf, stderr;
import core.stdc.stdlib : free;
import core.thread : Thread;
import core.time : MonoTime;
import std.algorithm.searching : canFind;
import std.stdio : writeln;

// ===========================================================================
// Typed result ports (E2 slice 1), design §8: T1-T8, D1-D2.
// ===========================================================================
struct PMember { uint index, wave; }
ulong portsTag(scope ref PrivateBorrow!PMember m, scope ref PrivateContext) nothrow @nogc @system
{ return portsValue(++m.value.wave, m.value.index); }
void portsTouch(scope ref PrivateBorrow!PMember m, scope ref PrivateContext) nothrow @nogc @system
{ ++m.value.wave; }

// ---- T8: compile-time contract and layout ------------------------------------
struct PItem { ulong input; }
struct PNotPod { int x; this(this) {} }
struct PWide { ulong[16] words; }
version (assert) enum pWideStorage = PWide.sizeof + 1;
else enum pWideStorage = PWide.sizeof;
version (assert) enum ulongStorage = ulong.sizeof + 1;
else enum ulongStorage = ulong.sizeof;
ulong pSquare(scope ref PrivateBorrow!PItem, scope ref PrivateContext) nothrow @nogc @system { return 0; }
void pVoidOp(scope ref PrivateBorrow!PItem, scope ref PrivateContext) nothrow @nogc @system {}
uint pWrongType(scope ref PrivateBorrow!PItem, scope ref PrivateContext) nothrow @nogc @system { return 0; }
void pVoidNotNothrow(scope ref PrivateBorrow!PItem, scope ref PrivateContext) @nogc @system {}
void pVoidNotNogc(scope ref PrivateBorrow!PItem, scope ref PrivateContext) nothrow @system {}
ulong pNotNothrow(scope ref PrivateBorrow!PItem, scope ref PrivateContext) @system { return 0; }
alias PVoidCohort = PrivateChildPark!PItem;
alias PUlongCohort = PrivateChildPark!(PItem, ulong);
static assert(is(PVoidCohort == PrivateChildPark!(PItem, void)));
static assert(!PVoidCohort.hasResults && PUlongCohort.hasResults);
static assert(!__traits(compiles, PrivateChildPark!(PItem, const ulong)));
static assert(!__traits(compiles, PrivateChildPark!(PItem, immutable ulong)));
static assert(!__traits(compiles, PrivateChildPark!(PItem, shared ulong)));
static assert(!__traits(compiles, PrivateChildPark!(PItem, shared const ulong)));
static assert(!__traits(compiles, PrivateChildPark!(PItem, inout ulong)));
static assert(!__traits(compiles, PrivateChildPark!(PItem, PNotPod)));       // non-POD R
static assert(__traits(compiles, PrivateChildPark!(PNotPod, ulong)));
static assert(__traits(compiles, PrivateChildPark!(PItem, PWide)));          // POD aggregate R
static assert(!__traits(hasMember, PVoidCohort, "results"));                 // absent on a void cohort
static assert(__traits(hasMember, PUlongCohort, "results"));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c) => p.results(c)));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c) => p.start!pSquare(c)));      // R op, void cohort
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c) => p.startFinal!pSquare(c)));
static assert(!__traits(compiles, (PUlongCohort* p, ref PrivateContext c) => p.start!pWrongType(c)));  // wrong return type
static assert(!__traits(compiles, (PUlongCohort* p, ref PrivateContext c) => p.startFinal!pWrongType(c)));
static assert(!__traits(compiles, (PUlongCohort* p, ref PrivateContext c) => p.start!pNotNothrow(c)));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c) => p.start!pVoidNotNothrow(c)));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c) => p.start!pVoidNotNogc(c)));
static assert(!__traits(compiles, (PUlongCohort* p, ref PrivateContext c) => p.start!pVoidNotNothrow(c)));
static assert(!__traits(compiles, (PUlongCohort* p, ref PrivateContext c) => p.start!pVoidNotNogc(c)));
static assert(!__traits(compiles,
    (PrivateChildPark!(PItem, uint)* p, ref PrivateContext c) => p.start!pSquare(c)));                  // R mismatch
static assert(__traits(compiles, (PUlongCohort* p, ref PrivateContext c) => p.start!pVoidOp(c)));      // void op on result cohort
static assert(__traits(compiles, (PUlongCohort* p, ref PrivateContext c) => p.start!pSquare(c)));
static assert(__traits(compiles, (PUlongCohort* p, ref PrivateContext c) => p.startFinal!pSquare(c)));
static assert(__traits(compiles, (PVoidCohort* p, ref PrivateContext c) => p.start!pVoidOp(c)));       // unchanged today
static assert(is(typeof(PrivateContext.init.createChildren!PItem(1)) == PVoidCohort*));
static assert(is(typeof(PrivateContext.init.createChildren!(PItem, ulong)(1)) == PUlongCohort*));
static assert(is(typeof(PrivateContext.init.createChildren!(PItem, ulong)(1, 2)) == PUlongCohort*));
static assert(!__traits(compiles, PrivateContext.init.createChildren!(PItem, PNotPod)(1)));
static if (size_t.sizeof == 8)
{
    static assert(PVoidCohort.sizeof == 256);
    version (assert) static assert(PrivateRootPark!(State, repeat).sizeof == 216);
    else static assert(PrivateRootPark!(State, repeat).sizeof == 208);
}
static assert(PUlongCohort.sizeof == PVoidCohort.sizeof + 2 * size_t.sizeof);
static assert(PrivateChildPark!(PItem, ubyte).sizeof == PVoidCohort.sizeof + 2 * size_t.sizeof);
static assert(PrivateChildPark!(PItem, PWide).sizeof == PVoidCohort.sizeof + 2 * size_t.sizeof);
static assert(PrivateChildPark!(PItem, PWide).alignof == PVoidCohort.alignof);

// E2-2 compile-time contract: the options overload and subset API follow the same type rules as start.
static assert(is(typeof(PrivateContext.init.createChildren!PItem(1, PrivateCohortOptions(0, true))) == PVoidCohort*));
static assert(is(typeof(PrivateContext.init.createChildren!(PItem, ulong)(1, PrivateCohortOptions(3, true))) == PUlongCohort*));
static assert(!__traits(compiles, PrivateContext.init.createChildren!(PItem, PNotPod)(1, PrivateCohortOptions(0, true))));
static assert(PrivateCohortOptions.init.batchLimit == 0 && !PrivateCohortOptions.init.subsets);
static assert(is(typeof({ PVoidCohort* p; PrivateContext c; return p.subsetMembers(c); }()) == const(uint)[]));
static assert(__traits(compiles, (PVoidCohort* p, ref PrivateContext c, const(uint)[] m) => p.startSubset!pVoidOp(c, m)));
static assert(__traits(compiles, (PVoidCohort* p, ref PrivateContext c, uint[] m) => p.startSubset!pVoidOp(c, m)));
static assert(__traits(compiles, (PUlongCohort* p, ref PrivateContext c, const(uint)[] m) => p.startSubset!pSquare(c, m)));
static assert(__traits(compiles, (PUlongCohort* p, ref PrivateContext c, const(uint)[] m) => p.startSubset!pVoidOp(c, m)));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c, const(uint)[] m) => p.startSubset!pSquare(c, m)));
static assert(!__traits(compiles, (PUlongCohort* p, ref PrivateContext c, const(uint)[] m) => p.startSubset!pWrongType(c, m)));
static assert(!__traits(compiles, (PUlongCohort* p, ref PrivateContext c, const(uint)[] m) => p.startSubset!pNotNothrow(c, m)));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c, const(uint)[] m) => p.startSubset!pVoidNotNothrow(c, m)));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c, const(uint)[] m) => p.startSubset!pVoidNotNogc(c, m)));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c, const(ulong)[] m) => p.startSubset!pVoidOp(c, m)));
static assert(!__traits(compiles, (PVoidCohort* p, ref PrivateContext c) => p.startSubset!pVoidOp(c)));
static assert(!__traits(hasMember, PVoidCohort, "startFinalSubset"));

// ---- T1: ports-basic ------------------------------------------------------------
struct PBasic { PrivateChildPark!(PMember, ulong)* c; uint phase; size_t n; shared ulong* done; }
PrivateRootDisposition portsBasicStep(scope ref PrivateBorrow!PBasic b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto s = &b.value();
    switch (s.phase++)
    {
        case 0:
            s.c = ctx.createChildren!(PMember, ulong)(s.n, 64);
            namedCheck(s.c !is null, "ports basic create");
            namedCheck(s.c.finished(ctx), "ports basic idle before first wave");
            namedCheck(s.c.results(ctx).length == 0, "ports results empty before the first wave");
            namedCheck(s.c.start!portsTag(ctx) == PrivateStartResult.empty, "ports basic empty start");
            namedCheck(s.c.results(ctx).length == 0, "ports results still empty after empty start");
            foreach (i; 0 .. s.n - 1)
                namedCheck(s.c.spawn(ctx, PMember(cast(uint) i)) == PrivateSpawnResult.spawned, "ports basic spawn");
            namedCheck(s.c.results(ctx).length == 0, "ports spawn alone produces no results");
            namedCheck(s.c.start!portsTag(ctx) == PrivateStartResult.started, "ports basic wave 1");
            return PrivateRootDisposition.waitChildren;
        case 1:
        {
            auto r = s.c.results(ctx); // waitChildren resumption read
            namedCheck(r.length == s.n - 1, "ports wave 1 length");
            foreach (i, v; r) namedCheck(v == portsValue(1, i), "ports wave 1 tag");
            namedCheck(s.c.spawn(ctx, PMember(cast(uint) (s.n - 1), 1)) == PrivateSpawnResult.spawned, "ports late spawn");
            namedCheck(s.c.spawn(ctx, PMember.init) == PrivateSpawnResult.capacityFull, "ports cohort full");
            namedCheck(s.c.results(ctx).length == s.n - 1, "ports late spawn keeps result length");
            namedCheck(s.c.start!portsTag(ctx) == PrivateStartResult.started, "ports basic wave 2");
            return PrivateRootDisposition.again; // continue on the polling path
        }
        case 2:
        {
            if (!s.c.finished(ctx)) { --s.phase; return PrivateRootDisposition.again; }
            auto r = s.c.results(ctx);
            namedCheck(r.length == s.n, "ports wave 2 length includes the late member");
            foreach (i, v; r) namedCheck(v == portsValue(2, i), "ports wave 2 tag");
            namedCheck(s.c.start!portsTouch(ctx) == PrivateStartResult.started, "ports basic void wave");
            return PrivateRootDisposition.waitChildren;
        }
        case 3:
            namedCheck(s.c.results(ctx).length == 0, "ports void wave clears results");
            namedCheck(s.c.startFinal!portsTag(ctx) == PrivateStartResult.started, "ports basic final wave");
            return PrivateRootDisposition.waitChildren;
        case 4:
        {
            auto r = s.c.results(ctx);
            namedCheck(r.length == s.n, "ports final wave results survive retirement");
            foreach (i, v; r) namedCheck(v == portsValue(4, i), "ports final wave tag");
            namedCheck(s.c.start!portsTag(ctx) == PrivateStartResult.empty, "ports start after final is empty");
            namedCheck(s.c.results(ctx).length == s.n, "ports empty start keeps results");
            namedCheck(s.c.spawn(ctx, PMember(0)) == PrivateSpawnResult.spawned, "ports refill after final");
            namedCheck(s.c.results(ctx).length == s.n, "ports refill spawn keeps results");
            namedCheck(s.c.start!portsTag(ctx) == PrivateStartResult.started, "ports basic refill wave");
            return PrivateRootDisposition.waitChildren;
        }
        case 5:
        {
            auto r = s.c.results(ctx);
            namedCheck(r.length == 1 && r[0] == portsValue(1, 0), "ports refill wave result replaces old results");
            atomicFetchAdd(*s.done, 1UL); // roots finish on different consumers
            return PrivateRootDisposition.finish;
        }
        default:
            namedCheck(false, "ports basic phases");
            return PrivateRootDisposition.finish;
    }
}

void portsBasic(PrivateRootReclamation reclaim)()
{
    Counts counts;
    auto rig = InlineRig.open(2, 8, 4, 0, 0, 1, 8192);
    scope(exit) rig.close();
    auto workers = new Workers(rig.farm, 3);
    scope(exit) workers.join();
    auto park = PrivateRootPark!(PBasic, portsBasicStep, reclaim).create(rig.farm, 3, 2, policy(counts));
    check(park !is null);
    shared ulong done;
    foreach (n; [2UL, 5, 67]) // 67 > the child limit 64: several tables per wave
        check(park.spawn(PBasic(null, 0, n, &done)) == PrivateSpawnResult.spawned);
    rig.drain(park, "ports basic timeout");
    namedCheck(atomicLoad(done) == 3, "ports basic all roots completed");
    park.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "ports basic allocation balance");
}

// ---- shared control for the single-cohort polling tests (T2, T4) -----------------------
struct PtControl
{
    shared uint observeBusy, busySeen;
    shared ulong writerTid;
    ulong readerTid;
    uint calls, reads;
    bool sameConsumerOk;
}
struct PtMember { PtControl* ctl; uint index, wave; }
ulong ptTag(scope ref PrivateBorrow!PtMember m, scope ref PrivateContext) nothrow @nogc @system
{
    atomicStore!(MemoryOrder.raw)(m.value.ctl.writerTid, portsThreadId());
    return portsValue(++m.value.wave, m.value.index);
}
struct PtRoot { PrivateChildPark!(PtMember, ulong)* c; PtControl* ctl; }
enum ptMembers = 3;
PrivateRootDisposition ptStep(scope ref PrivateBorrow!PtRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto k = b.value.ctl;
    ++k.calls;
    if (b.value.c is null)
    {
        b.value.c = ctx.createChildren!(PtMember, ulong)(ptMembers);
        namedCheck(b.value.c !is null, "ports poll create");
        foreach (i; 0 .. ptMembers)
            namedCheck(b.value.c.spawn(ctx, PtMember(k, cast(uint) i)) == PrivateSpawnResult.spawned, "ports poll spawn");
        namedCheck(b.value.c.start!ptTag(ctx) == PrivateStartResult.started, "ports poll start");
        return PrivateRootDisposition.again;
    }
    if (!b.value.c.finished(ctx))
    {
        if (atomicLoad!(MemoryOrder.raw)(k.observeBusy) != 0) atomicStore!(MemoryOrder.raw)(k.busySeen, 1u);
        return PrivateRootDisposition.again;
    }
    auto r = b.value.c.results(ctx);
    namedCheck(r.length == ptMembers, "ports poll result length");
    foreach (i, v; r) namedCheck(v == portsValue(1, i), "ports poll joined tagged slot");
    immutable writer = atomicLoad!(MemoryOrder.raw)(k.writerTid);
    namedCheck(writer != 0 && (k.sameConsumerOk || writer != portsThreadId()),
        "ports poll reader is not the writer's consumer");
    k.readerTid = portsThreadId();
    ++k.reads;
    return PrivateRootDisposition.finish;
}

version (AntfarmActorTestHooks)
{
    // ---- T2: ports-poll-visibility (TSan, deterministic) --------------------------------
    void portsPollVisibility()
    {
        Counts counts;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        PtControl c;
        auto park = PrivateRootPark!(PtRoot, ptStep).create(rig.farm, 1, 256, policy(counts));
        check(park !is null);
        check(park.spawn(PtRoot(null, &c)) == PrivateSpawnResult.spawned);
        check(park.pump(rig.token) == 1);
        rig.consumeAll();
        PrivateHookControl hook;
        hook.point = ActorTestPoint.privateWaveBeforeIdlePublish;
        hook.armed = 1;
        privateControl = &hook;
        setActorTestHook(&privateHook);
        shared uint ready, go, leave;
        auto worker = new Thread({
            ConsumerView other;
            check(other.subscribe(rig.farm) >= 0);
            scope(exit) other.unsubscribe();
            atomicStore!(MemoryOrder.raw)(ready, 1u);
            awaitRaw(go, 1u, "ports poll worker go timeout");
            auto deadline = MonoTime.currTime + hangTimeout;
            while (atomicLoad!(MemoryOrder.raw)(hook.arrived) == 0)
            {
                other.consumeNext();
                namedCheck(MonoTime.currTime < deadline, "ports poll child claim timeout");
            }
            other.unsubscribe();
            awaitRaw(leave, 1u, "ports poll worker leave timeout");
        });
        worker.start();
        awaitRaw(ready, 1u, "ports poll worker ready");
        namedCheck(park.pump(rig.token) == 1, "ports poll polling root admission");
        atomicStore!(MemoryOrder.raw)(go, 1u);
        awaitRaw(hook.arrived, 1u, "ports poll final-credit hook");
        atomicStore!(MemoryOrder.raw)(c.observeBusy, 1u);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (atomicLoad!(MemoryOrder.raw)(c.busySeen) == 0)
        {
            rig.view.consumeNext();
            namedCheck(MonoTime.currTime < deadline, "ports poll busy observation timeout");
        }
        namedCheck(c.reads == 0, "ports poll has not read before release");
        atomicStore!(MemoryOrder.raw)(c.observeBusy, 0u);
        atomicStore!(MemoryOrder.raw)(hook.release, 1u);
        rig.drain(park, "ports poll completion timeout");
        namedCheck(c.reads == 1 && c.readerTid == portsThreadId(), "ports poll read on the root's consumer");
        park.destroy();
        atomicStore!(MemoryOrder.raw)(leave, 1u);
        worker.join();
        setActorTestHook(null);
        privateControl = null;
        namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "ports poll allocation balance");
    }
}

// ---- T3: ports-wait-visibility (TSan, deterministic) ------------------------------------------
struct PwControl
{
    uint calls;
    shared uint inCall, childArrived, childGo, rootArrived, rootGo, ran, workerDone;
    shared ulong[3] tid; // leaf, nested member, grandchild leaf
    bool holdRoot, holdLeaf;
}
struct PwLeaf { PwControl* c; uint index, wave, tidSlot; bool hold; }
ulong pwLeaf(scope ref PrivateBorrow!PwLeaf b, scope ref PrivateContext) nothrow @nogc @system
{
    auto c = b.value.c;
    if (b.value.hold)
    {
        atomicStore!(MemoryOrder.raw)(c.childArrived, 1u);
        awaitRaw(c.childGo, 1u, "ports wait child barrier");
    }
    atomicStore!(MemoryOrder.raw)(c.tid[b.value.tidSlot], portsThreadId());
    atomicFetchAdd!(MemoryOrder.raw)(c.ran, 1u);
    return portsValue(++b.value.wave, b.value.index);
}
struct PwNested { PwControl* c; PrivateChildPark!(PwLeaf, ulong)* leaves; uint wave; }
ulong pwNested(scope ref PrivateBorrow!PwNested b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto c = b.value.c;
    auto p = ctx.createChildren!(PwLeaf, ulong)(1);
    namedCheck(p !is null, "ports wait grandchild create");
    b.value.leaves = p;
    namedCheck(p.spawn(ctx, PwLeaf(c, 7, 0, 2, false)) == PrivateSpawnResult.spawned, "ports wait grandchild spawn");
    namedCheck(p.startFinal!pwLeaf(ctx) == PrivateStartResult.started, "ports wait grandchild start");
    atomicStore!(MemoryOrder.raw)(c.tid[1], portsThreadId());
    atomicFetchAdd!(MemoryOrder.raw)(c.ran, 1u);
    return portsValue(++b.value.wave, 5);
}
ulong pwFold(scope ref PrivateBorrow!PwNested b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto r = b.value.leaves.results(ctx);
    namedCheck(r.length == 1 && r[0] == portsValue(1, 7), "ports wait grandchild slot visible to the fold");
    return portsValue(++b.value.wave, 6);
}
struct PwRoot
{
    PwControl* c;
    PrivateChildPark!(PwLeaf, ulong)* first;
    PrivateChildPark!(PwNested, ulong)* second;
}
PrivateRootDisposition pwStep(scope ref PrivateBorrow!PwRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto c = b.value.c;
    namedCheck(atomicFetchAdd!(MemoryOrder.raw)(c.inCall, 1u) == 0, "ports wait no concurrent root dispatch");
    scope(exit) atomicFetchSub!(MemoryOrder.raw)(c.inCall, 1u);
    switch (++c.calls)
    {
        case 1:
            b.value.first = ctx.createChildren!(PwLeaf, ulong)(1);
            b.value.second = ctx.createChildren!(PwNested, ulong)(1);
            namedCheck(b.value.first !is null && b.value.second !is null, "ports wait cohorts");
            namedCheck(b.value.first.spawn(ctx, PwLeaf(c, 0, 0, 0, c.holdLeaf)) == PrivateSpawnResult.spawned, "ports wait leaf spawn");
            namedCheck(b.value.second.spawn(ctx, PwNested(c)) == PrivateSpawnResult.spawned, "ports wait nested spawn");
            namedCheck(b.value.first.start!pwLeaf(ctx) == PrivateStartResult.started, "ports wait first start");
            namedCheck(b.value.second.start!pwNested(ctx) == PrivateStartResult.started, "ports wait second start");
            if (c.holdRoot)
            {
                atomicStore!(MemoryOrder.raw)(c.rootArrived, 1u);
                awaitRaw(c.rootGo, 1u, "ports wait callback barrier");
            }
            return PrivateRootDisposition.waitChildren;
        case 2:
        {
            auto first = b.value.first.results(ctx);
            auto second = b.value.second.results(ctx);
            namedCheck(first.length == 1 && first[0] == portsValue(1, 0), "ports wait joined direct result");
            namedCheck(second.length == 1 && second[0] == portsValue(1, 5), "ports wait joined nested member result");
            foreach (i; 0 .. 3)
            {
                immutable writer = atomicLoad!(MemoryOrder.raw)(c.tid[i]);
                namedCheck(writer != 0 && writer != portsThreadId(), "ports wait root resumed on a consumer that wrote nothing");
            }
            namedCheck(b.value.second.startFinal!pwFold(ctx) == PrivateStartResult.started, "ports wait fold start");
            return PrivateRootDisposition.waitChildren;
        }
        case 3:
        {
            auto second = b.value.second.results(ctx);
            namedCheck(second.length == 1 && second[0] == portsValue(2, 6), "ports wait fold result");
            auto first = b.value.first.results(ctx);
            namedCheck(first.length == 1 && first[0] == portsValue(1, 0), "ports wait untouched cohort keeps results");
            return PrivateRootDisposition.finish;
        }
        default:
            namedCheck(false, "ports wait exactly three root calls");
            return PrivateRootDisposition.finish;
    }
}

version (AntfarmActorTestHooks)
{
    void portsWaitVisibility(bool beforeCustody)
    {
        Counts counts;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        PwControl c;
        c.holdRoot = beforeCustody;
        c.holdLeaf = !beforeCustody;
        auto park = PrivateRootPark!(PwRoot, pwStep).create(rig.farm, 1, 1, policy(counts));
        check(park !is null);
        check(park.spawn(PwRoot(&c)) == PrivateSpawnResult.spawned);
        PrivateHookControl hook;
        hook.point = ActorTestPoint.privateRootCreditBeforeRelease;
        privateControl = &hook;
        setActorTestHook(&privateHook);
        scope(exit) { setActorTestHook(null); privateControl = null; }
        shared uint ready, go, leave;
        auto worker = new Thread({
            ConsumerView other;
            check(other.subscribe(rig.farm) >= 0);
            scope(exit) other.unsubscribe();
            atomicStore!(MemoryOrder.raw)(ready, 1u);
            awaitRaw(go, 1u, "ports wait worker go");
            auto deadline = MonoTime.currTime + hangTimeout;
            if (beforeCustody)
                while (atomicLoad!(MemoryOrder.raw)(leave) == 0) other.consumeNext();
            else
            {
                while (atomicLoad!(MemoryOrder.raw)(c.ran) < 3)
                {
                    other.consumeNext();
                    namedCheck(MonoTime.currTime < deadline, "ports wait worker progress");
                }
                atomicStore!(MemoryOrder.raw)(c.workerDone, 1u);
                awaitRaw(leave, 1u, "ports wait worker leave");
            }
        });
        auto deadline = MonoTime.currTime + hangTimeout;
        if (beforeCustody)
        {
            worker.start(); awaitRaw(ready, 1u, "ports wait worker ready");
            namedCheck(park.pump(rig.token) == 1, "ports wait root published");
            atomicStore!(MemoryOrder.raw)(go, 1u);
            awaitRaw(c.rootArrived, 1u, "ports wait root callback held");
            while (atomicLoad!(MemoryOrder.raw)(hook.calls) < 2)
            {
                namedCheck(park.pump(rig.token) == 0, "ports wait no root requeue before table join");
                rig.consumeAll();
                namedCheck(MonoTime.currTime < deadline, "ports wait both waves joined before custody");
            }
            atomicStore!(MemoryOrder.raw)(c.rootGo, 1u);
            while (park.live)
            {
                park.pump(rig.token); // this consumer never consumes again
                namedCheck(MonoTime.currTime < deadline, "ports wait completion deadline");
            }
        }
        else
        {
            namedCheck(park.pump(rig.token) == 1, "ports wait root published");
            rig.consumeAll();
            namedCheck(c.calls == 1, "ports wait first callback ran here");
            worker.start(); awaitRaw(ready, 1u, "ports wait worker ready");
            namedCheck(park.pump(rig.token) == 0, "ports wait custody released, waves published, no root ready");
            namedCheck(atomicLoad!(MemoryOrder.raw)(hook.calls) == 1, "ports wait only custody released before child join");
            atomicStore!(MemoryOrder.raw)(go, 1u);
            awaitRaw(c.childArrived, 1u, "ports wait leaf held on the worker");
            atomicStore!(MemoryOrder.raw)(c.childGo, 1u);
            while (atomicLoad!(MemoryOrder.raw)(c.workerDone) == 0)
            {
                park.pump(rig.token); // emits the grandchild wave for the worker
                namedCheck(MonoTime.currTime < deadline, "ports wait worker finished its operations");
            }
            rig.drain(park, "ports wait completion deadline");
        }
        namedCheck(c.calls == 3, "ports wait exactly three root calls");
        park.destroy();
        atomicStore!(MemoryOrder.raw)(leave, 1u);
        worker.join();
        namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "ports wait allocation balance");
    }

    // ---- T4: ports-late-tail (TSan, deterministic) ----------------------------------------
    void portsLateTail(PrivateRootReclamation reclaim)()
    {
        Counts counts;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        PtControl c;
        auto park = PrivateRootPark!(PtRoot, ptStep, reclaim).create(rig.farm, 1, 256, policy(counts));
        check(park !is null);
        check(park.spawn(PtRoot(null, &c)) == PrivateSpawnResult.spawned);
        check(park.pump(rig.token) == 1);
        rig.consumeAll();
        PrivateHookControl hook;
        hook.point = ActorTestPoint.privateRootAfterIdleBeforeCredit;
        hook.armed = 1;
        privateControl = &hook;
        setActorTestHook(&privateHook);
        shared uint ready, go, leave;
        auto worker = new Thread({
            ConsumerView other;
            check(other.subscribe(rig.farm) >= 0);
            scope(exit) other.unsubscribe();
            atomicStore!(MemoryOrder.raw)(ready, 1u);
            awaitRaw(go, 1u, "ports tail worker go");
            while (atomicLoad!(MemoryOrder.raw)(leave) == 0) other.consumeNext();
        });
        worker.start();
        awaitRaw(ready, 1u, "ports tail worker ready");
        check(park.pump(rig.token) == 1);
        immutable freedBefore = atomicLoad(counts.freed);
        atomicStore!(MemoryOrder.raw)(go, 1u);
        awaitRaw(hook.arrived, 1u, "ports tail idle tail paused");
        rig.consumeAll();
        park.poll();
        namedCheck(c.reads == 1 && c.calls == 2, "ports tail parent read results after idle");
        namedCheck(atomicLoad(counts.freed) >= freedBefore + 6, "ports tail cohort and slots freed before the tail credit");
        namedCheck(park.live == 1, "ports tail Entry pinned past cohort disposal");
        namedCheck(park.spawn(PtRoot(null, &c)) == PrivateSpawnResult.capacityFull, "ports tail no premature reuse");
        atomicStore!(MemoryOrder.raw)(hook.release, 1u);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            park.poll();
            namedCheck(MonoTime.currTime < deadline, "ports tail completion");
        }
        PtControl again;
        again.sameConsumerOk = true;
        check(park.spawn(PtRoot(null, &again)) == PrivateSpawnResult.spawned);
        rig.drain(park, "ports tail reused completion");
        namedCheck(again.reads == 1, "ports tail reused root read results");
        park.destroy();
        atomicStore!(MemoryOrder.raw)(leave, 1u);
        worker.join();
        setActorTestHook(null);
        privateControl = null;
        namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "ports tail allocation balance");
    }
}

// ---- T5: ports-large-cohort ----------------------------------------------------------------------
struct PlControl { size_t count, limit; ulong* ran; uint completed, busy; }
struct PlMember { uint index, wave; ulong* ran; }
ulong plOp(scope ref PrivateBorrow!PlMember m, scope ref PrivateContext) nothrow @nogc @system
{
    ++m.value.ran[m.value.index];
    return portsValue(++m.value.wave, m.value.index);
}
struct PlRoot { PrivateChildPark!(PlMember, ulong)* c; PlControl* ctl; uint phase; }
PrivateRootDisposition plStep(scope ref PrivateBorrow!PlRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto k = b.value.ctl;
    if (b.value.c is null)
    {
        b.value.c = ctx.createChildren!(PlMember, ulong)(k.count, k.limit);
        namedCheck(b.value.c !is null, "ports large create");
        foreach (i; 0 .. k.count)
            namedCheck(b.value.c.spawn(ctx, PlMember(cast(uint) i, 0, k.ran)) == PrivateSpawnResult.spawned, "ports large spawn");
        namedCheck(b.value.c.start!plOp(ctx) == PrivateStartResult.started, "ports large first start");
        b.value.phase = 1;
        return PrivateRootDisposition.again;
    }
    if (!b.value.c.finished(ctx))
    {
        ++k.busy;
        return PrivateRootDisposition.again;
    }
    immutable wave = b.value.phase;
    auto r = b.value.c.results(ctx);
    namedCheck(r.length == k.count, "ports large result length");
    foreach (i, v; r)
    {
        namedCheck(v == portsValue(wave, i), "ports large generation/index tag");
        namedCheck(k.ran[i] == wave, "ports large exactly once per wave");
    }
    k.completed = wave;
    if (wave == 4) return PrivateRootDisposition.finish;
    auto result = wave == 3 ? b.value.c.startFinal!plOp(ctx) : b.value.c.start!plOp(ctx);
    namedCheck(result == PrivateStartResult.started, "ports large reuse start");
    ++b.value.phase;
    return PrivateRootDisposition.again;
}

void portsLargeCohort(size_t count, size_t limit)
{
    Counts counts;
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 265);
    scope(exit) rig.close();
    auto ran = new ulong[count];
    PlControl control = PlControl(count, limit, ran.ptr);
    auto parent = PrivateRootPark!(PlRoot, plStep).create(rig.farm, 1, 256, policy(counts));
    check(parent !is null);
    check(parent.spawn(PlRoot(null, &control)) == PrivateSpawnResult.spawned);
    check(parent.pump(rig.token) == 1);
    rig.consumeAll();

    enum fillCount = 300000;
    auto fillResults = fillerSlots(fillCount); scope(exit) free(fillResults.ptr);
    auto filler = Park.create(rig.farm, fillCount, 256);
    check(filler !is null);
    foreach (i; 0 .. fillCount) check(filler.spawn(State(fillResults.ptr + i, 1, 0)) == PrivateSpawnResult.spawned);
    size_t admitted;
    auto deadline = MonoTime.currTime + hangTimeout;
    while (true)
    {
        auto n = filler.pump(rig.token);
        if (n == 0) break;
        admitted += n;
        namedCheck(MonoTime.currTime < deadline, "ports large prefill timeout");
    }
    namedCheck(admitted > 0 && admitted < fillCount, "ports large Farm prefilled");
    version (AntfarmActorTestHooks)
    {
        PrivateHookControl hook;
        privateControl = &hook;
        setActorTestHook(&privateHook);
        namedCheck(parent.pump(rig.token) == 0, "ports large full Farm rejects child and polling root tables");
        namedCheck(atomicLoad!(MemoryOrder.raw)(hook.creditCalls) == 1, "ports large zero admission credit released");
        setActorTestHook(null);
        privateControl = null;
    }
    else namedCheck(parent.pump(rig.token) == 0, "ports large full Farm rejects child and polling root tables");
    foreach (v; ran) namedCheck(v == 0, "ports large zero admission invokes no child");
    while (filler.live)
    {
        rig.consumeAll();
        filler.pump(rig.token);
        namedCheck(MonoTime.currTime < deadline, "ports large prefill drain timeout");
    }
    filler.destroy();
    namedCheck(parent.pump(rig.token) == 1, "ports large partial child admission after quota refresh");
    rig.consumeAll();
    size_t prefix;
    foreach (v; ran) { namedCheck(v <= 1, "ports large partial prefix no duplicates"); prefix += v; }
    namedCheck(prefix > 0 && prefix < count && prefix <= limit, "ports large first table bounded by the child limit");
    if (limit == 256) namedCheck(prefix < limit, "ports large quota admits a strict prefix");
    namedCheck(control.completed == 0 && control.busy > 0, "ports large partial wave stays active");
    rig.drain(parent, "ports large retry timeout");
    namedCheck(control.completed == 4, "ports large three waves plus final");
    foreach (v; ran) namedCheck(v == 4, "ports large every member dispatched four times");
    parent.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "ports large allocation balance");
}

void portsLargeCohorts()
{
    foreach (count; [257UL, 513, 1025])
        foreach (limit; [1UL, 64, 256])
        {
            version (TSan) if (limit == 1 && count > 257) continue;
            portsLargeCohort(count, limit);
        }
}

// ---- T6: ports-nested ------------------------------------------------------------------------------
enum n3Top = 3, n3Mid = 4, n3Leaf = 5;
ulong n3LeafOf(size_t mid, size_t k) pure nothrow @nogc @safe { return mid * n3Leaf + k + 1; }
ulong n3MidSum(size_t mid) pure nothrow @nogc @safe
{ ulong s; foreach (k; 0 .. n3Leaf) s += n3LeafOf(mid, k); return s; }
ulong n3TopSum(size_t top) pure nothrow @nogc @safe
{ ulong s; foreach (j; 0 .. n3Mid) s += n3MidSum(top * n3Mid + j); return s; }
struct N3Leaf { ulong value; }
ulong n3LeafValue(scope ref PrivateBorrow!N3Leaf b, scope ref PrivateContext) nothrow @nogc @system
{ return b.value.value; }
struct N3Mid { PrivateChildPark!(N3Leaf, ulong)* leaves; uint id, wave; }
ulong n3MidLaunch(scope ref PrivateBorrow!N3Mid b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    b.value.leaves = ctx.createChildren!(N3Leaf, ulong)(n3Leaf);
    namedCheck(b.value.leaves !is null, "ports nested leaf cohort");
    foreach (k; 0 .. n3Leaf)
        namedCheck(b.value.leaves.spawn(ctx, N3Leaf(n3LeafOf(b.value.id, k))) == PrivateSpawnResult.spawned, "ports nested leaf spawn");
    namedCheck(b.value.leaves.startFinal!n3LeafValue(ctx) == PrivateStartResult.started, "ports nested leaf wave");
    return portsValue(++b.value.wave, b.value.id);
}
ulong n3MidFold(scope ref PrivateBorrow!N3Mid b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto r = b.value.leaves.results(ctx);
    namedCheck(r.length == n3Leaf, "ports nested L2 fold length");
    ulong sum;
    foreach (k, v; r) { namedCheck(v == n3LeafOf(b.value.id, k), "ports nested L3 value and order"); sum += v; }
    return sum;
}
struct N3Top { PrivateChildPark!(N3Mid, ulong)* mids; uint id, wave; }
ulong n3TopLaunch(scope ref PrivateBorrow!N3Top b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    b.value.mids = ctx.createChildren!(N3Mid, ulong)(n3Mid);
    namedCheck(b.value.mids !is null, "ports nested mid cohort");
    foreach (j; 0 .. n3Mid)
        namedCheck(b.value.mids.spawn(ctx, N3Mid(null, cast(uint) (b.value.id * n3Mid + j))) == PrivateSpawnResult.spawned, "ports nested mid spawn");
    namedCheck(b.value.mids.start!n3MidLaunch(ctx) == PrivateStartResult.started, "ports nested mid wave");
    return portsValue(++b.value.wave, b.value.id);
}
ulong n3TopFoldMids(scope ref PrivateBorrow!N3Top b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto r = b.value.mids.results(ctx);
    namedCheck(r.length == n3Mid, "ports nested L2 wave 1 results visible");
    foreach (j, v; r) namedCheck(v == portsValue(1, b.value.id * n3Mid + j), "ports nested L2 wave 1 tag");
    namedCheck(b.value.mids.startFinal!n3MidFold(ctx) == PrivateStartResult.started, "ports nested final fold wave");
    return portsValue(++b.value.wave, b.value.id);
}
ulong n3TopRead(scope ref PrivateBorrow!N3Top b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto r = b.value.mids.results(ctx);
    namedCheck(r.length == n3Mid, "ports nested L1 read length");
    ulong sum;
    foreach (j, v; r) { namedCheck(v == n3MidSum(b.value.id * n3Mid + j), "ports nested L2 fold value"); sum += v; }
    return sum;
}
struct N3Root { PrivateChildPark!(N3Top, ulong)* tops; uint phase; shared ulong* total; }
PrivateRootDisposition n3Step(scope ref PrivateBorrow!N3Root b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto s = &b.value();
    if (s.phase == 0)
    {
        s.tops = ctx.createChildren!(N3Top, ulong)(n3Top);
        namedCheck(s.tops !is null, "ports nested top cohort");
        foreach (i; 0 .. n3Top)
            namedCheck(s.tops.spawn(ctx, N3Top(null, cast(uint) i)) == PrivateSpawnResult.spawned, "ports nested top spawn");
        namedCheck(s.tops.start!n3TopLaunch(ctx) == PrivateStartResult.started, "ports nested wave 1");
    }
    else if (s.phase == 1)
    {
        auto r = s.tops.results(ctx);
        namedCheck(r.length == n3Top, "ports nested wave 1 length");
        foreach (i, v; r) namedCheck(v == portsValue(1, i), "ports nested wave 1 tag");
        namedCheck(s.tops.start!n3TopFoldMids(ctx) == PrivateStartResult.started, "ports nested wave 2");
    }
    else if (s.phase == 2)
    {
        auto r = s.tops.results(ctx);
        namedCheck(r.length == n3Top, "ports nested wave 2 length");
        foreach (i, v; r) namedCheck(v == portsValue(2, i), "ports nested wave 2 tag");
        namedCheck(s.tops.startFinal!n3TopRead(ctx) == PrivateStartResult.started, "ports nested wave 3");
    }
    else
    {
        auto r = s.tops.results(ctx);
        namedCheck(r.length == n3Top, "ports nested root read length");
        ulong sum;
        foreach (i, v; r) { namedCheck(v == n3TopSum(i), "ports nested pipelined fold"); sum += v; }
        atomicStore(*s.total, sum);
        return PrivateRootDisposition.finish;
    }
    ++s.phase;
    return PrivateRootDisposition.waitChildren;
}

void portsPipeline()
{
    Counts counts;
    auto rig = WorkerRig.open(5, 2, 8, 0, 0, 1, 8192);
    scope(exit) rig.close();
    auto park = PrivateRootPark!(N3Root, n3Step).create(rig.farm, 4, 4, policy(counts));
    check(park !is null);
    ulong expected;
    foreach (i; 0 .. n3Top) expected += n3TopSum(i);
    version (TSan) enum rounds = 3;
    else enum rounds = 20;
    foreach (round; 0 .. rounds)
    {
        shared ulong[4] totals;
        foreach (ref t; totals) check(park.spawn(N3Root(null, 0, &t)) == PrivateSpawnResult.spawned);
        rig.drain(park, "ports nested pipeline timeout");
        foreach (ref t; totals) namedCheck(atomicLoad(t) == expected, "ports nested pipeline total");
    }
    park.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "ports nested allocation balance");
}

struct RDeep { PrivateChildPark!(RDeep, ulong)* next; size_t depth; }
ulong rDeepDown(scope ref PrivateBorrow!RDeep b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto d = b.value.depth;
    if (d < 63)
    {
        b.value.next = ctx.createChildren!(RDeep, ulong)(1);
        namedCheck(b.value.next !is null, "ports depth64 create");
        namedCheck(b.value.next.spawn(ctx, RDeep(null, d + 1)) == PrivateSpawnResult.spawned, "ports depth64 spawn");
        namedCheck(b.value.next.start!rDeepDown(ctx) == PrivateStartResult.started, "ports depth64 descend");
    }
    return portsValue(1, d);
}
ulong rDeepCheck(scope ref PrivateBorrow!RDeep b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto d = b.value.depth;
    if (d < 63)
    {
        auto r = b.value.next.results(ctx);
        namedCheck(r.length == 1 && r[0] == portsValue(1, d + 1), "ports depth64 child result joined");
        namedCheck(b.value.next.start!rDeepCheck(ctx) == PrivateStartResult.started, "ports depth64 verify descend");
    }
    return portsValue(2, d);
}
ulong rDeepFinal(scope ref PrivateBorrow!RDeep b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto r = b.value.next.results(ctx);
    namedCheck(b.value.depth == 0 && r.length == 1 && r[0] == portsValue(2, 1), "ports depth64 retiring top reads child");
    return portsValue(3, 0);
}
struct RDeepRoot { PrivateChildPark!(RDeep, ulong)* chain; uint phase; }
PrivateRootDisposition rDeepStep(scope ref PrivateBorrow!RDeepRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto s = &b.value();
    if (s.chain is null)
    {
        s.chain = ctx.createChildren!(RDeep, ulong)(1);
        namedCheck(s.chain !is null && s.chain.spawn(ctx, RDeep(null, 0)) == PrivateSpawnResult.spawned, "ports depth64 root cohort");
        namedCheck(s.chain.start!rDeepDown(ctx) == PrivateStartResult.started, "ports depth64 first wave");
        s.phase = 1;
        return PrivateRootDisposition.waitChildren;
    }
    auto r = s.chain.results(ctx);
    namedCheck(r.length == 1 && r[0] == portsValue(s.phase, 0), "ports depth64 root read");
    if (s.phase == 1)
        namedCheck(s.chain.start!rDeepCheck(ctx) == PrivateStartResult.started, "ports depth64 second wave");
    else if (s.phase == 2)
        namedCheck(s.chain.startFinal!rDeepFinal(ctx) == PrivateStartResult.started, "ports depth64 final wave");
    else
    {
        namedCheck(s.phase == 3, "ports depth64 phases");
        return PrivateRootDisposition.finish;
    }
    ++s.phase;
    return PrivateRootDisposition.waitChildren;
}

void portsDepth64()
{
    Counts counts;
    auto rig = WorkerRig.open(2, 2, 8, 0, 0, 1, 4096);
    scope(exit) rig.close();
    auto park = PrivateRootPark!(RDeepRoot, rDeepStep).create(rig.farm, 1, 256, policy(counts));
    check(park !is null);
    check(park.spawn(RDeepRoot()) == PrivateSpawnResult.spawned);
    rig.drain(park, "ports depth64 timeout");
    park.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "ports depth64 allocation balance");
}

// ---- T7: ports-alloc-fail ----------------------------------------------------------------------------
struct PaRoot { SizeLog* log; PrivateChildPark!(PMember, ulong)* c; uint phase; }
PrivateRootDisposition paStep(scope ref PrivateBorrow!PaRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto log = b.value.log;
    auto counts = &log.counts;
    if (b.value.phase++ == 1)
    {
        auto r = b.value.c.results(ctx);
        namedCheck(r.length == 3, "ports alloc retry result length");
        foreach (i, v; r) namedCheck(v == portsValue(1, i), "ports alloc retry tag");
        return PrivateRootDisposition.finish;
    }
    static if (size_t.sizeof == 8)
    {
        atomicStore(log.requests, cast(size_t) 0);
        auto plain = ctx.createChildren!PMember(8);
        namedCheck(plain !is null && atomicLoad(log.requests) == 2, "ports void cohort makes two allocations");
        namedCheck(log.bytes[0] == PrivateChildPark!PMember.sizeof && log.bytes[1] == 8 * 40, "ports void cohort allocation sizes");
        atomicStore(log.requests, cast(size_t) 0);
        auto typed = ctx.createChildren!(PMember, PWide)(8);
        namedCheck(typed !is null && atomicLoad(log.requests) == 3, "ports result cohort makes three allocations");
        namedCheck(log.bytes[0] == PrivateChildPark!(PMember, PWide).sizeof && log.bytes[1] == 8 * 40
            && log.bytes[2] == 8 * pWideStorage, "ports result cohort allocation sizes");
    }
    immutable allocated = atomicLoad(counts.allocated);
    immutable freed = atomicLoad(counts.freed);
    namedCheck(ctx.createChildren!(PMember, ulong)(0) is null, "ports alloc zero capacity");
    namedCheck(ctx.createChildren!(PMember, ulong)(size_t.max) is null, "ports alloc entry overflow");
    namedCheck(ctx.createChildren!(PMember, PWide)(size_t.max / 64) is null, "ports alloc result overflow");
    namedCheck(ctx.createChildren!(PMember, PWide)(size_t.max / 64, 3) is null, "ports alloc result overflow explicit limit");
    namedCheck(atomicLoad(counts.allocated) == allocated, "ports alloc invalid capacity allocates nothing");
    foreach (budget; 0 .. 3)
    {
        atomicStore(counts.budget, cast(long) budget);
        namedCheck(ctx.createChildren!(PMember, ulong)(4) is null, "ports alloc cohort/entries/results failure");
        namedCheck(atomicLoad(counts.allocated) - allocated == atomicLoad(counts.freed) - freed,
            "ports alloc failed create balance");
    }
    atomicStore(counts.budget, long.max);
    auto children = ctx.createChildren!(PMember, ulong)(3);
    namedCheck(children !is null, "ports alloc retry create");
    b.value.c = children;
    atomicStore(counts.budget, 0L);
    namedCheck(children.spawn(ctx, PMember(0)) == PrivateSpawnResult.allocationFailed, "ports alloc member state failure");
    namedCheck(children.results(ctx).length == 0, "ports alloc failed spawn leaves no results");
    namedCheck(children.start!portsTag(ctx) == PrivateStartResult.empty, "ports alloc failed slot stays empty");
    atomicStore(counts.budget, long.max);
    foreach (i; 0 .. 3)
        namedCheck(children.spawn(ctx, PMember(cast(uint) i)) == PrivateSpawnResult.spawned, "ports alloc retry spawn");
    namedCheck(children.startFinal!portsTag(ctx) == PrivateStartResult.started, "ports alloc retry start");
    return PrivateRootDisposition.waitChildren;
}

void portsAllocationFailures()
{
    SizeLog log;
    auto rig = InlineRig.open();
    scope(exit) rig.close();
    auto park = PrivateRootPark!(PaRoot, paStep).create(rig.farm, 1, 256, sizeLogPolicy(log));
    check(park !is null);
    check(park.spawn(PaRoot(&log)) == PrivateSpawnResult.spawned);
    rig.drain(park, "ports alloc timeout");
    park.destroy();
    namedCheck(atomicLoad(log.counts.allocated) == atomicLoad(log.counts.freed), "ports alloc total allocation balance");
}

// ---- D1/D2: death modes -----------------------------------------------------------------------------------
struct PdRoot { PrivateChildPark!(PMember, ulong)* c; }
PrivateRootDisposition portsReadActiveStep(scope ref PrivateBorrow!PdRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    b.value.c = ctx.createChildren!(PMember, ulong)(1);
    namedCheck(b.value.c !is null && b.value.c.spawn(ctx, PMember(0)) == PrivateSpawnResult.spawned, "ports death setup");
    namedCheck(b.value.c.results(ctx).length == 0, "ports death idle read is legal");
    namedCheck(b.value.c.start!portsTag(ctx) == PrivateStartResult.started, "ports death start");
    fprintf(stderr, "ports read-active: wave started\n");
    cast(void) b.value.c.results(ctx); // fatal: wave active
    fprintf(stderr, "ports read-active: read survived\n");
    return PrivateRootDisposition.waitChildren;
}

void portsReadActiveDeath()
{
    auto rig = InlineRig.open();
    auto park = PrivateRootPark!(PdRoot, portsReadActiveStep).create(rig.farm, 1);
    check(park !is null);
    check(park.spawn(PdRoot()) == PrivateSpawnResult.spawned);
    park.pump(rig.token);
    rig.consumeAll();
}

struct PdProbe { PrivateChildPark!(PMember, ulong)* children; bool useDefault; }
struct PdMisuse { PdProbe* probe; bool owner; }
PrivateRootDisposition portsMisuseStep(scope ref PrivateBorrow!PdMisuse b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto probe = b.value.probe;
    if (b.value.owner)
    {
        if (probe.children is null) probe.children = ctx.createChildren!(PMember, ulong)(1);
        namedCheck(probe.children !is null, "ports misuse owner cohort");
        return PrivateRootDisposition.again;
    }
    namedCheck(probe.children !is null, "ports misuse cohort exists");
    PrivateContext empty;
    if (probe.useDefault) cast(void) probe.children.results(empty);
    else cast(void) probe.children.results(ctx);
    fprintf(stderr, "ports misuse: read survived\n");
    return PrivateRootDisposition.finish;
}

void portsMisuseDeath(bool useDefault)
{
    auto rig = InlineRig.open();
    scope(exit) rig.close();
    PdProbe probe;
    probe.useDefault = useDefault;
    auto park = PrivateRootPark!(PdMisuse, portsMisuseStep).create(rig.farm, 2);
    check(park !is null);
    check(park.spawn(PdMisuse(&probe, true)) == PrivateSpawnResult.spawned);
    check(park.spawn(PdMisuse(&probe, false)) == PrivateSpawnResult.spawned);
    park.pump(rig.token);
    rig.consumeAll();
}

void portsDeath()
{
    runDeathGroup("ports death modes", {
        version (linux)
        {
            auto probe = probeDeath("ports-read-active");
            check(probe.status != 0);
            check(probe.stderrText.canFind("ports read-active: wave started"));
            check(probe.stderrText.canFind("antfarm fatal: private child results: wave active"));
            check(!probe.stderrText.canFind("read survived"));
            foreach (modeName; ["ports-wrong-parent-results", "ports-default-results"])
            {
                auto misuse = probeDeath(modeName);
                check(misuse.status != 0);
                check(misuse.stderrText.canFind("antfarm fatal: private child park: unauthorized context"));
                check(!misuse.stderrText.canFind("read survived"));
            }
            writeln("PASS ports early read, wrong-parent and default-context results are fatal");
        }
    });
}

void phasePorts()
{
    portsBasic!(PrivateRootReclamation.emitter)();
    portsBasic!(PrivateRootReclamation.consumer)();
    writeln("PASS ports-basic results lifecycle under both reclamation policies");
    version (AntfarmActorTestHooks)
    {
        portsPollVisibility(); writeln("PASS ports-poll-visibility deterministic raw-barrier schedule");
        portsWaitVisibility(true); portsWaitVisibility(false);
        writeln("PASS ports-wait-visibility before/after custody schedules with result reads");
        portsLateTail!(PrivateRootReclamation.emitter)();
        portsLateTail!(PrivateRootReclamation.consumer)();
        writeln("PASS ports-late-tail results read and freed under a paused idle tail");
    }
    portsLargeCohorts(); writeln("PASS ports-large-cohort 257/513/1025 members, child limits 1/64/256");
    portsPipeline(); writeln("PASS ports-nested depth-3 pipelined reduction");
    portsDepth64(); writeln("PASS ports-nested depth64 results");
    portsAllocationFailures(); writeln("PASS ports-alloc-fail cohort/entries/results failures and overflow");
}

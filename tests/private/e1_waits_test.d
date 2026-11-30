module e1_waits_test;

import private_common;
import antfarm.actors;
import antfarm;
import core.atomic;
import core.stdc.stdio : fprintf, stderr;
import core.thread : Thread;
import core.time : MonoTime;
import std.algorithm.searching : canFind;
import std.stdio : writeln;

// E1 raw barriers are scheduling controls only: result visibility must come
// from library credit/table/ready handoffs, never a test-side release edge.
struct E1Control
{
    ulong[2] result;
    uint calls;
    shared uint inCall, childArrived, childGo, rootArrived, rootGo;
    uint rounds = 1;
    bool empty, terminal, holdRoot, holdChild, polling, instant;
}
struct E1Child { E1Control* c; size_t index; }
struct E1Nested { E1Control* c; }

void e1Leaf(scope ref PrivateBorrow!E1Child b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto c = b.value.c;
    if (c.holdChild)
    {
        atomicStore!(MemoryOrder.raw)(c.childArrived, 1u);
        awaitRaw(c.childGo, 1u, "E1 child barrier");
    }
    ++c.result[b.value.index];
}

void e1Nested(scope ref PrivateBorrow!E1Nested b, scope ref PrivateContext ctx) nothrow @nogc @system
{
    auto p = ctx.createChildren!E1Child(1);
    namedCheck(p !is null, "E1 descendant create");
    namedCheck(p.spawn(ctx, E1Child(b.value.c, 1)) == PrivateSpawnResult.spawned, "E1 descendant spawn");
    namedCheck(p.start!e1Leaf(ctx) == PrivateStartResult.started, "E1 descendant start");
}

struct E1Root
{
    E1Control* c;
    PrivateChildPark!E1Child* first;
    PrivateChildPark!E1Nested* second;
    uint generation;
    bool peer;
    bool extraWait;
}

PrivateRootDisposition e1Step(scope ref PrivateBorrow!E1Root b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto c = b.value.c;
    if (b.value.peer)
    {
        atomicStore!(MemoryOrder.raw)(c.rootArrived, 1u);
        awaitRaw(c.rootGo, 1u, "E1 table peer barrier");
        return PrivateRootDisposition.finish;
    }
    namedCheck(atomicFetchAdd!(MemoryOrder.raw)(c.inCall, 1u) == 0, "E1 no concurrent root dispatch");
    scope(exit) atomicFetchSub!(MemoryOrder.raw)(c.inCall, 1u);
    ++c.calls;
    if (c.instant) return PrivateRootDisposition.finish;
    if (b.value.generation && c.polling
        && (!b.value.first.finished(ctx) || !b.value.second.finished(ctx)))
        return PrivateRootDisposition.again;
    if (b.value.generation)
    {
        namedCheck(c.result[0] == (c.empty ? 0 : b.value.generation), "E1 joined plain result zero");
        namedCheck(c.result[1] == (c.empty ? 0 : b.value.generation), "E1 descendant plain result one");
        if (b.value.generation == c.rounds) return PrivateRootDisposition.finish;
    }
    if (b.value.first is null)
    {
        b.value.first = ctx.createChildren!E1Child(1);
        b.value.second = ctx.createChildren!E1Nested(1);
        namedCheck(b.value.first !is null && b.value.second !is null, "E1 two cohorts");
        if (!c.empty)
        {
            namedCheck(b.value.first.spawn(ctx, E1Child(c, 0)) == PrivateSpawnResult.spawned, "E1 direct spawn");
            namedCheck(b.value.second.spawn(ctx, E1Nested(c)) == PrivateSpawnResult.spawned, "E1 nested spawn");
        }
    }
    auto a = b.value.first.start!e1Leaf(ctx);
    auto z = b.value.second.start!e1Nested(ctx);
    namedCheck(a == (c.empty ? PrivateStartResult.empty : PrivateStartResult.started), "E1 first wave");
    namedCheck(z == a, "E1 second wave");
    ++b.value.generation;
    if (c.holdRoot)
    {
        atomicStore!(MemoryOrder.raw)(c.rootArrived, 1u);
        awaitRaw(c.rootGo, 1u, "E1 callback barrier");
    }
    return c.terminal ? PrivateRootDisposition.finishAfterChildren
        : c.polling ? PrivateRootDisposition.again : PrivateRootDisposition.waitChildren;
}

// Selector: e1-basic.
void e1Basic(PrivateRootReclamation reclaim)()
{
    Counts counts;
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
    scope(exit) rig.close();
    auto park = PrivateRootPark!(E1Root, e1Step, reclaim).create(rig.farm, 4, 4, policy(counts));
    E1Control c;
    foreach (kind; 0 .. 4)
    {
        c = E1Control.init;
        c.empty = kind == 1;
        c.terminal = kind == 2;
        c.rounds = kind == 3 ? 7 : 1;
        check(park.spawn(E1Root(&c)) == PrivateSpawnResult.spawned);
        rig.drain(park, "E1 completion deadline");
        namedCheck(c.calls == (c.terminal ? 1 : c.rounds + 1), "E1 exact user call count");
        namedCheck(c.result[0] == (c.empty ? 0 : c.rounds), "E1 final direct result");
        namedCheck(c.result[1] == (c.empty ? 0 : c.rounds), "E1 final descendant result");
    }
    park.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "E1 allocation balance");
}

// Child join BEFORE root table custody release.
void e1BeforeCustody(bool peer)
{
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
    scope(exit) rig.close();
    E1Control c; c.holdRoot = !peer;
    auto park = PrivateRootPark!(E1Root, e1Step).create(rig.farm, 2, 2);
    check(park.spawn(E1Root(&c)) == PrivateSpawnResult.spawned);
    if (peer) check(park.spawn(E1Root(&c, null, null, 0, true)) == PrivateSpawnResult.spawned);
    version (AntfarmActorTestHooks)
    {
        PrivateHookControl hook;
        hook.point = ActorTestPoint.privateRootCreditBeforeRelease;
        privateControl = &hook; setActorTestHook(&privateHook);
        scope(exit) { setActorTestHook(null); privateControl = null; }
    }
    shared uint ready, go, leave;
    auto worker = new Thread({
        ConsumerView other;
        check(other.subscribe(rig.farm) >= 0);
        scope(exit) other.unsubscribe();
        atomicStore!(MemoryOrder.raw)(ready, 1u);
        awaitRaw(go, 1u, "E1 custody worker go");
        while (atomicLoad!(MemoryOrder.raw)(leave) == 0) other.consumeNext();
    });
    worker.start(); awaitRaw(ready, 1u, "E1 custody worker ready");
    check(park.pump(rig.token) == (peer ? 2 : 1));
    atomicStore!(MemoryOrder.raw)(go, 1u);
    awaitRaw(c.rootArrived, 1u, "E1 root/peer blocked");
    foreach (_; 0 .. 6)
    {
        namedCheck(park.pump(rig.token) == 0, "E1 no early requeue before table join");
        rig.consumeAll();
    }
    version (AntfarmActorTestHooks)
        awaitRaw(hook.calls, 2u, "E1 both direct notifications before custody");
    atomicStore!(MemoryOrder.raw)(c.rootGo, 1u);
    rig.drain(park, "E1 before custody completion");
    namedCheck(c.calls == 2, "E1 before custody exactly two calls");
    park.destroy();
    atomicStore!(MemoryOrder.raw)(leave, 1u); worker.join();
}

// AFTER collector release, hold the last descendant notification after idle.
void e1AfterCustody()
{
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
    scope(exit) rig.close();
    E1Control c; c.holdChild = true;
    auto park = PrivateRootPark!(E1Root, e1Step).create(rig.farm, 2, 2);
    check(park.spawn(E1Root(&c)) == PrivateSpawnResult.spawned);
    check(park.pump(rig.token) == 1); rig.consumeAll();
    park.poll();
    shared uint ready, go, leave;
    auto worker = new Thread({
        ConsumerView other; check(other.subscribe(rig.farm) >= 0);
        scope(exit) other.unsubscribe();
        atomicStore!(MemoryOrder.raw)(ready, 1u);
        awaitRaw(go, 1u, "E1 after worker go");
        while (atomicLoad!(MemoryOrder.raw)(leave) == 0) other.consumeNext();
    });
    worker.start(); awaitRaw(ready, 1u, "E1 after ready");
    namedCheck(park.pump(rig.token) == 0, "E1 wait not published");
    atomicStore!(MemoryOrder.raw)(go, 1u);
    awaitRaw(c.childArrived, 1u, "E1 after child blocked");
    E1Control empty; empty.empty = true;
    check(park.spawn(E1Root(&empty)) == PrivateSpawnResult.spawned);
    namedCheck(park.pump(rig.token) == 1, "E1 sleeping root recycled only Batch");
    atomicStore!(MemoryOrder.raw)(c.childGo, 1u);
    rig.drain(park, "E1 after custody completion");
    namedCheck(c.calls == 2 && empty.calls == 2, "E1 after custody exactly two calls");
    park.destroy(); atomicStore!(MemoryOrder.raw)(leave, 1u); worker.join();
}

struct E1StrictRoot { E1Control* c; PrivateChildPark!E1Child* child; }
PrivateRootDisposition e1StrictStep(scope ref PrivateBorrow!E1StrictRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    ++b.value.c.calls;
    if (b.value.child is null)
    {
        b.value.child = ctx.createChildren!E1Child(1);
        namedCheck(b.value.child.spawn(ctx, E1Child(b.value.c, 0)) == PrivateSpawnResult.spawned, "E1 strict child spawn");
        namedCheck(b.value.child.start!e1Leaf(ctx) == PrivateStartResult.started, "E1 strict child start");
        return PrivateRootDisposition.again;
    }
    if (!b.value.child.finished(ctx)) return PrivateRootDisposition.again;
    namedCheck(b.value.c.result[0] == 1, "E1 strict idle acquire joins result");
    return PrivateRootDisposition.finish;
}

version (AntfarmActorTestHooks)
void e1LateStrict(PrivateRootReclamation reclaim)()
{
    Counts counts;
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
    scope(exit) rig.close();
    E1Control c;
    auto park = PrivateRootPark!(E1StrictRoot, e1StrictStep, reclaim).create(rig.farm, 1, 1, policy(counts));
    check(park.spawn(E1StrictRoot(&c)) == PrivateSpawnResult.spawned);
    check(park.pump(rig.token) == 1); rig.consumeAll();
    PrivateHookControl hook;
    hook.point = ActorTestPoint.privateRootAfterIdleBeforeCredit; hook.armed = 1;
    privateControl = &hook; setActorTestHook(&privateHook);
    shared uint ready, go, leave;
    auto worker = new Thread({
        ConsumerView other; check(other.subscribe(rig.farm) >= 0);
        scope(exit) other.unsubscribe();
        atomicStore!(MemoryOrder.raw)(ready, 1u);
        awaitRaw(go, 1u, "E1 strict worker go");
        while (atomicLoad!(MemoryOrder.raw)(leave) == 0) other.consumeNext();
    });
    worker.start(); awaitRaw(ready, 1u, "E1 strict worker ready");
    check(park.pump(rig.token) == 1); // child then polling root
    atomicStore!(MemoryOrder.raw)(go, 1u);
    awaitRaw(hook.arrived, 1u, "E1 strict idle tail paused");
    rig.consumeAll();
    park.poll();
    namedCheck(c.calls == 2, "E1 strict finished callback after idle");
    namedCheck(park.live == 1, "E1 strict Entry pinned past state cleanup");
    namedCheck(park.spawn(E1StrictRoot(&c)) == PrivateSpawnResult.capacityFull, "E1 strict no premature reuse");
    atomicStore!(MemoryOrder.raw)(hook.release, 1u);
    auto deadline = MonoTime.currTime + hangTimeout;
    while (park.live)
    {
        park.poll(); namedCheck(MonoTime.currTime < deadline, "E1 strict tail completion");
    }
    c.result[0] = 0;
    // Verify reuse while the notifier thread is still alive.
    check(park.spawn(E1StrictRoot(&c)) == PrivateSpawnResult.spawned);
    rig.drain(park, "E1 strict reused completion");
    park.destroy(); atomicStore!(MemoryOrder.raw)(leave, 1u); worker.join();
    setActorTestHook(null); privateControl = null;
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "E1 strict allocation balance");
}

PrivateRootDisposition e1JoinedStep(scope ref PrivateBorrow!E1Root b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto d = e1Step(b, ctx);
    if (d == PrivateRootDisposition.finish && !b.value.extraWait)
    {
        b.value.extraWait = true;
        return PrivateRootDisposition.waitChildren; // all waves already joined
    }
    return d;
}

void e1JoinedAndMixed(PrivateRootReclamation reclaim)()
{
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
    scope(exit) rig.close();
    auto workers = new Workers(rig.farm, 5);
    E1Control c;
    auto joined = PrivateRootPark!(E1Root, e1JoinedStep, reclaim).create(rig.farm, 1, 1);
    check(joined.spawn(E1Root(&c)) == PrivateSpawnResult.spawned);
    rig.drain(joined, "E1 already joined wait deadline");
    namedCheck(c.calls == 3, "E1 already joined wait exactly one later call");
    joined.destroy();
    auto mixed = PrivateRootPark!(E1Root, e1Step, reclaim).create(rig.farm, 4, 4);
    E1Control[4] controls;
    controls[1].polling = true; controls[2].instant = true; controls[3].terminal = true;
    foreach (ref control; controls) check(mixed.spawn(E1Root(&control)) == PrivateSpawnResult.spawned);
    rig.drain(mixed, "E1 mixed disposition deadline");
    namedCheck(controls[0].calls == 2 && controls[1].calls >= 2
        && controls[2].calls == 1 && controls[3].calls == 1, "E1 mixed exact calls");
    mixed.destroy(); workers.join();
}

struct E1CasControl
{
    shared uint arrived, go;
    ulong result;
    uint calls, rank;
    uint* nextRank;
}
struct E1CasChild { E1CasControl* c; }
void e1CasLeaf(scope ref PrivateBorrow!E1CasChild b, scope ref PrivateContext) nothrow @nogc @system
{
    auto c = b.value.c;
    atomicStore!(MemoryOrder.raw)(c.arrived, 1u);
    awaitRaw(c.go, 1u, "E1 CAS child barrier");
    ++c.result; // plain write; visible to the resumed root only through library joins
}
struct E1CasRoot { E1CasControl* c; PrivateChildPark!E1CasChild* child; }
PrivateRootDisposition e1CasStep(scope ref PrivateBorrow!E1CasRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto c = b.value.c;
    if (++c.calls == 2)
    {
        namedCheck(c.result == 1, "E1 CAS joined plain result");
        c.rank = ++*c.nextRank;
        return PrivateRootDisposition.finish;
    }
    namedCheck(c.calls == 1, "E1 CAS exactly two user calls");
    b.value.child = ctx.createChildren!E1CasChild(1);
    namedCheck(b.value.child !is null, "E1 CAS child create");
    namedCheck(b.value.child.spawn(ctx, E1CasChild(c)) == PrivateSpawnResult.spawned, "E1 CAS child spawn");
    namedCheck(b.value.child.start!e1CasLeaf(ctx) == PrivateStartResult.started, "E1 CAS child start");
    return PrivateRootDisposition.waitChildren;
}

version (AntfarmActorTestHooks)
{
    struct E1CasWorker { shared uint returns; uint id; }
    E1CasWorker* e1CasSelf;
    struct E1CasHookControl { shared uint armed, arrived, release, calls; }
    __gshared E1CasHookControl* e1CasHookControl;
    void e1CasHook(ActorTestPoint point, ActorInboxNode*) nothrow @nogc @system
    {
        if (point != ActorTestPoint.privateRootReadyBeforeCas) return;
        auto h = e1CasHookControl;
        atomicFetchAdd!(MemoryOrder.raw)(h.calls, 1u);
        if (!cas!(MemoryOrder.raw, MemoryOrder.raw)(&h.armed, 1u, 0u)) return;
        atomicStore!(MemoryOrder.raw)(h.arrived, e1CasSelf.id); // worker index + 1
        awaitRaw(h.release, 1u, "E1 CAS hook release timeout");
    }

    struct E1CasPool { shared uint ready, go, stop, parked, leave; }
    Thread e1CasWorkerThread(AntFarm* farm, E1CasWorker* me, E1CasPool* pool)
    {
        return new Thread({
            e1CasSelf = me;
            ConsumerView other; check(other.subscribe(farm) >= 0);
            scope(exit) other.unsubscribe();
            atomicFetchAdd!(MemoryOrder.raw)(pool.ready, 1u);
            awaitRaw(pool.go, 1u, "E1 CAS worker go");
            while (atomicLoad!(MemoryOrder.raw)(pool.stop) == 0)
            {
                other.consumeNext();
                atomicFetchAdd!(MemoryOrder.raw)(me.returns, 1u);
            }
            atomicFetchAdd!(MemoryOrder.raw)(pool.parked, 1u);
            awaitRaw(pool.leave, 1u, "E1 CAS worker leave");
        });
    }

    void e1RootReadyCasRetry()
    {
        Counts counts;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        uint rank;
        E1CasControl[2] c;
        foreach (ref x; c) x.nextRank = &rank;
        auto park = PrivateRootPark!(E1CasRoot, e1CasStep).create(rig.farm, 2, 2, policy(counts));
        check(park !is null);
        foreach (ref x; c) check(park.spawn(E1CasRoot(&x)) == PrivateSpawnResult.spawned);
        namedCheck(park.pump(rig.token) == 2, "E1 CAS roots published in one table");
        rig.consumeAll();
        namedCheck(c[0].calls == 1 && c[1].calls == 1, "E1 CAS first callbacks");
        E1CasHookControl hook; hook.armed = 1;
        e1CasHookControl = &hook; setActorTestHook(&e1CasHook);
        scope(exit) { setActorTestHook(null); e1CasHookControl = null; }
        E1CasWorker[2] workers;
        E1CasPool pool;
        Thread[2] threads;
        foreach (i; 0 .. 2)
        {
            workers[i].id = cast(uint) i + 1;
            threads[i] = e1CasWorkerThread(rig.farm, &workers[i], &pool);
            threads[i].start();
        }
        awaitRaw(pool.ready, 2u, "E1 CAS workers ready");
        namedCheck(park.pump(rig.token) == 0, "E1 CAS waves emitted, no root ready");
        atomicStore!(MemoryOrder.raw)(pool.go, 1u);
        awaitRaw(c[0].arrived, 1u, "E1 CAS first child running");
        awaitRaw(c[1].arrived, 1u, "E1 CAS second child running");
        atomicStore!(MemoryOrder.raw)(c[0].go, 1u);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (atomicLoad!(MemoryOrder.raw)(hook.arrived) == 0)
        {
            namedCheck(MonoTime.currTime < deadline, "E1 CAS first publisher paused");
            pause();
        }
        auto paused = &workers[atomicLoad!(MemoryOrder.raw)(hook.arrived) - 1];
        auto other = &workers[2 - atomicLoad!(MemoryOrder.raw)(hook.arrived)];
        immutable pausedBase = atomicLoad!(MemoryOrder.raw)(paused.returns);
        immutable otherBase = atomicLoad!(MemoryOrder.raw)(other.returns);
        namedCheck(atomicLoad!(MemoryOrder.raw)(hook.calls) == 1, "E1 CAS one head load before competitor");
        atomicStore!(MemoryOrder.raw)(c[1].go, 1u);
        while (atomicLoad!(MemoryOrder.raw)(other.returns) == otherBase)
        {
            namedCheck(MonoTime.currTime < deadline, "E1 CAS competing publication timeout");
            pause();
        }
        namedCheck(atomicLoad!(MemoryOrder.raw)(hook.calls) == 2, "E1 CAS competitor published once");
        atomicStore!(MemoryOrder.raw)(hook.release, 1u);
        while (atomicLoad!(MemoryOrder.raw)(paused.returns) == pausedBase)
        {
            namedCheck(MonoTime.currTime < deadline, "E1 CAS retry publication timeout");
            pause();
        }
        namedCheck(atomicLoad!(MemoryOrder.raw)(hook.calls) == 3, "E1 CAS exactly one retry");
        atomicStore!(MemoryOrder.raw)(pool.stop, 1u);
        awaitRaw(pool.parked, 2u, "E1 CAS workers parked");
        rig.drain(park, "E1 CAS both roots resumed");
        namedCheck(c[0].calls == 2 && c[1].calls == 2, "E1 CAS each root resumed exactly once");
        namedCheck(c[1].rank == 1 && c[0].rank == 2, "E1 CAS FIFO follows publication order");
        park.destroy();
        atomicStore!(MemoryOrder.raw)(pool.leave, 1u);
        foreach (t; threads) t.join();
        namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "E1 CAS allocation balance");
    }
}

version (AntfarmWriteAuditHooks) version (AntfarmActorTestHooks)
{
    struct E1SealControl
    {
        shared uint ready, go, consumed, leave, creditCalls, creditOnEmitter, readyCalls, readyOnEmitter;
        uint tables;
    }
    __gshared E1SealControl* e1Seal;
    bool e1OnEmitter; // thread-local
    void e1SealHook(ActorTestPoint point, ActorInboxNode*) nothrow @nogc @system
    {
        auto s = e1Seal;
        if (point == ActorTestPoint.privateRootCreditBeforeRelease)
        {
            atomicFetchAdd!(MemoryOrder.raw)(s.creditCalls, 1u);
            if (e1OnEmitter) atomicFetchAdd!(MemoryOrder.raw)(s.creditOnEmitter, 1u);
        }
        else if (point == ActorTestPoint.privateRootReadyBeforeCas)
        {
            atomicFetchAdd!(MemoryOrder.raw)(s.readyCalls, 1u);
            if (e1OnEmitter) atomicFetchAdd!(MemoryOrder.raw)(s.readyOnEmitter, 1u);
        }
    }
    void e1SealPublished(AntFarm*, WriteAuditPhase phase, ulong, ulong) nothrow @nogc @system
    {
        if (phase != WriteAuditPhase.tablePublished) return;
        auto s = e1Seal;
        if (++s.tables != 1) return;
        atomicStore!(MemoryOrder.raw)(s.go, 1u);
        awaitRaw(s.consumed, 1u, "E1 seal child completion before seal timeout");
        namedCheck(atomicLoad!(MemoryOrder.raw)(s.creditCalls) == 1, "E1 seal only custody released before seal");
        namedCheck(atomicLoad!(MemoryOrder.raw)(s.readyCalls) == 0, "E1 seal no root wake before seal");
    }

    void e1SealFinalOwner()
    {
        Counts counts;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        uint rank;
        E1CasControl c;
        c.nextRank = &rank;
        atomicStore!(MemoryOrder.raw)(c.go, 1u); // child never blocks
        auto park = PrivateRootPark!(E1CasRoot, e1CasStep).create(rig.farm, 1, 1, policy(counts));
        check(park !is null);
        check(park.spawn(E1CasRoot(&c)) == PrivateSpawnResult.spawned);
        namedCheck(park.pump(rig.token) == 1, "E1 seal root published");
        rig.consumeAll();
        namedCheck(c.calls == 1, "E1 seal first callback");
        E1SealControl s;
        e1Seal = &s;
        setActorTestHook(&e1SealHook);
        writeAuditHook = &e1SealPublished;
        e1OnEmitter = true;
        auto worker = new Thread({
            ConsumerView other; check(other.subscribe(rig.farm) >= 0);
            scope(exit) other.unsubscribe();
            atomicStore!(MemoryOrder.raw)(s.ready, 1u);
            awaitRaw(s.go, 1u, "E1 seal worker go");
            do other.consumeNext(); while (atomicLoad!(MemoryOrder.raw)(c.arrived) == 0);
            atomicStore!(MemoryOrder.raw)(s.consumed, 1u);
            awaitRaw(s.leave, 1u, "E1 seal worker leave");
        });
        worker.start();
        awaitRaw(s.ready, 1u, "E1 seal worker ready");
        namedCheck(park.pump(rig.token) == 0, "E1 seal wake not published by the same pump");
        writeAuditHook = null;
        namedCheck(atomicLoad!(MemoryOrder.raw)(s.creditCalls) == 2
            && atomicLoad!(MemoryOrder.raw)(s.creditOnEmitter) == 2, "E1 seal emitter released the final root credit");
        namedCheck(atomicLoad!(MemoryOrder.raw)(s.readyCalls) == 1
            && atomicLoad!(MemoryOrder.raw)(s.readyOnEmitter) == 1, "E1 seal emitter published the root wake");
        namedCheck(c.calls == 1 && park.live == 1, "E1 seal root asleep until collected");
        rig.drain(park, "E1 seal root resumption timeout");
        namedCheck(c.calls == 2, "E1 seal exactly one resumed callback");
        park.destroy();
        atomicStore!(MemoryOrder.raw)(s.leave, 1u);
        worker.join();
        setActorTestHook(null);
        e1Seal = null;
        e1OnEmitter = false;
        namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "E1 seal allocation balance");
    }
}

version (AntfarmActorTestHooks)
{
    struct E1ExhaustRoot { E1Control* c; PrivateChildPark!E1Child* first, second; }
    PrivateRootDisposition e1ExhaustStep(scope ref PrivateBorrow!E1ExhaustRoot b, scope ref PrivateContext ctx)
        nothrow @nogc @system
    {
        b.value.first = ctx.createChildren!E1Child(1);
        b.value.second = ctx.createChildren!E1Child(1);
        namedCheck(b.value.first !is null && b.value.second !is null, "E1 exhaustion cohorts");
        namedCheck(b.value.first.spawn(ctx, E1Child(b.value.c, 0)) == PrivateSpawnResult.spawned, "E1 exhaustion spawn one");
        namedCheck(b.value.second.spawn(ctx, E1Child(b.value.c, 1)) == PrivateSpawnResult.spawned, "E1 exhaustion spawn two");
        privateTestSetRootCredits(ctx, uint.max - 1);
        namedCheck(b.value.first.start!e1Leaf(ctx) == PrivateStartResult.started, "E1 exhaustion retain below limit");
        fprintf(stderr, "e1 exhaustion: retain at uint.max - 1 accepted\n");
        b.value.second.start!e1Leaf(ctx); // retain at uint.max: must be fatal
        fprintf(stderr, "e1 exhaustion: retain at uint.max survived\n");
        return PrivateRootDisposition.waitChildren;
    }
    void e1CounterExhaustion()
    {
        auto rig = InlineRig.open();
        E1Control c;
        auto park = PrivateRootPark!(E1ExhaustRoot, e1ExhaustStep).create(rig.farm, 1);
        check(park !is null);
        check(park.spawn(E1ExhaustRoot(&c)) == PrivateSpawnResult.spawned);
        check(park.pump(rig.token) == 1);
        rig.consumeAll();
        park.poll();
    }
}

void e1CounterExhaustionDeath()
{
    version (linux) version (AntfarmActorTestHooks)
    {
        auto probe = probeDeath("e1-counter-exhaustion");
        check(probe.status != 0);
        check(probe.stderrText.canFind("e1 exhaustion: retain at uint.max - 1 accepted"));
        check(probe.stderrText.canFind("antfarm fatal: private join credit overflow"));
        check(!probe.stderrText.canFind("retain at uint.max survived"));
        writeln("PASS E1 join counter exhaustion is fatal after the last legal retain");
        return;
    }
    writeln("SKIP E1 counter exhaustion death: requires Linux and AntfarmActorTestHooks");
}

void phaseE1()
{
    e1Basic!(PrivateRootReclamation.emitter)();
    e1Basic!(PrivateRootReclamation.consumer)();
    e1JoinedAndMixed!(PrivateRootReclamation.emitter)();
    e1JoinedAndMixed!(PrivateRootReclamation.consumer)();
    e1BeforeCustody(false); e1BeforeCustody(true); e1AfterCustody();
    version (AntfarmActorTestHooks)
    {
        e1LateStrict!(PrivateRootReclamation.emitter)();
        e1LateStrict!(PrivateRootReclamation.consumer)();
        e1RootReadyCasRetry();
        version (AntfarmWriteAuditHooks) e1SealFinalOwner();
    }
    writeln("PASS E1 waits, two direct cohorts/descendants, repeated/empty waves, both frees, cleanup, custody before/after and Batch recycle");
}

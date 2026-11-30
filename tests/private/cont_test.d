module cont_test;

import private_common;
import core_test : State, Park;
import antfarm.actors;
import antfarm;
import core.atomic;
import core.stdc.stdio : fprintf, stderr;
import core.stdc.stdlib : free;
import core.thread : Thread;
import core.time : MonoTime;
import std.stdio : writeln;

// ---- E2-4 continuations -----------------------------------------------------
// Raw barriers below control scheduling only. The runtime join/return/table
// chains must carry actor writes; no test release/acquire publishes them.
struct CtControl
{
    uint[256] calls, destroyed;
    ulong[256] writes;
    uint width = 2, depth = 2;
    ulong emitter;
}
struct CtNode
{
    CtControl* c;
    PrivateChildPark!(CtNode, ulong)* children;
    uint id, depth, phase;
    ~this() nothrow @nogc @system
    {
        if (c is null) return;
        namedCheck(portsThreadId() != c.emitter, "cont stored destructor on consumer");
        foreach (i; 0 .. (depth ? c.width : 0))
            namedCheck(c.destroyed[id * c.width + i + 1] == 1, "cont post-order destructor");
        namedCheck(++c.destroyed[id] == 1, "cont destructor exactly once");
    }
}
PrivateChildStep!ulong ctFold(scope ref PrivateBorrow!CtNode b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto n = &b.value(); auto c = n.c;
    ++c.calls[n.id];
    if (!n.depth) { c.writes[n.id] = portsValue(1, n.id); return typeof(return).done(c.writes[n.id]); }
    if (n.phase++ == 0)
    {
        n.children = ctx.createChildren!(CtNode, ulong)(c.width);
        namedCheck(n.children !is null, "cont tree children create");
        foreach (i; 0 .. c.width)
            check(n.children.spawn(ctx, CtNode(c, null, n.id * c.width + i + 1, n.depth - 1)) == PrivateSpawnResult.spawned);
        check(n.children.startFinal!ctFold(ctx) == PrivateStartResult.started);
        return typeof(return).waitChildren();
    }
    ulong sum; foreach (v; n.children.results(ctx)) sum += v;
    c.writes[n.id] = sum;
    return typeof(return).done(sum);
}
struct CtRoot { CtControl* c; PrivateChildPark!(CtNode, ulong)* children; uint phase; }
PrivateRootDisposition ctRoot(scope ref PrivateBorrow!CtRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto r = &b.value(); auto c = r.c;
    if (r.phase++ == 0)
    {
        r.children = ctx.createChildren!(CtNode, ulong)(1);
        check(r.children !is null);
        check(r.children.spawn(ctx, CtNode(c, null, 0, c.depth)) == PrivateSpawnResult.spawned);
        check(r.children.startFinal!ctFold(ctx) == PrivateStartResult.started);
        return PrivateRootDisposition.waitChildren;
    }
    auto values = r.children.results(ctx);
    uint total = c.width == 1 ? c.depth + 1 : (1u << (c.depth + 1)) - 1;
    ulong expected;
    if (c.width == 1) expected = portsValue(1, c.depth);
    else foreach (i; total / 2 .. total) expected += portsValue(1, i);
    namedCheck(values.length == 1 && values[0] == expected && c.writes[0] == expected, "cont tree independent leaf sum");
    check(c.destroyed[0] == 1);
    check(r.children.startFinal!ctFold(ctx) == PrivateStartResult.empty);
    return PrivateRootDisposition.finish;
}

void contTree(PrivateRootReclamation reclaim)(uint depth = 2, uint width = 2)
{
    Counts counts; CtControl c; c.depth = depth; c.width = width; c.emitter = portsThreadId();
    auto rig = WorkerRig.open(5); scope(exit) rig.close();
    auto park = PrivateRootPark!(CtRoot, ctRoot, reclaim).create(rig.farm, 1, 64, policy(counts));
    check(park.spawn(CtRoot(&c)) == PrivateSpawnResult.spawned);
    rig.drain(park, "cont tree completion deadline");
    uint total = width == 1 ? depth + 1 : (1u << (depth + 1)) - 1;
    foreach (i; 0 .. total)
    {
        check(c.destroyed[i] == 1);
        check(c.calls[i] == (i >= total / 2 && width == 2 || i == depth && width == 1 ? 1 : 2));
    }
    park.destroy(); check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
}

struct CyControl { uint calls; ulong value; }
struct CyMember { CyControl* c; uint phase; }
uint contDepth; // TLS: inline recursive dispatch must fail
PrivateChildDisposition cyYield(scope ref PrivateBorrow!CyMember b, scope ref PrivateContext)
    nothrow @nogc @system
{
    namedCheck(++contDepth == 1, "cont yield never inline"); scope(exit) --contDepth;
    ++b.value.c.calls;
    namedCheck(b.value.c.value == b.value.phase, "cont prior activation visible");
    b.value.c.value = ++b.value.phase;
    return b.value.phase == 4 ? PrivateChildDisposition.done : PrivateChildDisposition.waitChildren;
}
struct CyRoot { CyControl* c; PrivateChildPark!CyMember* members; uint phase; }
PrivateRootDisposition cyRoot(scope ref PrivateBorrow!CyRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    if (b.value.phase++ == 0)
    {
        b.value.members = ctx.createChildren!CyMember(1);
        check(b.value.members.spawn(ctx, CyMember(b.value.c)) == PrivateSpawnResult.spawned);
        check(b.value.members.start!cyYield(ctx) == PrivateStartResult.started);
        return PrivateRootDisposition.waitChildren;
    }
    check(b.value.c.calls == 4 && b.value.c.value == 4);
    return PrivateRootDisposition.finish;
}

void contYield(PrivateRootReclamation reclaim)()
{
    Counts counts; CyControl c;
    auto rig = InlineRig.open(); scope(exit) rig.close();
    auto park = PrivateRootPark!(CyRoot, cyRoot, reclaim).create(rig.farm, 1, 64, policy(counts));
    check(park.spawn(CyRoot(&c)) == PrivateSpawnResult.spawned);
    park.pump(rig.token); rig.consumeAll();
    foreach (expected; 1 .. 5)
    {
        park.pump(rig.token); rig.consumeAll();
        namedCheck(c.calls == expected, "cont yield exactly one activation per pump");
        rig.consumeAll();
        check(c.calls == expected);
    }
    rig.drain(park, "cont yield drain");
    park.destroy(); check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
}

enum CiMode { early, late, hold, lateHold, done, finalDone, beforeP, afterP, overflow, serviceWord, finishSuspended }
struct CiControl
{
    CiMode mode;
    shared uint midCalls, leafArrived, leafGo, custodyReleased, hookArrived, hookGo;
    shared uint activeSeen, rootDestroyed, midDestroyed, leafDestroyed, returnCalls, leafReturned, midReturned;
    ulong value, result;
    ulong emitter; bool seal;
    shared uint emitterReturns, pPaused, descendantReleased, armPolling, pollEntered, midFrees, leafFrees;
    void* midState; void* leafState;
}
struct CiAlloc { Counts* counts; CiControl* c; }
void* ciAllocate(void* context, size_t bytes, size_t alignment) nothrow @nogc @system
{ return allocate((cast(CiAlloc*) context).counts, bytes, alignment); }
void ciDeallocate(void* context, void* ptr, size_t bytes, size_t alignment) nothrow @nogc @system
{
    auto a = cast(CiAlloc*) context; auto c = a.c;
    if (ptr is c.midState || ptr is c.leafState)
    {
        namedCheck(portsThreadId() != c.emitter, "cont child state free on consumer");
        if (ptr is c.midState) namedCheck(atomicFetchAdd!(MemoryOrder.raw)(c.midFrees, 1u) == 0, "cont mid state freed once");
        else namedCheck(atomicFetchAdd!(MemoryOrder.raw)(c.leafFrees, 1u) == 0, "cont leaf state freed once");
    }
    deallocate(a.counts, ptr, bytes, alignment);
}
ActorAllocator ciPolicy(ref CiAlloc a) nothrow @nogc @system
{ return ActorAllocator(&a, &ciAllocate, &ciDeallocate); }
uint ciRole; // TLS: 1=member, 2=leaf, 3=polling parent
bool ciEmitter, ciSawLeaf;
uint ciMidsInConsume;
struct CiLeaf
{
    CiControl* c;
    ~this() nothrow @nogc @system
    { if (c !is null) { check(portsThreadId() != c.emitter); atomicFetchAdd!(MemoryOrder.raw)(c.leafDestroyed, 1u); } }
}
ulong ciLeaf(scope ref PrivateBorrow!CiLeaf b, scope ref PrivateContext) nothrow @nogc @system
{
    ciRole = 2; ciSawLeaf = true;
    b.value.c.leafState = &b.value();
    atomicStore!(MemoryOrder.raw)(b.value.c.leafArrived, 1u);
    awaitRaw(b.value.c.leafGo, 1u, "cont leaf gate");
    b.value.c.value = portsValue(7, 13);
    return b.value.c.value;
}
struct CiMid
{
    CiControl* c; PrivateChildPark!(CiLeaf, ulong)* leaves; uint phase;
    ~this() nothrow @nogc @system
    {
        if (c is null) return;
        namedCheck(portsThreadId() != c.emitter, "cont final stored destructor on consumer");
        check(atomicLoad!(MemoryOrder.raw)(c.leafDestroyed) == 1 || c.mode == CiMode.lateHold || c.mode == CiMode.serviceWord);
        namedCheck(atomicFetchAdd!(MemoryOrder.raw)(c.midDestroyed, 1u) == 0, "cont final stored instance once");
    }
}
PrivateChildStep!ulong ciMid(scope ref PrivateBorrow!CiMid b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    ciRole = 1; ++ciMidsInConsume; auto m = &b.value(); auto c = m.c;
    atomicFetchAdd!(MemoryOrder.raw)(c.midCalls, 1u);
    if (m.phase++ == 0)
    {
        c.midState = m;
        version (AntfarmActorTestHooks)
        {
            if (c.mode == CiMode.serviceWord)
            {
                check(privateTestServiceWord(ctx) != 0);
                cast(void) privateTestRootService(ctx);
                return typeof(return).done(0);
            }
        }
        if (c.mode == CiMode.lateHold) return typeof(return).waitChildren();
        m.leaves = ctx.createChildren!(CiLeaf, ulong)(1);
        check(m.leaves.spawn(ctx, CiLeaf(c)) == PrivateSpawnResult.spawned);
        version (AntfarmActorTestHooks)
            if (c.mode == CiMode.overflow) privateTestSetChildCredits(ctx, uint.max);
        check(m.leaves.startFinal!ciLeaf(ctx) == PrivateStartResult.started);
        if (c.mode == CiMode.done || c.mode == CiMode.finalDone) return typeof(return).done(portsValue(9, 1));
        return typeof(return).waitChildren();
    }
    if (c.mode == CiMode.lateHold) return typeof(return).done(31);
    auto r = m.leaves.results(ctx);
    namedCheck(r.length == 1 && r[0] == portsValue(7, 13) && c.value == r[0], "cont descendant result visible");
    return typeof(return).done(r[0]);
}
struct CiRoot
{
    CiControl* c; PrivateChildPark!(CiMid, ulong)* mids; uint phase; bool checked;
    ~this() nothrow @nogc @system
    { if (c !is null) atomicStore!(MemoryOrder.raw)(c.rootDestroyed, 1u); }
}
PrivateRootDisposition ciRoot(scope ref PrivateBorrow!CiRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    ciRole = 3; auto r = &b.value(); auto c = r.c;
    if (r.phase++ == 0)
    {
        r.mids = ctx.createChildren!(CiMid, ulong)(1, 1);
        check(r.mids.spawn(ctx, CiMid(c)) == PrivateSpawnResult.spawned);
        auto start = c.mode == CiMode.finalDone ? r.mids.startFinal!ciMid(ctx) : r.mids.start!ciMid(ctx);
        check(start == PrivateStartResult.started);
        return c.seal ? PrivateRootDisposition.waitChildren : PrivateRootDisposition.again;
    }
    if ((c.mode == CiMode.beforeP || c.mode == CiMode.afterP) && atomicLoad!(MemoryOrder.raw)(c.armPolling))
    {
        atomicStore!(MemoryOrder.raw)(c.pollEntered, 1u);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (!r.mids.finished(ctx))
        {
            if (!r.checked && c.mode == CiMode.beforeP && atomicLoad!(MemoryOrder.raw)(c.pPaused))
            {
                check(r.mids.start!ciMid(ctx) == PrivateStartResult.waveActive);
                r.checked = true; atomicStore!(MemoryOrder.raw)(c.activeSeen, 1u);
            }
            namedCheck(MonoTime.currTime < deadline, "cont polling parent join deadline"); pause();
        }
    }
    if (!r.mids.finished(ctx))
    {
        if (!r.checked && ((c.mode == CiMode.hold || c.mode == CiMode.done || c.mode == CiMode.finalDone)
            && atomicLoad!(MemoryOrder.raw)(c.custodyReleased)
            || c.mode == CiMode.lateHold && atomicLoad!(MemoryOrder.raw)(c.midReturned) >= 1))
        {
            namedCheck(r.mids.start!ciMid(ctx) == PrivateStartResult.waveActive, "cont suspended wave rejects start");
            r.checked = true; atomicStore!(MemoryOrder.raw)(c.activeSeen, 1u);
        }
        if (c.mode == CiMode.finishSuspended && atomicLoad!(MemoryOrder.raw)(c.custodyReleased))
            return PrivateRootDisposition.finish;
        return PrivateRootDisposition.again;
    }
    auto values = r.mids.results(ctx); check(values.length == 1);
    c.result = values[0];
    auto expected = c.mode == CiMode.done || c.mode == CiMode.finalDone ? portsValue(9, 1)
        : c.mode == CiMode.lateHold ? 31 : portsValue(7, 13);
    check(c.result == expected);
    check(atomicLoad!(MemoryOrder.raw)(c.midCalls) == (c.mode == CiMode.done || c.mode == CiMode.finalDone ? 1 : 2));
    if (c.mode == CiMode.finalDone) check(r.mids.start!ciMid(ctx) == PrivateStartResult.empty);
    return PrivateRootDisposition.finish;
}

version (AntfarmActorTestHooks)
{
    __gshared CiControl* ciControl;
    void ciHook(ActorTestPoint point, ActorInboxNode*) nothrow @nogc @system
    {
        auto c = ciControl;
        if (c.mode == CiMode.early && point == ActorTestPoint.privateChildCustodyAfterRelease
            && atomicLoad!(MemoryOrder.raw)(c.leafDestroyed))
            atomicStore!(MemoryOrder.raw)(c.descendantReleased, 1u);
        if (point == ActorTestPoint.privateChildCustodyAfterRelease && ciRole == 1)
        {
            atomicStore!(MemoryOrder.raw)(c.custodyReleased, 1u);
            if (c.mode == CiMode.lateHold && atomicLoad!(MemoryOrder.raw)(c.midCalls) == 1)
            {
                atomicStore!(MemoryOrder.raw)(c.hookArrived, 1u);
                awaitRaw(c.hookGo, 1u, "cont late H seam");
            }
        }
        bool block = c.mode == CiMode.early && point == ActorTestPoint.privateChildCustodyBeforeRelease
            || c.mode == CiMode.late && point == ActorTestPoint.privateRootAfterIdleBeforeCredit;
        if (block && cas!(MemoryOrder.raw, MemoryOrder.raw)(&c.hookArrived, 0u, 1u))
        {
            if (c.mode == CiMode.late)
            {
                namedCheck(!ciEmitter, "cont late descendant finish owned by consumer");
                namedCheck(atomicLoad!(MemoryOrder.raw)(c.custodyReleased) == 1,
                    "cont late activation custody released before descendant finish");
                check(atomicLoad!(MemoryOrder.raw)(c.leafArrived) == 1);
                check(atomicLoad!(MemoryOrder.raw)(c.leafGo) == 1);
            }
            auto deadline = MonoTime.currTime + hangTimeout;
            while (!atomicLoad!(MemoryOrder.raw)(c.hookGo))
            {
                if (MonoTime.currTime >= deadline)
                {
                    fprintf(stderr, "CI stalled mode=%u emitter=%u leafArrived=%u leafGo=%u leafDestroyed=%u leafReturned=%u midCalls=%u custodyReleased=%u hookGo=%u returnCalls=%u midReturned=%u\n",
                        cast(uint)c.mode, ciEmitter, atomicLoad!(MemoryOrder.raw)(c.leafArrived), atomicLoad!(MemoryOrder.raw)(c.leafGo),
                        atomicLoad!(MemoryOrder.raw)(c.leafDestroyed), atomicLoad!(MemoryOrder.raw)(c.leafReturned), atomicLoad!(MemoryOrder.raw)(c.midCalls),
                        atomicLoad!(MemoryOrder.raw)(c.custodyReleased), atomicLoad!(MemoryOrder.raw)(c.hookGo),
                        atomicLoad!(MemoryOrder.raw)(c.returnCalls), atomicLoad!(MemoryOrder.raw)(c.midReturned));
                    namedCheck(false, "cont final owner seam");
                }
                pause();
            }
        }
        if (point == ActorTestPoint.privateChildReturnBeforeCas)
        {
            atomicFetchAdd!(MemoryOrder.raw)(c.returnCalls, 1u);
            if (ciEmitter) atomicFetchAdd!(MemoryOrder.raw)(c.emitterReturns, 1u);
        }
        if ((c.mode == CiMode.beforeP && point == ActorTestPoint.privateResumeBeforeUnschedule)
            || (c.mode == CiMode.afterP && point == ActorTestPoint.privateResumeAfterUnschedule))
        {
            atomicStore!(MemoryOrder.raw)(c.pPaused, 1u);
            awaitRaw(c.midReturned, 2u, "cont P callbacks complete");
            if (c.mode == CiMode.beforeP)
            {
                auto deadline = MonoTime.currTime + hangTimeout;
                while (atomicLoad!(MemoryOrder.raw)(c.activeSeen) == 0)
                { pause(); namedCheck(MonoTime.currTime < deadline, "cont P pins wave before unschedule"); }
                check(atomicLoad!(MemoryOrder.raw)(c.rootDestroyed) == 0);
            }
            else awaitRaw(c.rootDestroyed, 1u, "cont park disposed after P release");
        }
    }
}

void contInterleave(PrivateRootReclamation reclaim)(CiMode mode)
{
    version (AntfarmActorTestHooks)
    {
        Counts counts; CiControl c; c.mode = mode; c.emitter = portsThreadId();
        auto farm = AntFarm.create(); scope(exit) farm.destroy();
        auto token = farm.registerProducer(Tier.small); scope(exit) farm.unregisterProducer(token);
        CiAlloc allocation = CiAlloc(&counts, &c);
        auto park = PrivateRootPark!(CiRoot, ciRoot, reclaim).create(farm, 1, 1, ciPolicy(allocation));
        check(park.spawn(CiRoot(&c)) == PrivateSpawnResult.spawned);
        ciControl = &c; setActorTestHook(&ciHook);
        scope(exit) { setActorTestHook(null); ciControl = null; }
        shared uint stop;
        Thread[] workers;
        foreach (_; 0 .. 5)
        {
            auto worker = new Thread({
                ConsumerView view; check(view.subscribe(farm) >= 0);
                scope(exit) view.unsubscribe();
                while (atomicLoad!(MemoryOrder.raw)(stop) == 0)
                {
                    ciRole = 0; ciSawLeaf = false; ciMidsInConsume = 0;
                    auto consumed = view.consumeNext();
                    if (ciSawLeaf) atomicStore!(MemoryOrder.raw)(c.leafReturned, 1u);
                    if (ciMidsInConsume) atomicFetchAdd!(MemoryOrder.raw)(c.midReturned, ciMidsInConsume);
                    if (!consumed) pause();
                }
            });
            workers ~= worker; worker.start();
        }
        scope(exit) { atomicStore!(MemoryOrder.raw)(stop, 1u); foreach (worker; workers) worker.join(); }
        ciEmitter = true; scope(exit) ciEmitter = false;
        auto deadline = MonoTime.currTime + hangTimeout;
        bool opened, unblocked;
        while (park.live)
        {
            park.pump(token);
            if (mode == CiMode.early)
            {
                if (atomicLoad!(MemoryOrder.raw)(c.hookArrived))
                {
                    atomicStore!(MemoryOrder.raw)(c.leafGo, 1u);
                    if (atomicLoad!(MemoryOrder.raw)(c.descendantReleased) && !unblocked)
                    {
                        check(atomicLoad!(MemoryOrder.raw)(c.returnCalls) == 0);
                        atomicStore!(MemoryOrder.raw)(c.hookGo, 1u); unblocked = true;
                    }
                }
            }
            else if (mode == CiMode.lateHold)
            {
                if (atomicLoad!(MemoryOrder.raw)(c.midReturned) >= 1 && !unblocked)
                {
                    namedCheck(atomicLoad!(MemoryOrder.raw)(c.rootDestroyed) == 0,
                        "cont old activation table still pins cohort after resume");
                    if (atomicLoad!(MemoryOrder.raw)(c.activeSeen))
                    { atomicStore!(MemoryOrder.raw)(c.hookGo, 1u); unblocked = true; }
                }
            }
            else
            {
                if (mode != CiMode.finishSuspended && atomicLoad!(MemoryOrder.raw)(c.custodyReleased) && !opened
                    && (mode != CiMode.late || atomicLoad!(MemoryOrder.raw)(c.leafArrived)))
                {
                    if (mode == CiMode.beforeP || mode == CiMode.afterP)
                    {
                        if (atomicLoad!(MemoryOrder.raw)(c.midReturned) == 0) continue;
                        atomicStore!(MemoryOrder.raw)(c.armPolling, 1u);
                        if (atomicLoad!(MemoryOrder.raw)(c.pollEntered) == 0) continue;
                    }
                    if (mode == CiMode.hold || mode == CiMode.done || mode == CiMode.finalDone)
                    {
                        if (atomicLoad!(MemoryOrder.raw)(c.activeSeen) == 0) continue;
                        check(atomicLoad!(MemoryOrder.raw)(c.midCalls) == 1);
                    }
                    atomicStore!(MemoryOrder.raw)(c.leafGo, 1u); opened = true;
                }
                if (mode == CiMode.late && atomicLoad!(MemoryOrder.raw)(c.hookArrived) && !unblocked)
                {
                    check(atomicLoad!(MemoryOrder.raw)(c.midCalls) == 1);
                    atomicStore!(MemoryOrder.raw)(c.hookGo, 1u); unblocked = true;
                }
            }
            namedCheck(MonoTime.currTime < deadline, "cont interleave completion deadline");
        }
        if (mode == CiMode.late)
            namedCheck(opened && unblocked && atomicLoad!(MemoryOrder.raw)(c.hookArrived) == 1,
                "cont late descendant notification held and released");
        park.destroy();
        check(atomicLoad!(MemoryOrder.raw)(c.midDestroyed) == 1 && atomicLoad!(MemoryOrder.raw)(c.midFrees) == 1);
        check(atomicLoad!(MemoryOrder.raw)(c.leafFrees) == (mode == CiMode.lateHold ? 0 : 1));
        check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
    }
}

struct CrControl
{
    uint* calls; uint* waves; ulong* writes;
    size_t count = 8, limit = 64;
    uint rounds = 6, completed;
    bool subset, admission, casTest, fifoRace;
    shared uint firstAtCas, firstGo, secondGo, firstReturned, secondReturned, casCalls, firstCalls, secondCalls, secondStarted;
}
uint crIndex; bool crMember, crSawFirst, crSawSecond;
struct CrMember { CrControl* c; uint index, phase, wave; }
PrivateChildStep!ulong crResult(scope ref PrivateBorrow!CrMember b, scope ref PrivateContext)
    nothrow @nogc @system
{
    auto m = &b.value(); auto c = m.c; crMember = true; crIndex = m.index;
    if (m.index == 0) { crSawFirst = true; atomicFetchAdd!(MemoryOrder.raw)(c.firstCalls, 1u); }
    if (m.index == 1) { crSawSecond = true; atomicFetchAdd!(MemoryOrder.raw)(c.secondCalls, 1u); }
    ++c.calls[m.index];
    if ((c.casTest || c.fifoRace) && m.index == 1 && m.phase == 0)
    {
        atomicStore!(MemoryOrder.raw)(c.secondStarted, 1u);
        awaitRaw(c.secondGo, 1u, "cont second member gate");
    }
    if ((c.admission || c.casTest || m.index % 2 == 0) && m.phase++ < 2)
    {
        c.writes[m.index] = portsValue(m.wave + 1, m.index);
        return typeof(return).waitChildren();
    }
    if (c.admission || c.casTest || m.index % 2 == 0)
        check(c.writes[m.index] == portsValue(m.wave + 1, m.index));
    m.phase = 0; c.waves[m.index] = ++m.wave;
    return typeof(return).done(portsValue(m.wave, m.index));
}
PrivateChildDisposition crVoid(scope ref PrivateBorrow!CrMember b, scope ref PrivateContext)
    nothrow @nogc @system
{
    auto m = &b.value(); ++m.c.calls[m.index];
    if (m.phase++ < 2) return PrivateChildDisposition.waitChildren;
    m.phase = 0; m.c.waves[m.index] = ++m.wave;
    return PrivateChildDisposition.done;
}
ulong crPlainResult(scope ref PrivateBorrow!CrMember b, scope ref PrivateContext)
    nothrow @nogc @system
{ ++b.value.c.calls[b.value.index]; b.value.c.waves[b.value.index] = ++b.value.wave; return portsValue(b.value.wave, b.value.index); }
void crPlain(scope ref PrivateBorrow!CrMember b, scope ref PrivateContext)
    nothrow @nogc @system
{ ++b.value.c.calls[b.value.index]; b.value.c.waves[b.value.index] = ++b.value.wave; }
struct CrRoot { CrControl* c; PrivateChildPark!(CrMember, ulong)* members; uint phase; }
PrivateRootDisposition crRoot(scope ref PrivateBorrow!CrRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto r = &b.value(); auto c = r.c;
    if (r.phase)
    {
        auto values = r.members.results(ctx);
        bool resultWave = (r.phase - 1) % 4 < 2;
        uint[4] selected = [7, 0, 5, 2];
        auto members = r.members.subsetMembers(ctx);
        if (c.subset) check(members == selected[]);
        else check(members.length == 0);
        namedCheck(values.length == (resultWave ? c.subset ? 4 : c.count : 0), "cont void operation clears results");
        foreach (i, value; values)
        {
            auto index = c.subset ? selected[i] : i;
            namedCheck(value == portsValue(c.waves[index], index), "cont participant ordered final result tag");
        }
        ++c.completed;
        if (r.phase == c.rounds) return PrivateRootDisposition.finish;
    }
    else
    {
        r.members = ctx.createChildren!(CrMember, ulong)(c.count, PrivateCohortOptions(c.limit, c.subset));
        check(r.members !is null);
        foreach (i; 0 .. c.count) check(r.members.spawn(ctx, CrMember(c, cast(uint) i)) == PrivateSpawnResult.spawned);
    }
    uint[4] selected = [7, 0, 5, 2];
    PrivateStartResult start;
    final switch (r.phase++ % 4)
    {
        case 0: start = c.subset ? r.members.startSubset!crResult(ctx, selected[]) : r.members.start!crResult(ctx); break;
        case 1: start = c.subset ? r.members.startSubset!crPlainResult(ctx, selected[]) : r.members.start!crPlainResult(ctx); break;
        case 2: start = c.subset ? r.members.startSubset!crVoid(ctx, selected[]) : r.members.start!crVoid(ctx); break;
        case 3: start = c.subset ? r.members.startSubset!crPlain(ctx, selected[]) : r.members.start!crPlain(ctx); break;
    }
    check(start == PrivateStartResult.started);
    return PrivateRootDisposition.waitChildren;
}

static assert(__traits(compiles, (PrivateChildPark!(CrMember, ulong)* p, ref PrivateContext c) { p.start!crResult(c); p.startFinal!crResult(c); p.start!crVoid(c); p.start!crPlainResult(c); p.start!crPlain(c); }));
static assert(__traits(compiles, (PrivateChildPark!CrMember* p, ref PrivateContext c) { p.start!crVoid(c); p.start!crPlain(c); }));
static assert(!__traits(compiles, (PrivateChildPark!CrMember* p, ref PrivateContext c) { p.start!crResult(c); }));
static assert(!__traits(compiles, (PrivateChildPark!(CrMember, uint)* p, ref PrivateContext c) { p.start!crResult(c); }));
static assert(!__traits(compiles, PrivateChildPark!(CrMember, PrivateChildDisposition).init));
static assert(!__traits(compiles, PrivateChildPark!(CrMember, PrivateChildStep!ulong).init));
static assert(!__traits(compiles, PrivateChildStep!void.init));
static assert(!__traits(compiles, PrivateChildStep!(PrivateChildStep!int).init));
static assert(!__traits(compiles, PrivateChildStep!PrivateChildDisposition.init));

void contResults(PrivateRootReclamation reclaim)(bool subset)
{
    Counts counts; uint[8] calls, waves; ulong[8] writes;
    CrControl c = CrControl(calls.ptr, waves.ptr, writes.ptr); c.subset = subset;
    auto rig = WorkerRig.open(5); scope(exit) rig.close();
    auto park = PrivateRootPark!(CrRoot, crRoot, reclaim).create(rig.farm, 1, 64, policy(counts));
    check(park.spawn(CrRoot(&c)) == PrivateSpawnResult.spawned);
    rig.drain(park, "cont results drain");
    foreach (i; 0 .. 8)
    {
        bool selected = !subset || i == 7 || i == 0 || i == 5 || i == 2;
        check(waves[i] == (selected ? 6 : 0));
        check(calls[i] == (selected ? i % 2 == 0 ? 12 : 8 : 0));
    }
    park.destroy(); check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
}

version (AntfarmWriteAuditHooks)
{
    __gshared uint* contPublications;
    void contPublicationHook(AntFarm*, WriteAuditPhase phase, ulong, ulong) nothrow @nogc @system
    { if (phase == WriteAuditPhase.tablePublished) ++*contPublications; }
}

void contAdmission(PrivateRootReclamation reclaim)(size_t count, size_t limit)
{
    Counts counts;
    auto calls = new uint[count]; auto waves = new uint[count]; auto writes = new ulong[count];
    CrControl c = CrControl(calls.ptr, waves.ptr, writes.ptr, count, limit, 1); c.admission = true;
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, limit == 64 ? 94 : limit == 256 ? 265 : 4096);
    scope(exit) rig.close();
    auto park = PrivateRootPark!(CrRoot, crRoot, reclaim).create(rig.farm, 1, 256, policy(counts));
    check(park.spawn(CrRoot(&c)) == PrivateSpawnResult.spawned);
    park.pump(rig.token); rig.consumeAll();
    auto deadline = MonoTime.currTime + hangTimeout;
    foreach (_; 0 .. count + 2) park.pump(rig.token);
    rig.consumeAll();
    foreach (n; calls) check(n == 1);
    enum fillCount = 300000;
    auto fillerResults = fillerSlots(fillCount); scope(exit) free(fillerResults.ptr);
    auto filler = Park.create(rig.farm, fillCount, limit == 64 ? 64 : 256);
    foreach (i; 0 .. fillCount) check(filler.spawn(State(fillerResults.ptr + i, 1)) == PrivateSpawnResult.spawned);
    size_t admitted;
    while (true) { auto n = filler.pump(rig.token); if (!n) break; admitted += n; check(MonoTime.currTime < deadline); }
    check(admitted > 0 && admitted < fillCount);
    auto before = calls.dup;
    version (AntfarmWriteAuditHooks)
    {
        uint publications;
        contPublications = &publications; writeAuditHook = &contPublicationHook;
        park.pump(rig.token);
        writeAuditHook = null; contPublications = null;
        namedCheck(publications == 0, "cont full Farm gives zero resume admission");
    }
    else park.pump(rig.token);
    check(calls == before);
    while (filler.live) { rig.consumeAll(); filler.pump(rig.token); check(MonoTime.currTime < deadline); }
    filler.destroy();
    park.pump(rig.token); rig.consumeAll();
    if (limit > 1)
    {
        size_t changed; foreach (i; 0 .. count) changed += calls[i] != before[i];
        namedCheck(changed > 0 && changed < limit, "cont partial resume admission accepted prefix");
    }
    rig.drain(park, "cont admission retry deadline");
    foreach (i; 0 .. count) check(calls[i] == 3 && waves[i] == 1);
    check(c.completed == 1);
    park.destroy(); check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
}

version (AntfarmActorTestHooks)
{
    __gshared CrControl* crControl;
    void crCasHook(ActorTestPoint point, ActorInboxNode*) nothrow @nogc @system
    {
        if (point != ActorTestPoint.privateChildReturnBeforeCas) return;
        auto c = crControl;
        atomicFetchAdd!(MemoryOrder.raw)(c.casCalls, 1u);
        if (crIndex == 0 && cas!(MemoryOrder.raw, MemoryOrder.raw)(&c.firstAtCas, 0u, 1u))
            awaitRaw(c.firstGo, 1u, "cont first CAS release");
    }
}

void contCasRetry(PrivateRootReclamation reclaim)()
{
    version (AntfarmActorTestHooks)
    {
        Counts counts; uint[2] calls, waves; ulong[2] writes;
        CrControl c = CrControl(calls.ptr, waves.ptr, writes.ptr, 2, 1, 1); c.casTest = true;
        auto farm = AntFarm.create(); scope(exit) farm.destroy();
        auto token = farm.registerProducer(Tier.small); scope(exit) farm.unregisterProducer(token);
        auto park = PrivateRootPark!(CrRoot, crRoot, reclaim).create(farm, 1, 64, policy(counts));
        check(park.spawn(CrRoot(&c)) == PrivateSpawnResult.spawned);
        crControl = &c; setActorTestHook(&crCasHook);
        scope(exit) { setActorTestHook(null); crControl = null; }
        shared uint stop; Thread[] threads;
        foreach (_; 0 .. 2)
        {
            auto t = new Thread({
                ConsumerView view; check(view.subscribe(farm) >= 0); scope(exit) view.unsubscribe();
                while (!atomicLoad!(MemoryOrder.raw)(stop))
                {
                    crMember = false; crSawFirst = false; crSawSecond = false;
                    auto consumed = view.consumeNext();
                    if (crSawFirst) atomicStore!(MemoryOrder.raw)(c.firstReturned, 1u);
                    if (crSawSecond) atomicStore!(MemoryOrder.raw)(c.secondReturned, 1u);
                    if (!consumed) pause();
                }
            }); threads ~= t; t.start();
        }
        scope(exit) { atomicStore!(MemoryOrder.raw)(stop, 1u); foreach (t; threads) t.join(); }
        auto deadline = MonoTime.currTime + hangTimeout;
        while (!atomicLoad!(MemoryOrder.raw)(c.firstAtCas)) { park.pump(token); check(MonoTime.currTime < deadline); }
        while (!atomicLoad!(MemoryOrder.raw)(c.secondStarted)) { park.pump(token); check(MonoTime.currTime < deadline); }
        atomicStore!(MemoryOrder.raw)(c.secondGo, 1u);
        awaitRaw(c.secondReturned, 1u, "cont competing CAS published");
        atomicStore!(MemoryOrder.raw)(c.firstGo, 1u);
        awaitRaw(c.firstReturned, 1u, "cont first CAS retry completed before drain");
        check(atomicLoad!(MemoryOrder.raw)(c.casCalls) >= 3);
        while (park.live) { park.pump(token); check(MonoTime.currTime < deadline); }
        check(calls[0] == 3 && calls[1] == 3);
        park.destroy(); check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
    }
}

version (AntfarmWriteAuditHooks) version (AntfarmActorTestHooks)
{
    struct CsControl { CiControl* c; shared uint work, rootReturned, stop, ready; uint tables, allPublications; bool armed; }
    __gshared CsControl* csControl;
    void csPublished(AntFarm*, WriteAuditPhase phase, ulong, ulong) nothrow @nogc @system
    {
        if (phase != WriteAuditPhase.tablePublished) return;
        auto s = csControl;
        ++s.allPublications;
        if (!s.armed || ++s.tables != 1) return;
        atomicStore!(MemoryOrder.raw)(s.work, 3u);
        awaitRaw(s.c.leafReturned, 1u, "cont seal callback returned before emitter seal");
        check(atomicLoad!(MemoryOrder.raw)(s.c.midDestroyed) == 0);
        check(atomicLoad!(MemoryOrder.raw)(s.c.returnCalls) == 0);
    }

    void contSealFinalOwner(PrivateRootReclamation reclaim)()
    {
        Counts counts; CiControl c; c.mode = CiMode.finalDone; c.emitter = portsThreadId(); c.seal = true;
        CsControl s; s.c = &c;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096); scope(exit) rig.close();
        CiAlloc allocation = CiAlloc(&counts, &c);
        auto park = PrivateRootPark!(CiRoot, ciRoot, reclaim).create(rig.farm, 1, 1, ciPolicy(allocation));
        check(park.spawn(CiRoot(&c)) == PrivateSpawnResult.spawned);
        ciControl = &c; setActorTestHook(&ciHook); ciEmitter = true;
        scope(exit) { setActorTestHook(null); ciControl = null; ciEmitter = false; }
        csControl = &s; writeAuditHook = &csPublished;
        auto worker = new Thread({
            ConsumerView view; check(view.subscribe(rig.farm) >= 0); scope(exit) view.unsubscribe();
            atomicStore!(MemoryOrder.raw)(s.ready, 1u);
            awaitRaw(s.work, 1u, "cont seal root go");
            do view.consumeNext(); while (ciRole != 3);
            atomicStore!(MemoryOrder.raw)(s.rootReturned, 1u);
            awaitRaw(s.work, 2u, "cont seal member go");
            do view.consumeNext(); while (ciRole != 1);
            atomicStore!(MemoryOrder.raw)(c.midReturned, 1u);
            auto deadline = MonoTime.currTime + hangTimeout;
            while (atomicLoad!(MemoryOrder.raw)(s.work) != 3)
            {
                if (atomicLoad!(MemoryOrder.raw)(s.work) == 4) { ciRole = 0; view.consumeNext(); }
                else pause();
                namedCheck(MonoTime.currTime < deadline, "cont seal leaf go");
            }
            do view.consumeNext(); while (ciRole != 2);
            atomicStore!(MemoryOrder.raw)(c.leafReturned, 1u);
            while (!atomicLoad!(MemoryOrder.raw)(s.stop)) { ciRole = 0; if (!view.consumeNext()) pause(); }
        }); worker.start(); awaitRaw(s.ready, 1u, "cont seal worker subscribed");
        scope(exit) { atomicStore!(MemoryOrder.raw)(s.stop, 1u); worker.join(); writeAuditHook = null; csControl = null; }
        park.pump(rig.token); atomicStore!(MemoryOrder.raw)(s.work, 1u);
        awaitRaw(s.rootReturned, 1u, "cont seal root started children");
        park.pump(rig.token); atomicStore!(MemoryOrder.raw)(s.work, 2u);
        awaitRaw(c.midReturned, 1u, "cont seal done with outstanding tail");
        enum fillCount = 300000;
        auto results = fillerSlots(fillCount); scope(exit) free(results.ptr);
        auto filler = Park.create(rig.farm, fillCount, 256);
        foreach (i; 0 .. fillCount) check(filler.spawn(State(results.ptr + i, 1)) == PrivateSpawnResult.spawned);
        while (filler.pump(rig.token)) {}
        auto before = s.allPublications;
        park.pump(rig.token);
        namedCheck(s.allPublications == before, "cont seal descendant zero admission");
        check(atomicLoad!(MemoryOrder.raw)(c.leafArrived) == 0);
        atomicStore!(MemoryOrder.raw)(s.work, 4u);
        while (filler.live) { rig.consumeAll(); filler.pump(rig.token); }
        filler.destroy();
        atomicStore!(MemoryOrder.raw)(c.leafGo, 1u);
        s.armed = true;
        park.pump(rig.token);
        namedCheck(atomicLoad!(MemoryOrder.raw)(c.emitterReturns) == 1, "cont emitter seal owns terminal child return");
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live) { park.pump(rig.token); check(MonoTime.currTime < deadline); }
        check(atomicLoad!(MemoryOrder.raw)(c.midCalls) == 1);
        check(atomicLoad!(MemoryOrder.raw)(c.midDestroyed) == 1);
        check(atomicLoad!(MemoryOrder.raw)(c.midFrees) == 1 && atomicLoad!(MemoryOrder.raw)(c.leafFrees) == 1);
        park.destroy(); check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
    }
}

void contDeath()
{
    version (linux) version (AntfarmActorTestHooks)
    {
        check(diedWithMessage("cont-counter-exhaustion", "antfarm fatal: private join credit overflow"));
        check(diedWithMessage("cont-finish-suspended", "antfarm fatal: retire private actor with active child wave"));
        version (assert)
            check(diedWithMessage("cont-child-service-word", "antfarm fatal: private entry: service read on a child"));
        writeln("PASS cont counter exhaustion, suspended finish, and nonzero child service-word deaths");
    }
}

version (AntfarmWriteAuditHooks)
{
    struct CfControl { CrControl* c; shared uint ready, go, returned, stop; uint publications; }
    __gshared CfControl* cfControl;
    void cfPublished(AntFarm*, WriteAuditPhase phase, ulong, ulong) nothrow @nogc @system
    {
        if (phase != WriteAuditPhase.tablePublished) return;
        auto c = cfControl;
        if (++c.publications != 1) return;
        atomicStore!(MemoryOrder.raw)(c.go, 1u);
        awaitRaw(c.returned, 1u, "cont FIFO accepted prefix returned before write returns");
        if (c.c.limit == 1)
            namedCheck(atomicLoad!(MemoryOrder.raw)(c.c.firstCalls) == 2 && atomicLoad!(MemoryOrder.raw)(c.c.secondCalls) == 1,
                "cont partial FIFO accepts A and retains B");
    }

    void contFifo(PrivateRootReclamation reclaim)(size_t count, size_t limit = 2)
    {
        Counts counts; uint[3] calls, waves; ulong[3] writes;
        CrControl c = CrControl(calls.ptr, waves.ptr, writes.ptr, count, limit, 1); c.admission = true;
        CfControl f; f.c = &c;
        auto rig = InlineRig.open(); scope(exit) rig.close();
        auto park = PrivateRootPark!(CrRoot, crRoot, reclaim).create(rig.farm, 1, 64, policy(counts));
        check(park.spawn(CrRoot(&c)) == PrivateSpawnResult.spawned);
        park.pump(rig.token); rig.consumeAll();
        foreach (_; 0 .. 4) park.pump(rig.token);
        rig.consumeAll();
        foreach (i; 0 .. count) check(calls[i] == 1);
        cfControl = &f; writeAuditHook = &cfPublished;
        auto worker = new Thread({
            ConsumerView other; check(other.subscribe(rig.farm) >= 0); scope(exit) other.unsubscribe();
            atomicStore!(MemoryOrder.raw)(f.ready, 1u);
            awaitRaw(f.go, 1u, "cont FIFO publication go");
            while (!atomicLoad!(MemoryOrder.raw)(f.stop))
            {
                auto consumed = other.consumeNext();
                if (atomicLoad!(MemoryOrder.raw)(c.firstCalls) >= 2
                    && (limit == 1 || atomicLoad!(MemoryOrder.raw)(c.secondCalls) >= 2))
                    atomicStore!(MemoryOrder.raw)(f.returned, 1u);
                if (!consumed) pause();
            }
        }); worker.start(); awaitRaw(f.ready, 1u, "cont FIFO worker ready");
        scope(exit) { atomicStore!(MemoryOrder.raw)(f.stop, 1u); worker.join(); writeAuditHook = null; cfControl = null; }
        park.pump(rig.token);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live) { park.pump(rig.token); check(MonoTime.currTime < deadline); }
        foreach (i; 0 .. count) check(calls[i] == 3 && waves[i] == 1);
        park.destroy(); check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
    }
}

version (AntfarmActorTestHooks) version (AntfarmWriteAuditHooks)
{
    struct CfrControl { CrControl* c; shared uint ready, go, stop; bool armed; uint publications; }
    __gshared CfrControl* cfrControl;
    void cfrHook(ActorTestPoint point, ActorInboxNode*) nothrow @nogc @system
    {
        auto c = cfrControl.c;
        if (point == ActorTestPoint.privateChildCustodyAfterRelease)
        {
            if (crIndex == 0 && atomicLoad!(MemoryOrder.raw)(c.firstCalls) == 1)
                atomicStore!(MemoryOrder.raw)(c.firstReturned, 1u);
            if (crIndex == 1 && atomicLoad!(MemoryOrder.raw)(c.secondCalls) == 1)
                atomicStore!(MemoryOrder.raw)(c.secondReturned, 1u);
        }
        if (point == ActorTestPoint.privateChildReturnBeforeCas && crIndex == 0
            && atomicLoad!(MemoryOrder.raw)(c.firstCalls) == 2
            && cas!(MemoryOrder.raw, MemoryOrder.raw)(&c.firstAtCas, 0u, 1u))
            awaitRaw(c.firstGo, 1u, "cont FIFO A republish release");
    }
    void cfrPublished(AntFarm*, WriteAuditPhase phase, ulong, ulong) nothrow @nogc @system
    {
        if (phase != WriteAuditPhase.tablePublished) return;
        auto f = cfrControl; if (!f.armed || ++f.publications != 1) return;
        awaitRaw(f.c.firstAtCas, 1u, "cont full FIFO A republishing");
        atomicStore!(MemoryOrder.raw)(f.c.secondGo, 1u);
        awaitRaw(f.c.secondReturned, 1u, "cont full FIFO later B return published");
    }

    void contFifoOverlap(PrivateRootReclamation reclaim)()
    {
        Counts counts; uint[2] calls, waves; ulong[2] writes;
        CrControl c = CrControl(calls.ptr, waves.ptr, writes.ptr, 2, 1, 1); c.admission = true; c.fifoRace = true;
        CfrControl f; f.c = &c;
        auto rig = InlineRig.open(); scope(exit) rig.close();
        auto park = PrivateRootPark!(CrRoot, crRoot, reclaim).create(rig.farm, 1, 64, policy(counts));
        cfrControl = &f; setActorTestHook(&cfrHook); writeAuditHook = &cfrPublished;
        Thread[] workers;
        foreach (_; 0 .. 2)
        {
            auto t = new Thread({
                ConsumerView other; check(other.subscribe(rig.farm) >= 0); scope(exit) other.unsubscribe();
                atomicFetchAdd!(MemoryOrder.raw)(f.ready, 1u);
                awaitRaw(f.go, 1u, "cont FIFO overlap initial go");
                while (!atomicLoad!(MemoryOrder.raw)(f.stop)) if (!other.consumeNext()) pause();
            }); workers ~= t; t.start();
        }
        scope(exit)
        {
            atomicStore!(MemoryOrder.raw)(f.stop, 1u); foreach (t; workers) t.join();
            setActorTestHook(null); writeAuditHook = null; cfrControl = null;
        }
        awaitRaw(f.ready, 2u, "cont FIFO overlap consumers ready");
        check(park.spawn(CrRoot(&c)) == PrivateSpawnResult.spawned);
        park.pump(rig.token); rig.consumeAll();
        park.pump(rig.token); park.pump(rig.token);
        atomicStore!(MemoryOrder.raw)(f.go, 1u);
        awaitRaw(c.firstReturned, 1u, "cont FIFO only A returned initially");
        awaitRaw(c.secondStarted, 1u, "cont FIFO B activation held");
        check(atomicLoad!(MemoryOrder.raw)(c.secondReturned) == 0);
        f.armed = true;
        park.pump(rig.token);
        check(atomicLoad!(MemoryOrder.raw)(c.firstGo) == 0);
        park.pump(rig.token);
        atomicStore!(MemoryOrder.raw)(c.firstGo, 1u);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live) { park.pump(rig.token); check(MonoTime.currTime < deadline); }
        check(calls[0] == 3 && calls[1] == 3 && waves[0] == 1 && waves[1] == 1);
        park.destroy(); check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
    }
}

void phaseCont()
{
    contTree!(PrivateRootReclamation.emitter)();
    contTree!(PrivateRootReclamation.consumer)();
    contYield!(PrivateRootReclamation.emitter)();
    contYield!(PrivateRootReclamation.consumer)();
    foreach (mode; [CiMode.early, CiMode.late, CiMode.hold, CiMode.lateHold, CiMode.done, CiMode.finalDone, CiMode.beforeP, CiMode.afterP])
    { contInterleave!(PrivateRootReclamation.emitter)(mode); contInterleave!(PrivateRootReclamation.consumer)(mode); }
    foreach (subset; [false, true]) { contResults!(PrivateRootReclamation.emitter)(subset); contResults!(PrivateRootReclamation.consumer)(subset); }
    contTree!(PrivateRootReclamation.emitter)(64, 1); contTree!(PrivateRootReclamation.consumer)(64, 1);
    foreach (count; [513, 1025]) foreach (limit; [1, 64, 256])
    { contAdmission!(PrivateRootReclamation.emitter)(count, limit); contAdmission!(PrivateRootReclamation.consumer)(count, limit); }
    version (AntfarmWriteAuditHooks) foreach (n; [2, 3])
    { contFifo!(PrivateRootReclamation.emitter)(n); contFifo!(PrivateRootReclamation.consumer)(n); }
    version (AntfarmWriteAuditHooks)
    { contFifo!(PrivateRootReclamation.emitter)(2, 1); contFifo!(PrivateRootReclamation.consumer)(2, 1); }
    version (AntfarmActorTestHooks) version (AntfarmWriteAuditHooks)
    { contFifoOverlap!(PrivateRootReclamation.emitter)(); contFifoOverlap!(PrivateRootReclamation.consumer)(); }
    contCasRetry!(PrivateRootReclamation.emitter)(); contCasRetry!(PrivateRootReclamation.consumer)();
    version (AntfarmWriteAuditHooks) version (AntfarmActorTestHooks)
    { contSealFinalOwner!(PrivateRootReclamation.emitter)(); contSealFinalOwner!(PrivateRootReclamation.consumer)(); }
    writeln("PASS cont core, deterministic handoffs, results, admission, CAS and depth64 both policies");
}

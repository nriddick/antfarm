module phase_d_test;

import private_common;
import core_test : State, repeat, Park, BatchChild, batchChildOperation;
import antfarm.actors;
import antfarm;
import core.atomic;
import core.stdc.stdlib : free;
import core.thread : Thread;
import core.time : MonoTime;
import std.stdio : writeln;

struct CohortControl { ulong* results; size_t count; uint completed, busy; }
struct CohortRoot { PrivateChildPark!BatchChild* children; CohortControl* control; uint phase; }
PrivateRootDisposition cohortStep(scope ref PrivateBorrow!CohortRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto c = b.value.control;
    if (b.value.children is null)
    {
        b.value.children = ctx.createChildren!BatchChild(c.count);
        namedCheck(b.value.children !is null, "cohort create");
        foreach (i; 0 .. c.count)
            namedCheck(b.value.children.spawn(ctx, BatchChild(c.results + i)) == PrivateSpawnResult.spawned,
                "cohort spawn");
        namedCheck(b.value.children.start!batchChildOperation(ctx) == PrivateStartResult.started,
            "cohort first start");
        b.value.phase = 1;
        return PrivateRootDisposition.again;
    }
    if (!b.value.children.finished(ctx))
    {
        ++c.busy;
        return PrivateRootDisposition.again;
    }
    foreach (i; 0 .. c.count) namedCheck(c.results[i] == b.value.phase, "cohort exactly once per generation");
    c.completed = b.value.phase;
    if (b.value.phase == 3) return PrivateRootDisposition.finish;
    auto result = b.value.phase == 2 ? b.value.children.startFinal!batchChildOperation(ctx)
        : b.value.children.start!batchChildOperation(ctx);
    namedCheck(result == PrivateStartResult.started, "cohort reuse start");
    ++b.value.phase;
    return PrivateRootDisposition.again;
}

void childLargeCohort(size_t count)
{
    Counts counts;
    // Uniform ST geometry (SPEC 2g, one-word bodies: 40 + n words): a fresh
    // 265-word quota admits 225 of a requested 256 children and leaves zero,
    // so the following 41-word root needs writeImpl's automatic quota refresh.
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 265);
    scope(exit) rig.close();
    auto results = new ulong[count];
    CohortControl control = CohortControl(results.ptr, count);
    auto parent = PrivateRootPark!(CohortRoot, cohortStep).create(rig.farm, 1, 256, policy(counts));
    check(parent !is null);
    check(parent.spawn(CohortRoot(null, &control)) == PrivateSpawnResult.spawned);
    check(parent.pump(rig.token) == 1);
    rig.consumeAll();

    enum fillCount = 300000; // one ring word per uniform entry (SPEC 2g) fills the ring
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
        namedCheck(MonoTime.currTime < deadline, "cohort prefill timeout");
    }
    namedCheck(admitted > 0 && admitted < fillCount, "cohort Farm prefilled");
    version (AntfarmActorTestHooks)
    {
        PrivateHookControl hook;
        privateControl = &hook;
        setActorTestHook(&privateHook);
        // Mutation: delete `if (written == 0) releaseWave(wave);` in emit.
        // A rejected child table must release its speculative table credit.
        namedCheck(parent.pump(rig.token) == 0, "full Farm rejects child and polling root tables");
        namedCheck(atomicLoad!(MemoryOrder.raw)(hook.creditCalls) == 1, "child zero admission credit released");
        setActorTestHook(null);
        privateControl = null;
    }
    else namedCheck(parent.pump(rig.token) == 0, "full Farm rejects child and polling root tables");
    foreach (value; results) namedCheck(value == 0, "zero admission invokes no child");
    // Drain the filler independently so the pending child gets a known fresh quota.
    while (filler.live)
    {
        rig.consumeAll();
        filler.pump(rig.token);
        namedCheck(MonoTime.currTime < deadline, "cohort prefill drain timeout");
    }
    filler.destroy();
    namedCheck(parent.pump(rig.token) == 1, "partial child polling root admission after quota refresh");
    rig.consumeAll();
    size_t prefix;
    foreach (value; results) { namedCheck(value <= 1, "partial child prefix no duplicates"); prefix += value; }
    // Mutation: replace `park.cursor_ += written;` with `park.cursor_ += n;`.
    namedCheck(prefix > 0 && prefix < 256 && prefix < count, "child partial prefix below configured limit");
    namedCheck(control.completed == 0 && control.busy > 0, "partial child wave stays active");
    rig.drain(parent, "child-large-cohort retry timeout");
    foreach (value; results) namedCheck(value == 3, "child-large-cohort three exactly-once waves");
    namedCheck(control.completed == 3, "child-large-cohort terminal join");
    parent.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "child-large-cohort allocation balance");
}

struct AllocRoot { Counts* counts; ulong* result; }
PrivateRootDisposition childAllocStep(scope ref PrivateBorrow!AllocRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto c = b.value.counts;
    auto allocated = atomicLoad(c.allocated);
    auto freed = atomicLoad(c.freed);
    namedCheck(ctx.createChildren!BatchChild(0) is null, "child zero capacity");
    namedCheck(ctx.createChildren!BatchChild(size_t.max) is null, "child capacity overflow");
    namedCheck(atomicLoad(c.allocated) == allocated, "invalid child capacity allocates nothing");
    foreach (budget; 0 .. 2)
    {
        atomicStore(c.budget, cast(long) budget);
        namedCheck(ctx.createChildren!BatchChild(1) is null, "child object/entry allocation failure");
        namedCheck(atomicLoad(c.allocated) - allocated == atomicLoad(c.freed) - freed,
            "failed child create allocation balance");
    }
    atomicStore(c.budget, long.max);
    auto children = ctx.createChildren!BatchChild(1);
    namedCheck(children !is null, "child create after failure");
    atomicStore(c.budget, 0L);
    namedCheck(children.spawn(ctx, BatchChild(b.value.result)) == PrivateSpawnResult.allocationFailed,
        "child state allocation failure");
    namedCheck(children.finished(ctx), "failed child spawn stays idle");
    namedCheck(children.start!batchChildOperation(ctx) == PrivateStartResult.empty, "failed slot stays empty");
    atomicStore(c.budget, long.max);
    namedCheck(children.spawn(ctx, BatchChild(b.value.result)) == PrivateSpawnResult.spawned, "failed child slot reusable");
    namedCheck(children.spawn(ctx, BatchChild(b.value.result)) == PrivateSpawnResult.capacityFull, "recovered child capacity full");
    return PrivateRootDisposition.finish; // idle member disposal is also balanced
}

void childAllocationFailures()
{
    Counts counts;
    auto rig = InlineRig.open();
    scope(exit) rig.close();
    ulong result;
    auto park = PrivateRootPark!(AllocRoot, childAllocStep).create(rig.farm, 1, 256, policy(counts));
    check(park !is null);
    check(park.spawn(AllocRoot(&counts, &result)) == PrivateSpawnResult.spawned);
    check(park.pump(rig.token) == 1);
    rig.consumeAll();
    park.collectCompleted();
    namedCheck(park.live == 0 && result == 0, "child failure root retires without dispatch");
    park.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "child failures total allocation balance");
}

void mixedTable(PrivateRootReclamation reclamation)(bool early)
{
    Counts counts;
    auto rig = InlineRig.open();
    scope(exit) rig.close();
    auto park = PrivateRootPark!(State, repeat, reclamation).create(rig.farm, 2, 2, policy(counts));
    check(park !is null);
    ulong[2] result;
    check(park.spawn(State(&result[0], 1, 0)) == PrivateSpawnResult.spawned);
    check(park.spawn(State(&result[1], 2, 0)) == PrivateSpawnResult.spawned);
    auto freed = atomicLoad(counts.freed);
    version (AntfarmWriteAuditHooks)
    {
        if (early) { fastView = &rig.view; earlyTables = 0; writeAuditHook = &consumeBeforeReturn; }
    }
    // Mutation: replace `batch.accepted = n;` with `batch.accepted = 0;`
    // in prepareTableFrontN. A fully completed mixed table then loses both roots.
    check(park.pump(rig.token) == 2);
    version (AntfarmWriteAuditHooks)
    {
        if (early)
        {
            writeAuditHook = null; fastView = null;
            namedCheck(earlyTables == 1, "mixed table completed before write returned");
        }
    }
    if (!early) rig.consumeAll();
    namedCheck(result[0] == 1 && result[1] == 1 && park.live == 2, "mixed table live waits for collection");
    static if (reclamation == PrivateRootReclamation.consumer)
        namedCheck(atomicLoad(counts.freed) == freed + 1, "mixed consumer frees only terminal root");
    else
        namedCheck(atomicLoad(counts.freed) == freed, "mixed emitter defers root free");
    park.collectCompleted();
    namedCheck(park.live == 1 && atomicLoad(counts.freed) == freed + 1, "mixed table one terminal collected");
    check(park.spawn(State(&result[0], 2, 1)) == PrivateSpawnResult.spawned);
    check(park.pump(rig.token) == 2);
    rig.consumeAll();
    park.collectCompleted();
    namedCheck(park.live == 0 && result[0] == 2 && result[1] == 2, "mixed continuing root requeued and slot reused");
    park.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "mixed allocation balance");
}

struct RefillControl { ulong result; shared uint busyObserved, observeBusy; }
struct RefillRoot { PrivateChildPark!BatchChild* children; RefillControl* control; uint phase; }
PrivateRootDisposition refillStep(scope ref PrivateBorrow!RefillRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto c = b.value.control;
    if (b.value.children is null)
    {
        b.value.children = ctx.createChildren!BatchChild(1);
        namedCheck(b.value.children !is null, "refill create");
        namedCheck(b.value.children.start!batchChildOperation(ctx) == PrivateStartResult.empty, "initial empty start");
        namedCheck(b.value.children.startFinal!batchChildOperation(ctx) == PrivateStartResult.empty, "initial empty final");
        namedCheck(b.value.children.finished(ctx), "empty starts remain idle");
        namedCheck(b.value.children.spawn(ctx, BatchChild(&c.result)) == PrivateSpawnResult.spawned, "refill initial spawn");
        namedCheck(b.value.children.startFinal!batchChildOperation(ctx) == PrivateStartResult.started, "refill first final");
        b.value.phase = 1;
        return PrivateRootDisposition.again;
    }
    bool finished = b.value.children.finished(ctx);
    if (b.value.phase == 1 && atomicLoad!(MemoryOrder.raw)(c.observeBusy) != 0)
    {
        namedCheck(!finished, "delayed idle: authorized parent must still see active");
        namedCheck(b.value.children.start!batchChildOperation(ctx) == PrivateStartResult.waveActive,
            "delayed idle rejects overlapping wave");
        atomicStore!(MemoryOrder.raw)(c.busyObserved, 1u);
        return PrivateRootDisposition.again;
    }
    if (!finished) return PrivateRootDisposition.again;
    namedCheck(c.result == b.value.phase, "refill joined plain result");
    if (b.value.phase == 3) return PrivateRootDisposition.finish;
    if (b.value.phase == 1)
    {
        // Mutation: delete `if (park.retire_) park.count_ = 0;` in finish.
        namedCheck(b.value.children.start!batchChildOperation(ctx) == PrivateStartResult.empty, "post-final empty start");
        namedCheck(b.value.children.finished(ctx), "post-final empty start remains idle");
        namedCheck(b.value.children.spawn(ctx, BatchChild(&c.result)) == PrivateSpawnResult.spawned, "refill terminal slot");
        namedCheck(b.value.children.start!batchChildOperation(ctx) == PrivateStartResult.started, "refill normal wave");
    }
    else
        namedCheck(b.value.children.startFinal!batchChildOperation(ctx) == PrivateStartResult.started, "refill second final");
    ++b.value.phase;
    return PrivateRootDisposition.again;
}

void refillAfterFinal()
{
    Counts counts;
    auto rig = InlineRig.open();
    scope(exit) rig.close();
    RefillControl c;
    auto park = PrivateRootPark!(RefillRoot, refillStep).create(rig.farm, 1, 256, policy(counts));
    check(park !is null);
    check(park.spawn(RefillRoot(null, &c)) == PrivateSpawnResult.spawned);
    rig.drain(park, "refill-after-final timeout");
    namedCheck(c.result == 3, "refill generations exactly once");
    park.destroy();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "refill allocation balance");
}

version (AntfarmActorTestHooks)
{
    void delayedFinalCredit()
    {
        Counts counts;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        RefillControl c;
        auto park = PrivateRootPark!(RefillRoot, refillStep).create(rig.farm, 1, 256, policy(counts));
        check(park !is null);
        check(park.spawn(RefillRoot(null, &c)) == PrivateSpawnResult.spawned);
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
            awaitRaw(go, 1u, "delayed idle worker start timeout");
            auto deadline = MonoTime.currTime + hangTimeout;
            while (atomicLoad!(MemoryOrder.raw)(hook.arrived) == 0)
            {
                other.consumeNext();
                namedCheck(MonoTime.currTime < deadline, "delayed idle child claim timeout");
            }
            // The inactive view must release its ring pin before waiting for retirement.
            other.unsubscribe();
            awaitRaw(leave, 1u, "delayed idle retirement before worker join timeout");
        });
        worker.start();
        awaitRaw(ready, 1u, "delayed idle subscriber timeout");
        namedCheck(park.pump(rig.token) == 1, "delayed idle polling root admission");
        atomicStore!(MemoryOrder.raw)(go, 1u);
        awaitRaw(hook.arrived, 1u, "delayed idle final-credit hook timeout");
        atomicStore!(MemoryOrder.raw)(c.observeBusy, 1u);
        // Mutation: move the wave.active release-store above privateWaveBeforeIdlePublish.
        auto deadline = MonoTime.currTime + hangTimeout;
        while (atomicLoad!(MemoryOrder.raw)(c.busyObserved) == 0)
        {
            rig.view.consumeNext();
            namedCheck(MonoTime.currTime < deadline, "delayed idle authorized observation timeout");
        }
        atomicStore!(MemoryOrder.raw)(c.observeBusy, 0u);
        atomicStore!(MemoryOrder.raw)(hook.release, 1u);
        rig.drain(park, "delayed idle immediate refill/retirement timeout");
        namedCheck(c.result == 3, "delayed idle reused and retired before worker join");
        park.destroy();
        atomicStore!(MemoryOrder.raw)(leave, 1u);
        worker.join();
        setActorTestHook(null);
        privateControl = null;
        namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "delayed idle allocation balance");
    }

    void returnCasRetry()
    {
        Counts counts;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        // capacity two / batch limit one creates exactly two descriptor slots.
        auto park = Park.create(rig.farm, 2, 1, policy(counts));
        check(park !is null);
        ulong[2] results;
        foreach (i; 0 .. 2) check(park.spawn(State(&results[i], 1, 0)) == PrivateSpawnResult.spawned);
        check(park.pump(rig.token) == 1);
        check(park.pump(rig.token) == 1);
        PrivateHookControl hook;
        hook.point = ActorTestPoint.privateRootReturnBeforeCas;
        hook.armed = 1;
        privateControl = &hook;
        setActorTestHook(&privateHook);
        shared uint ready, go, leave, published;
        auto worker = new Thread({
            ConsumerView other;
            check(other.subscribe(rig.farm) >= 0);
            scope(exit) other.unsubscribe();
            atomicStore!(MemoryOrder.raw)(ready, 1u);
            awaitRaw(go, 1u, "return CAS worker start timeout");
            auto deadline = MonoTime.currTime + hangTimeout;
            while (atomicLoad!(MemoryOrder.raw)(hook.arrived) == 0)
            {
                other.consumeNext();
                namedCheck(MonoTime.currTime < deadline, "return CAS first claim timeout");
            }
            atomicStore!(MemoryOrder.raw)(published, 1u);
            awaitRaw(leave, 1u, "return CAS collection before worker join timeout");
        });
        worker.start();
        awaitRaw(ready, 1u, "return CAS subscriber timeout");
        atomicStore!(MemoryOrder.raw)(go, 1u);
        awaitRaw(hook.arrived, 1u, "return CAS first head load timeout");
        auto deadline = MonoTime.currTime + hangTimeout;
        while (atomicLoad!(MemoryOrder.raw)(hook.calls) < 2)
        {
            rig.view.consumeNext();
            namedCheck(MonoTime.currTime < deadline, "return CAS competing publication timeout");
        }
        // Mutation: replace the retry head reload with `return;` in rootsCompleted.
        // The paused CAS has the old null head; table two wins, forcing a retry.
        atomicStore!(MemoryOrder.raw)(hook.release, 1u);
        // Do not detach table two until the paused publisher has retried:
        // otherwise exchange(null) could restore its original expected head.
        awaitRaw(published, 1u, "return CAS retry publication timeout");
        while (park.live)
        {
            park.collectCompleted();
            namedCheck(MonoTime.currTime < deadline, "return CAS both tables collected timeout");
        }
        namedCheck(atomicLoad!(MemoryOrder.raw)(hook.calls) == 3, "return CAS exactly one retry");
        namedCheck(results[0] == 1 && results[1] == 1, "return CAS both results joined exactly once");
        foreach (i; 0 .. 2) check(park.spawn(State(&results[i], 2, 1)) == PrivateSpawnResult.spawned);
        // Disable pausing with armed already zero; demonstrate both slots reusable.
        rig.drain(park, "return CAS recycled slots timeout");
        namedCheck(results[0] == 2 && results[1] == 2, "return CAS reusable slots exactly once");
        park.destroy();
        atomicStore!(MemoryOrder.raw)(leave, 1u);
        worker.join();
        setActorTestHook(null);
        privateControl = null;
        namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "return CAS allocation balance");
    }
}

version (AntfarmWriteAuditHooks) version (AntfarmActorTestHooks)
{
    struct EarlyChildControl { shared uint ready, go, consumed, leave; uint tables; }
    __gshared EarlyChildControl* earlyChildControl;
    void earlyChildPublished(AntFarm*, WriteAuditPhase phase, ulong, ulong) nothrow @nogc @system
    {
        if (phase != WriteAuditPhase.tablePublished) return;
        auto c = earlyChildControl;
        if (++c.tables != 1) return;
        // Mutation: set wave.pending to 0UL instead of 1UL in start (remove producer hold).
        // A separate consumer completes the child while write is still on stack.
        atomicStore!(MemoryOrder.raw)(c.go, 1u);
        awaitRaw(c.consumed, 1u, "child completion before seal timeout");
        namedCheck(atomicLoad!(MemoryOrder.raw)(privateControl.calls) == 0,
            "early child completion must not publish idle before emitter seal");
        namedCheck(atomicLoad!(MemoryOrder.raw)(privateControl.creditCalls) == 1,
            "early child table credit completed before emitter seal");
    }

    void childBeforeSeal()
    {
        Counts counts;
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        ulong result;
        CohortControl control = CohortControl(&result, 1);
        auto park = PrivateRootPark!(CohortRoot, cohortStep).create(rig.farm, 1, 256, policy(counts));
        check(park !is null);
        check(park.spawn(CohortRoot(null, &control)) == PrivateSpawnResult.spawned);
        check(park.pump(rig.token) == 1);
        rig.consumeAll();
        PrivateHookControl hook;
        hook.point = ActorTestPoint.privateWaveBeforeIdlePublish;
        EarlyChildControl c;
        privateControl = &hook;
        earlyChildControl = &c;
        setActorTestHook(&privateHook);
        writeAuditHook = &earlyChildPublished;
        auto worker = new Thread({
            ConsumerView other;
            check(other.subscribe(rig.farm) >= 0);
            scope(exit) other.unsubscribe();
            atomicStore!(MemoryOrder.raw)(c.ready, 1u);
            awaitRaw(c.go, 1u, "early child worker start timeout");
            auto deadline = MonoTime.currTime + hangTimeout;
            while (atomicLoad!(MemoryOrder.raw)(hook.creditCalls) == 0)
            {
                other.consumeNext();
                namedCheck(MonoTime.currTime < deadline, "early child claim timeout");
            }
            atomicStore!(MemoryOrder.raw)(c.consumed, 1u);
            awaitRaw(c.leave, 1u, "early child reuse before worker join timeout");
        });
        worker.start();
        awaitRaw(c.ready, 1u, "early child subscriber timeout");
        park.pump(rig.token); // audit hook blocks the emitter until the child table completed
        writeAuditHook = null; // worker only consumes, and never enters a write path
        namedCheck(atomicLoad!(MemoryOrder.raw)(hook.calls) == 1, "early child emitter seal publishes idle");
        rig.drain(park, "early child normal/terminal reuse timeout");
        namedCheck(result == 3 && control.completed == 3, "early child immediate normal/terminal reuse");
        park.destroy();
        atomicStore!(MemoryOrder.raw)(c.leave, 1u);
        worker.join();
        setActorTestHook(null);
        privateControl = null;
        earlyChildControl = null;
        namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "early child allocation balance");
    }
}

struct DeepMember { PrivateChildPark!DeepMember* next; ulong* results; size_t depth; }
void deepOperation(scope ref PrivateBorrow!DeepMember b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto d = b.value.depth;
    namedCheck(d < 64 && b.value.results[d] == 0, "depth64 member exactly once");
    b.value.results[d] = d + 1;
    if (d == 63) return;
    b.value.next = ctx.createChildren!DeepMember(1);
    namedCheck(b.value.next !is null, "depth64 child create");
    namedCheck(b.value.next.spawn(ctx, DeepMember(null, b.value.results, d + 1)) == PrivateSpawnResult.spawned,
        "depth64 child spawn");
    namedCheck(b.value.next.start!deepOperation(ctx) == PrivateStartResult.started, "depth64 descendant start");
}
void deepRetire(scope ref PrivateBorrow!DeepMember b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    namedCheck(b.value.depth == 0, "depth64 terminal top member");
    namedCheck(ctx.createChildren!DeepMember(1) is null, "depth64 terminal authority");
    foreach (i; 0 .. 64) namedCheck(b.value.results[i] == i + 1, "depth64 descendant results joined");
    // Idle descendant parks are recursively disposed by terminal member retirement.
}
struct DeepRoot { PrivateChildPark!DeepMember* chain; ulong* results; uint phase; }
PrivateRootDisposition deepStep(scope ref PrivateBorrow!DeepRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    if (b.value.chain is null)
    {
        b.value.chain = ctx.createChildren!DeepMember(1);
        namedCheck(b.value.chain !is null, "depth64 root child create");
        namedCheck(b.value.chain.spawn(ctx, DeepMember(null, b.value.results, 0)) == PrivateSpawnResult.spawned,
            "depth64 root child spawn");
        namedCheck(b.value.chain.start!deepOperation(ctx) == PrivateStartResult.started, "depth64 chain start");
        b.value.phase = 1;
        return PrivateRootDisposition.again;
    }
    if (!b.value.chain.finished(ctx)) return PrivateRootDisposition.again;
    foreach (i; 0 .. 64) namedCheck(b.value.results[i] == i + 1, "depth64 root transitive join");
    if (b.value.phase == 2) return PrivateRootDisposition.finish;
    namedCheck(b.value.chain.startFinal!deepRetire(ctx) == PrivateStartResult.started, "depth64 chain retirement");
    b.value.phase = 2;
    return PrivateRootDisposition.again;
}

void depth64()
{
    // Completion and disposal recurse: this protects the documented stack-bound
    // depth64 case without claiming an arbitrary-depth stack guarantee.
    Counts counts;
    auto farm = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
    scope(exit) farm.destroy();
    auto token = farm.registerProducer(Tier.small);
    scope(exit) farm.unregisterProducer(token);
    ulong[64] results;
    auto park = PrivateRootPark!(DeepRoot, deepStep).create(farm, 1, 256, policy(counts));
    check(park !is null);
    check(park.spawn(DeepRoot(null, results.ptr)) == PrivateSpawnResult.spawned);
    auto workers = new Workers(farm, 2);
    auto deadline = MonoTime.currTime + hangTimeout;
    while (park.live)
    {
        park.pump(token);
        namedCheck(MonoTime.currTime < deadline, "depth64 join/retirement timeout");
    }
    // Read before joining workers: visibility must come from the library.
    foreach (i; 0 .. 64) namedCheck(results[i] == i + 1, "depth64 final joined result");
    park.destroy();
    workers.join();
    namedCheck(atomicLoad(counts.allocated) == atomicLoad(counts.freed), "depth64 allocation balance");
}

void phaseDNop(scope ref PrivateBorrow!State, scope ref PrivateContext) nothrow @nogc @system {}

PrivateRootDisposition activeChildFinish(scope ref PrivateBorrow!State, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto children = ctx.createChildren!State(1);
    check(children !is null);
    check(children.spawn(ctx, State.init) == PrivateSpawnResult.spawned);
    check(children.start!phaseDNop(ctx) == PrivateStartResult.started);
    return PrivateRootDisposition.finish;
}

void activeChildDeath()
{
    auto rig = InlineRig.open();
    auto park = PrivateRootPark!(State, activeChildFinish).create(rig.farm, 1);
    check(park !is null);
    check(park.spawn(State.init) == PrivateSpawnResult.spawned);
    park.pump(rig.token);
    rig.consumeAll();
}

void destroyLiveDeath()
{
    auto farm = AntFarm.create();
    auto park = Park.create(farm, 1);
    check(park !is null);
    check(park.spawn(State.init) == PrivateSpawnResult.spawned);
    park.destroy();
}

void phaseD()
{
    childLargeCohort(257); childLargeCohort(513);
    writeln("PASS child-large-cohort zero/partial admission, retry and three waves");
    childAllocationFailures(); writeln("PASS child allocation failures, capacity overflow and reusable slot");
    mixedTable!(PrivateRootReclamation.emitter)(false);
    mixedTable!(PrivateRootReclamation.consumer)(false);
    version (AntfarmWriteAuditHooks)
    {
        mixedTable!(PrivateRootReclamation.emitter)(true);
        mixedTable!(PrivateRootReclamation.consumer)(true);
    }
    writeln("PASS mixed-table again/finish and early completion under both reclamation policies");
    refillAfterFinal(); writeln("PASS refill-after-final and empty starts");
    version (AntfarmActorTestHooks)
    {
        delayedFinalCredit(); writeln("PASS delayed-final-credit authorized observation and immediate reuse/retirement");
        returnCasRetry(); writeln("PASS deterministic return-CAS retry and slot reuse");
        version (AntfarmWriteAuditHooks)
        {
            childBeforeSeal(); writeln("PASS child completion before emitter seal and immediate reuse");
        }
    }
    depth64(); writeln("PASS depth64 transitive joins, retirement and allocation balance");
}

module death_test;

import private_common;
import core_test : State, Park;
import e1_waits_test : e1CounterExhaustionDeath;
import ports_test : portsDeath;
import dtor_test : dtorDeath;
import subset_test : subsetDeath;
version (AntfarmActorTestHooks) import subset_test : entryWordDeath;
import cont_test : contDeath;
import cancel_test : cancelDeath;
import tracking_test : rootTrackingDeath;
import slab_test : slabDeath;
import antfarm.actors;
import antfarm;
import core.stdc.stdio : fprintf, stderr;
import std.algorithm.searching : canFind;
import std.stdio : writeln;

// ---- Batch limit and avgCost deaths ----------------------------------------

void rootBatchDeath(bool createZero, bool overLimit)
{
    auto farm = AntFarm.create();
    auto token = farm.registerProducer(Tier.small);
    auto park = Park.create(farm, 1, createZero ? 0 : 257);
    check(park !is null);
    park.pump(token, overLimit ? 258 : 0);
}

extern(C) void avgCostDeathWork(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system {}

void avgCostOverDeath()
{
    auto farm = AntFarm.create();
    auto token = farm.registerProducer(Tier.small);
    Callback header = &avgCostDeathWork;
    ulong[1] body;
    PayloadEntry[1] entries = [PayloadEntry(header, body[])];
    farm.write(entries[], token, MAX_AVG_COST + 1);
}

PrivateRootDisposition childBatchZero(scope ref PrivateBorrow!State, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    ctx.createChildren!State(1, 0);
    return PrivateRootDisposition.finish;
}

void childBatchDeath()
{
    auto rig = InlineRig.open();
    auto park = PrivateRootPark!(State, childBatchZero).create(rig.farm, 1);
    check(park !is null);
    check(park.spawn(State.init) == PrivateSpawnResult.spawned);
    park.pump(rig.token);
    rig.consumeAll();
}

// ---- Parent authority and debug reentrancy deaths --------------------------

enum AuthorityMisuse { spawn, start, finished, defaultFinished, defaultCreate }
struct AuthorityProbe { PrivateChildPark!State* children; AuthorityMisuse misuse; }
struct AuthorityRoot { AuthorityProbe* probe; bool owner; }

void authorityOperation(scope ref PrivateBorrow!State, scope ref PrivateContext)
    nothrow @nogc @system {}

PrivateRootDisposition authorityStep(scope ref PrivateBorrow!AuthorityRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    auto probe = b.value.probe;
    if (b.value.owner)
    {
        if (probe.children is null) probe.children = ctx.createChildren!State(1);
        check(probe.children !is null);
        return PrivateRootDisposition.again;
    }
    check(probe.children !is null);
    PrivateContext empty;
    final switch (probe.misuse)
    {
        case AuthorityMisuse.spawn: probe.children.spawn(ctx, State.init); break;
        case AuthorityMisuse.start: probe.children.start!authorityOperation(ctx); break;
        case AuthorityMisuse.finished: probe.children.finished(ctx); break;
        case AuthorityMisuse.defaultFinished: probe.children.finished(empty); break;
        case AuthorityMisuse.defaultCreate: empty.createChildren!State(1); break;
    }
    return PrivateRootDisposition.finish;
}

void authorityDeath(AuthorityMisuse misuse)
{
    auto rig = InlineRig.open();
    scope(exit) rig.close();
    AuthorityProbe probe;
    probe.misuse = misuse;
    auto park = PrivateRootPark!(AuthorityRoot, authorityStep).create(rig.farm, 2);
    check(park !is null);
    check((park.spawn(AuthorityRoot(&probe, true))) == PrivateSpawnResult.spawned);
    check((park.spawn(AuthorityRoot(&probe, false))) == PrivateSpawnResult.spawned);
    park.pump(rig.token);
    rig.consumeAll();
}

version (assert)
{
    __gshared Park* reentrantPark;
    void* reentrantAllocate(void*, size_t bytes, size_t alignment) nothrow @nogc @system
    {
        if (reentrantPark !is null) reentrantPark.spawn(State.init);
        return ActorAllocator.cRuntime().allocate(null, bytes, alignment);
    }
    void reentrantDeath()
    {
        auto farm = AntFarm.create();
        scope(exit) farm.destroy();
        auto allocator = ActorAllocator.cRuntime();
        allocator.allocate = &reentrantAllocate;
        reentrantPark = Park.create(farm, 1, defaultPrivateBatchLimit, allocator);
        check(reentrantPark !is null);
        reentrantPark.spawn(State.init);
    }
}

// ---- Cross-Farm token provenance deaths ------------------------------------

void crossFarmWriteDeath()
{
    auto farmA = AntFarm.create();
    auto farmB = AntFarm.create();
    auto tokenA = farmA.registerProducer(Tier.small);
    auto tokenB = farmB.registerProducer(Tier.small);
    check(tokenA.valid && tokenB.valid);
    farmA.write(cast(PayloadEntry[]) null, tokenB);
}

void crossFarmUnregisterDeath()
{
    auto farmA = AntFarm.create();
    auto farmB = AntFarm.create();
    auto tokenA = farmA.registerProducer(Tier.small);
    auto tokenB = farmB.registerProducer(Tier.small);
    check(tokenA.valid && tokenB.valid);
    farmA.unregisterProducer(tokenB);
}

struct CrossFarmFlushState { uint* completed; }
void crossFarmFlushWork(scope ref ActorBorrow!CrossFarmFlushState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    ++*actor.value.completed;
}

void crossFarmFlushDeath()
{
    auto farmA = AntFarm.create();
    auto farmB = AntFarm.create();
    auto tokenA = farmA.registerProducer(Tier.small);
    auto tokenB = farmB.registerProducer(Tier.small);
    check(tokenA.valid && tokenB.valid);
    auto runtime = ActorRuntime.create(farmA, 1);
    check(runtime !is null);
    uint completed;
    auto owner = runtime.createActor!(CrossFarmFlushState, crossFarmFlushWork)(
        CrossFarmFlushState(&completed));
    check(owner.valid);
    owner.handle.wake();
    runtime.flush(tokenB);
}

// ---- F4a: public inbox-node fatal contracts --------------------------------

enum NodeDeathAct : ubyte { complete, fail, cancel }
enum NodeDeathMode : ubyte { oversize, twice }

struct NodeDeathState { NodeDeathMode mode; NodeDeathAct first, second; }

void nodeDeathApply(ActorInboxNode* node, NodeDeathAct act) nothrow @nogc @system
{
    final switch (act)
    {
        case NodeDeathAct.complete: node.complete(); break;
        case NodeDeathAct.fail: node.fail(3); break;
        case NodeDeathAct.cancel: node.cancel(); break;
    }
}

void nodeDeathActor(scope ref ActorBorrow!NodeDeathState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    final switch (actor.value.mode)
    {
        case NodeDeathMode.oversize:
            auto a = context.popInbox();
            auto b = context.popInbox();
            if (a is null || b is null) return;
            a.fail(0xFF_FFFF);
            fprintf(stderr, "node death: fail 0xFFFFFF accepted\n");
            b.fail(1 << 24);
            fprintf(stderr, "node death: survived oversize fail\n");
            break;
        case NodeDeathMode.twice:
            auto node = context.popInbox();
            if (node is null) return;
            nodeDeathApply(node, actor.value.first);
            nodeDeathApply(node, actor.value.second);
            fprintf(stderr, "node death: survived second terminal call\n");
            break;
    }
}

string nodeDeathActName(NodeDeathAct act) nothrow pure @safe
{
    final switch (act)
    {
        case NodeDeathAct.complete: return "complete";
        case NodeDeathAct.fail: return "fail";
        case NodeDeathAct.cancel: return "cancel";
    }
}

void nodeDeathRun(NodeDeathState state, bool sendTwo)
{
    auto rig = InlineRig.open();
    auto runtime = ActorRuntime.create(rig.farm, 1);
    check(runtime !is null);
    auto owner = runtime.createActor!(NodeDeathState, nodeDeathActor)(state);
    check(owner.valid);
    ActorInboxNode[2] nodes;
    foreach (ref node; nodes) node.initialize();
    check(owner.handle.send(&nodes[0]) == ActorSendResult.queued);
    if (sendTwo)
    {
        auto result = owner.handle.send(&nodes[1]);
        check(result == ActorSendResult.queued || result == ActorSendResult.coalesced);
    }
    foreach (_; 0 .. 64)
    {
        runtime.flush(rig.token);
        rig.consumeAll();
    }
    fprintf(stderr, "node death: survived pump\n");
}

void nodeDeathNotProcessing(NodeDeathAct act, bool queued)
{
    ActorInboxNode node;
    node.initialize();
    if (queued)
    {
        auto farm = AntFarm.create();
        check(farm !is null);
        auto runtime = ActorRuntime.create(farm, 1);
        check(runtime !is null);
        auto owner = runtime.createActor!(NodeDeathState, nodeDeathActor)(NodeDeathState.init);
        check(owner.valid);
        check(owner.handle.send(&node) == ActorSendResult.queued);
        check(!node.available);
        nodeDeathApply(&node, act);
    }
    else
        nodeDeathApply(&node, act);
    fprintf(stderr, "node death: survived not-processing call\n");
}

void nodeDeathChild(string name)
{
    if (name == "oversize")
    {
        nodeDeathRun(NodeDeathState(NodeDeathMode.oversize), true);
        return;
    }
    foreach (act; [NodeDeathAct.complete, NodeDeathAct.fail, NodeDeathAct.cancel])
    {
        if (name == nodeDeathActName(act) ~ "-free")
        { nodeDeathNotProcessing(act, false); return; }
        if (name == nodeDeathActName(act) ~ "-queued")
        { nodeDeathNotProcessing(act, true); return; }
        foreach (second; [NodeDeathAct.complete, NodeDeathAct.fail, NodeDeathAct.cancel])
            if (name == "twice-" ~ nodeDeathActName(act) ~ "-" ~ nodeDeathActName(second))
            {
                nodeDeathRun(NodeDeathState(NodeDeathMode.twice, act, second), false);
                return;
            }
    }
    fprintf(stderr, "node death: unknown mode\n");
}

void nodeDeath()
{
    runDeathGroup("node death", {
        version (linux)
        {
            auto oversize = probeDeath("node-death:oversize");
            check(oversize.status != 0);
            check(oversize.stderrText.canFind("node death: fail 0xFFFFFF accepted"));
            check(oversize.stderrText.canFind("antfarm fatal: actor inbox node failure code out of range"));
            check(!oversize.stderrText.canFind("survived"));
            auto acts = [NodeDeathAct.complete, NodeDeathAct.fail, NodeDeathAct.cancel];
            foreach (act; acts)
            {
                auto text = "antfarm fatal: " ~ nodeDeathActName(act) ~ " actor inbox node not owned by actor";
                foreach (where; ["-free", "-queued"])
                {
                    auto probe = probeDeath("node-death:" ~ nodeDeathActName(act) ~ where);
                    check(probe.status != 0);
                    check(probe.stderrText.canFind(text));
                    check(!probe.stderrText.canFind("survived"));
                }
                foreach (second; acts)
                {
                    auto twiceText = "antfarm fatal: " ~ nodeDeathActName(second) ~ " actor inbox node not owned by actor";
                    auto probe = probeDeath("node-death:twice-" ~ nodeDeathActName(act) ~ "-" ~ nodeDeathActName(second));
                    check(probe.status != 0);
                    check(probe.stderrText.canFind(twiceText));
                    check(!probe.stderrText.canFind("survived"));
                }
            }
            writeln("PASS node death: oversize fail code, non-processing and repeated terminal calls are fatal");
        }
    });
}

// ---- Top-level death harness and negative control --------------------------

void deathHarness()
{
    runDeathGroup("death harness", {
        version (linux)
        {
            check(diedWithMessage(fatalSamplePrefix ~ deathSampleText, "antfarm fatal: " ~ deathSampleText));
            writeln("PASS fatal sample dies nonzero with expected stderr message");

            static immutable DeathCase[] authorityCases = [
                DeathCase("wrong-parent-spawn", "antfarm fatal: private child park: unauthorized context"),
                DeathCase("wrong-parent-start", "antfarm fatal: private child park: unauthorized context"),
                DeathCase("wrong-parent-finished", "antfarm fatal: private child park: unauthorized context"),
                DeathCase("default-finished", "antfarm fatal: private child park: unauthorized context"),
                DeathCase("default-create", "antfarm fatal: private child park: unauthorized context"),
            ];
            runDeathTable(authorityCases);
            writeln("PASS wrong-parent and default authority are fatal");

            portsDeath();
            nodeDeath();
            dtorDeath();
            subsetDeath();
            version (AntfarmActorTestHooks) entryWordDeath();

            static immutable DeathCase[] batchCases = [
                DeathCase("batch-create-zero", "antfarm fatal: invalid private root batch limit"),
                DeathCase("batch-pump-zero", "antfarm fatal: invalid private root batch limit"),
                DeathCase("batch-pump-over", "antfarm fatal: invalid private root batch limit"),
                DeathCase("batch-child-zero", "antfarm fatal: invalid private child batch limit"),
            ];
            runDeathTable(batchCases);
            writeln("PASS invalid configured and per-call batch limits are fatal");

            check(diedWithMessage("avg-cost-over", "antfarm fatal: avgCost out of range"));
            writeln("PASS avgCost above MAX_AVG_COST is fatal");

            static immutable DeathCase[] lifecycleCases = [
                DeathCase("destroy-live", "antfarm fatal: destroy nonempty private root park"),
                DeathCase("finish-with-active-child", "antfarm fatal: retire private actor with active child wave"),
            ];
            runDeathTable(lifecycleCases);
            writeln("PASS destroy-live and finish-with-active-child are fatal");

            static immutable DeathCase[] crossFarmCases = [
                DeathCase("cross-farm-write", "antfarm fatal: write token from another farm"),
                DeathCase("cross-farm-flush", "antfarm fatal: write token from another farm"),
                DeathCase("cross-farm-unregister", "antfarm fatal: unregister token from another farm"),
            ];
            runDeathTable(crossFarmCases);
            writeln("PASS cross-Farm token write, flush, and unregister are fatal");

            e1CounterExhaustionDeath();
            contDeath();

            static immutable DeathCase[] outcomeCases = [
                DeathCase("outcome-active", "antfarm fatal: private child outcome: wave active"),
                DeathCase("root-fail-untracked", "antfarm fatal: private root fail: untracked park"),
                DeathCase("failure-overflow", "antfarm fatal: private failure count overflow"),
                DeathCase("fail-unauthorized", "antfarm fatal: private fail: unauthorized context"),
                DeathCase("outcome-unauthorized", "antfarm fatal: private child park: unauthorized context"),
            ];
            runDeathTable(outcomeCases);
            writeln("PASS outcome active, untracked root fail, failure overflow, and unauthorized fail/outcome");

            cancelDeath();
            rootTrackingDeath();
            slabDeath();

            version (assert)
            {
                check(diedWithMessage("reentrant-spawn", "antfarm fatal: private root park: reentrant entry"));
                writeln("PASS debug reentrancy guard");
            }
        }
    });
}

void deathNegativeControl()
{
    runDeathGroup("death negative control", {
        version (linux)
        {
            auto expected = "antfarm fatal: " ~ deathSampleText;
            check(!diedWithMessage("death-exits-zero", expected));
            check(!diedWithMessage(fatalSamplePrefix ~ "private death harness wrong text", expected));
            writeln("PASS death negative control: survivor and wrong-message child rejected");
        }
    });
}

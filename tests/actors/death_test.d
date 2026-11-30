/++
 + Child-process diagnostics (`actors_torture death`): re-executes
 + /proc/self/exe as "child:<mode>" once per childCases row and checks the
 + exit status and stderr. Rows describe fatal sites (abort) and debug
 + diagnostics (warn); silent rows prove a path stays quiet.
 +/
module death_test;

import actors_common;
import antfarm;
import antfarm.actors;
import core.lifetime : move;
import core.stdc.stdio : fflush, fprintf, printf, stderr, stdout;
import outcomes_test : NodeAction, NodeOutcomeMessage, NodeOutcomeState,
    OwnerProbeState, nodeOutcomeActor, ownerProbeActor;

private enum ChildExpect
{
    abort,  // nonzero exit; stderr contains `text`
    warn,   // exit 0; stderr contains `text`
    silent, // exit 0; stderr empty
}

private struct ChildCase
{
    string mode;
    ChildExpect expect;
    string text;
    bool assertOnly; // the diagnostic exists only in version(assert) builds
    void function() run;
}

private enum ownerDropText = "ActorOwner dropped without reclaim";

private immutable ChildCase[] childCases = [
    ChildCase("node-complete-unowned", ChildExpect.abort,
        "antfarm fatal: complete actor inbox node not owned by actor", false,
        &childNodeUnowned!(NodeAction.complete)),
    ChildCase("node-fail-unowned", ChildExpect.abort,
        "antfarm fatal: fail actor inbox node not owned by actor", false,
        &childNodeUnowned!(NodeAction.fail)),
    ChildCase("node-cancel-unowned", ChildExpect.abort,
        "antfarm fatal: cancel actor inbox node not owned by actor", false,
        &childNodeUnowned!(NodeAction.cancel)),
    ChildCase("node-fail-oversize", ChildExpect.abort,
        "antfarm fatal: actor inbox node failure code out of range", false,
        &childNodeDispatch!false),
    ChildCase("node-reinitialize-queued", ChildExpect.abort,
        "antfarm fatal: actor inbox node state corrupt", false,
        &childNodeDispatch!true),
    ChildCase("erased-borrow-mismatch", ChildExpect.abort,
        "antfarm fatal: type-erased actor borrow type mismatch", false,
        &childErasedBorrowMismatch),
    ChildCase("owner-overwrite-live", ChildExpect.abort,
        "antfarm fatal: overwrite live ActorOwner", false,
        &childOwnerOverwrite!false),
    ChildCase("erased-owner-overwrite-live", ChildExpect.abort,
        "antfarm fatal: overwrite live ActorErasedOwner", false,
        &childOwnerOverwrite!true),
    ChildCase("actor-generation-wrap", ChildExpect.abort,
        "antfarm fatal: actor generation wrap", false,
        &childActorGenerationWrap),
    ChildCase("actor-generation-preset-live", ChildExpect.abort,
        "antfarm fatal: preset actor generation without a quiescent free slot", true,
        &childActorGenerationPresetLive),
    ChildCase("actor-generation-preset-oversize", ChildExpect.abort,
        "antfarm fatal: preset actor generation out of range", true,
        &childActorGenerationPresetOversize),
    ChildCase("runtime-destroy-live", ChildExpect.abort,
        "antfarm fatal: destroy actor runtime with live actors", false,
        &childRuntimeDestroyLive),
    ChildCase("wave-null-farm", ChildExpect.abort,
        "antfarm fatal: actor wave requires a Farm", false,
        &childWaveNullFarm),
    ChildCase("wave-reuse-unfinished", ChildExpect.abort,
        "antfarm fatal: reuse unfinished actor wave", false,
        &childWaveReuseUnfinished),
    ChildCase("wave-generation-wrap", ChildExpect.abort,
        "antfarm fatal: actor wave generation wrap", false,
        &childWaveGenerationWrap),
    ChildCase("wave-generation-preset-unfinished", ChildExpect.abort,
        "antfarm fatal: preset actor wave generation requires a finished wave and nonzero generation", true,
        &childWaveGenerationPresetUnfinished),
    ChildCase("wave-publish-uninitialized", ChildExpect.abort,
        "antfarm fatal: publish uninitialized actor wave", false,
        &childWavePublish!false),
    ChildCase("wave-publish-sealed", ChildExpect.abort,
        "antfarm fatal: publish sealed actor wave", false,
        &childWavePublish!true),
    ChildCase("wave-seal-uninitialized", ChildExpect.abort,
        "antfarm fatal: seal uninitialized actor wave", false,
        &childWaveSeal!false),
    ChildCase("wave-seal-twice", ChildExpect.abort,
        "antfarm fatal: seal actor wave twice", false,
        &childWaveSeal!true),
    ChildCase("owner-double-reclaim", ChildExpect.silent, null, false,
        &childOwnerDoubleReclaim),
    ChildCase("owner-drop-live", ChildExpect.warn, ownerDropText, true,
        &childOwnerDropLive),
    ChildCase("owner-move-scope-exit", ChildExpect.silent, null, false,
        &childOwnerMoveScopeExit),
    ChildCase("owner-reclaim-scope-exit", ChildExpect.silent, null, false,
        &childOwnerReclaimScopeExit),
    ChildCase("owner-leak-scope-exit", ChildExpect.silent, null, false,
        &childOwnerLeakScopeExit),
];

// Child bodies that drop or leak an actor also leak its runtime and Farm:
// destroying a runtime with a live actor is itself fatal.
private AntFarm* childFarm()
{
    auto farm = AntFarm.create();
    check(farm !is null, "child wave Farm allocation");
    return farm;
}

private ActorRuntime* childRuntime(size_t capacity = 1)
{
    auto farm = AntFarm.create(2, 4, 1, 0, 0, 1, 256);
    check(farm !is null, "child Farm allocation");
    auto runtime = ActorRuntime.create(farm, capacity);
    check(runtime !is null, "child runtime allocation");
    return runtime;
}

private ActorOwner!OwnerProbeState childOwner(ActorRuntime* runtime)
{
    auto owner = runtime.createActor!(OwnerProbeState, ownerProbeActor)(
        OwnerProbeState(null));
    check(owner.valid, "child actor creation");
    return owner;
}

private void childRetireAndReclaim(ref ActorOwner!OwnerProbeState owner)
{
    check(owner.requestRetire(ActorRetireMode.cancel)
            == ActorRetireResult.requested,
        "child idle actor retire");
    check(owner.retired, "child idle actor retires immediately");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "child actor reclaim");
}

private void childNodeUnowned(NodeAction action)()
{
    ActorInboxNode node;
    node.initialize();
    static if (action == NodeAction.complete) node.complete();
    else static if (action == NodeAction.fail) node.fail(0);
    else node.cancel();
}

private void childNodeDispatch(bool reinitialize)()
{
    auto rig = new ActorRig();
    shared int handled;
    auto owner = rig.createActor!(NodeOutcomeState, nodeOutcomeActor)(
        NodeOutcomeState(&handled), "child node actor creation");
    NodeOutcomeMessage message;
    message.action = NodeAction.fail;
    message.code = 0x100_0000;
    message.node.initialize(&message);
    check(accepted(owner.handle.send(&message.node)), "child node send");
    static if (reinitialize)
        message.node.initialize(&message);
    check(rig.runtime.flush(rig.token) == 1, "child node flush");
    while (rig.view.consumeNext()) {}
}

private void childMismatchedErasedActor(scope ref ActorErasedBorrow actor,
        scope ref ActorContext) nothrow @nogc @system
{
    actor.value!ubyte() = 0;
}

private void childErasedBorrowMismatch()
{
    auto rig = new ActorRig();
    ulong initial;
    auto adapter = rig.runtime.erasedAdapter;
    auto owner = adapter.createActor(&initial, initial.sizeof,
        ulong.alignof, &childMismatchedErasedActor);
    check(owner.valid, "child erased actor creation");
    check(owner.handle.wake() == ActorWakeResult.queued, "child erased wake");
    check(rig.runtime.flush(rig.token) == 1, "child erased flush");
    while (rig.view.consumeNext()) {}
}

private void childOwnerOverwrite(bool erased)()
{
    auto runtime = childRuntime(2);
    auto first = childOwner(runtime);
    auto second = childOwner(runtime);
    static if (erased)
    {
        auto target = first.intoErased();
        auto source = second.intoErased();
        target = move(source);
    }
    else first = move(second);
}

private void childActorGenerationWrap()
{
    auto runtime = childRuntime();
    runtime.testPresetFreeSlotGeneration((ulong.max >> 8) - 1);
    auto owner = childOwner(runtime);
    check(owner.handle.generation == ulong.max >> 8,
        "child final representable actor generation");
    childRetireAndReclaim(owner);
    auto wrapped = childOwner(runtime);
}

private void childActorGenerationPresetLive()
{
    auto runtime = childRuntime();
    auto owner = childOwner(runtime);
    runtime.testPresetFreeSlotGeneration(1);
}

private void childActorGenerationPresetOversize()
{
    childRuntime().testPresetFreeSlotGeneration(ulong.max);
}

private void childRuntimeDestroyLive()
{
    auto runtime = childRuntime();
    auto owner = childOwner(runtime);
    runtime.destroy();
}

private void childWaveNullFarm()
{
    ActorWave wave;
    wave.begin(null);
}

private void childWaveReuseUnfinished()
{
    auto farm = childFarm();
    ActorWave wave;
    wave.begin(farm);
    wave.begin(farm);
}

private void childWaveGenerationPresetUnfinished()
{
    ActorWave wave;
    wave.begin(childFarm());
    wave.testPresetGeneration(1);
}

private void childWaveGenerationWrap()
{
    auto farm = childFarm();
    ActorWave wave;
    wave.begin(farm);
    check(wave.seal().finished, "child wave initial finish");
    wave.testPresetGeneration(ulong.max - 1);
    wave.begin(farm);
    check(wave.handle.generation == ulong.max,
        "child final representable wave generation");
    check(wave.seal().finished, "child wave final finish");
    wave.begin(farm);
}

private void childWaveOperation(scope ref ActorBorrow!OwnerProbeState)
    nothrow @nogc @system {}

private void childWavePublish(bool sealed)()
{
    auto rig = new ActorRig(1, 1, 1, true, false);
    auto owner = childOwner(rig.runtime);
    ActorWave wave;
    static if (sealed)
    {
        wave.begin(rig.farm);
        check(wave.seal().finished, "child wave sealed");
    }
    ActorHandle!OwnerProbeState[1] handles = [owner.handle];
    wave.publish!childWaveOperation(handles[], rig.token);
}

private void childWaveSeal(bool twice)()
{
    ActorWave wave;
    static if (twice)
    {
        wave.begin(childFarm());
        check(wave.seal().finished, "child wave first seal");
    }
    wave.seal();
}

private void childOwnerDoubleReclaim()
{
    auto owner = childOwner(childRuntime());
    childRetireAndReclaim(owner);
    check(owner.reclaim() == ActorReclaimResult.staleOwner,
        "child second reclaim is a stale owner");
}

private void childOwnerDropLive()
{
    auto owner = childOwner(childRuntime());
}

private void childOwnerMoveScopeExit()
{
    auto runtime = childRuntime();
    ActorOwner!OwnerProbeState moved;
    {
        auto owner = childOwner(runtime);
        moved = move(owner);
    }
    check(moved.valid, "child moved-into owner stays valid");
    childRetireAndReclaim(moved);
}

private void childOwnerReclaimScopeExit()
{
    auto owner = childOwner(childRuntime());
    childRetireAndReclaim(owner);
}

private void childOwnerLeakScopeExit()
{
    auto owner = childOwner(childRuntime());
    owner.leak();
    check(!owner.valid, "leak invalidates the owner");
}

void runChildMode(string mode)
{
    foreach (ref row; childCases)
        if (row.mode == mode)
        {
            row.run();
            fflush(stdout);
            fflush(stderr);
            return;
        }
    check(false, "unknown actor torture child mode");
}

void testChildCases()
{
    version (linux)
    {
        import std.algorithm.searching : canFind;
        import std.process : Redirect, pipeProcess, wait;

        foreach (ref row; childCases)
        {
            version (assert) {}
            else if (row.assertOnly)
            {
                printf("SKIP child %.*s: version(assert) diagnostic, "
                    ~ "absent under -release\n",
                    cast(int) row.mode.length, row.mode.ptr);
                continue;
            }
            auto pipes = pipeProcess(["/proc/self/exe", "child:" ~ row.mode],
                Redirect.stderr);
            string text;
            foreach (chunk; pipes.stderr.byChunk(4096))
                text ~= cast(const(char)[]) chunk;
            immutable status = wait(pipes.pid);
            bool ok;
            final switch (row.expect)
            {
            case ChildExpect.abort:
                ok = status != 0 && text.canFind(row.text);
                break;
            case ChildExpect.warn:
                ok = status == 0 && text.canFind(row.text);
                break;
            case ChildExpect.silent:
                ok = status == 0 && text.length == 0;
                break;
            }
            if (!ok)
                fprintf(stderr, "child %.*s: status %d, stderr:\n%.*s",
                    cast(int) row.mode.length, row.mode.ptr, status,
                    cast(int) text.length, text.ptr);
            check(ok, "child mode exit status or stderr mismatch");
            printf("PASS child %.*s\n", cast(int) row.mode.length, row.mode.ptr);
        }
        printf("actor child diagnostics OK\n");
    }
    else
        printf("SKIP actor child diagnostics: /proc/self/exe re-exec "
            ~ "requires Linux\n");
    fflush(stdout);
}

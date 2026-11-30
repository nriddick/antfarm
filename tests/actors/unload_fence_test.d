/++
 + Engine-owned module-generation aggregate unload fence tests for
 + antfarm.actors.
 +/
module unload_fence_test;

import actors_common;
import antfarm;
import antfarm.actors;
import core.atomic;
import core.lifetime : move;
import core.stdc.stdio : fflush, printf, stdout;
import core.thread : Thread;
import core.time : MonoTime;

/// Test-side model of the fence an engine module-generation owner needs.
/// `actors` deliberately does not own this hierarchy: the resident
/// registry combines erased actor owners with admissions for module code
/// frames and ownership which has escaped an actor callback.
private enum GenerationClaimKind : size_t
{
    destructor,
    sender,
    inboxNode,
    count,
}

private enum ulong generationAdmissionClosed = 1UL << 63;
private enum ulong generationAdmissionCount = generationAdmissionClosed - 1;
private enum size_t generationActorCapacity = 4;

private final class TestModuleGeneration
{
    private shared ulong admissionGate_;
    private shared ulong[GenerationClaimKind.count] claims_;
    private ActorErasedOwner[generationActorCapacity] actors_;
    private size_t actorCount_;
    private shared int unloaded_;

    void adopt(ref ActorErasedOwner owner)
    {
        check(owner.valid, "module generation adopts a live actor owner");
        check((atomicLoad!(MemoryOrder.acq)(admissionGate_)
                & generationAdmissionClosed) == 0,
            "module generation actor admission remains open");
        foreach (ref slot; actors_)
        {
            if (slot.valid) continue;
            slot = move(owner);
            ++actorCount_;
            return;
        }
        check(false, "module generation actor registry capacity");
    }

    bool acquire(GenerationClaimKind kind) nothrow @nogc @system
    {
        auto observed = atomicLoad!(MemoryOrder.acq)(admissionGate_);
        while (true)
        {
            if ((observed & generationAdmissionClosed) != 0)
                return false;
            if ((observed & generationAdmissionCount)
                    == generationAdmissionCount)
                fatal("module generation admission count wrap");
            if (cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                    &admissionGate_, observed, observed + 1))
            {
                atomicFetchAdd!(MemoryOrder.rel)(claims_[kind], 1UL);
                return true;
            }
            observed = atomicLoad!(MemoryOrder.acq)(admissionGate_);
        }
    }

    void release(GenerationClaimKind kind) nothrow @nogc @system
    {
        immutable priorKind = atomicFetchSub!(MemoryOrder.acq_rel)(
            claims_[kind], 1UL);
        if (priorKind == 0)
            fatal("module generation claim underflow");
        immutable priorGate = atomicFetchSub!(MemoryOrder.acq_rel)(
            admissionGate_, 1UL);
        if ((priorGate & generationAdmissionCount) == 0)
            fatal("module generation admission underflow");
    }

    void close()
    {
        auto observed = atomicLoad!(MemoryOrder.acq)(admissionGate_);
        while ((observed & generationAdmissionClosed) == 0)
        {
            immutable replacement = observed | generationAdmissionClosed;
            if (cas!(MemoryOrder.acq_rel, MemoryOrder.acq)(
                    &admissionGate_, observed, replacement))
                break;
            observed = atomicLoad!(MemoryOrder.acq)(admissionGate_);
        }
        foreach (ref actor; actors_)
        {
            if (!actor.valid) continue;
            immutable result = actor.requestRetire();
            check(result == ActorRetireResult.requested
                    || result == ActorRetireResult.alreadyRetired,
                "module generation requests actor retirement");
        }
    }

    /// A successful result is the test's simulated `dlclose` boundary.
    /// Closing admission makes a zero observation stable: no new claimant can
    /// appear after this acquire load.
    bool tryUnload()
    {
        if (atomicLoad!(MemoryOrder.acq)(unloaded_) != 0)
            return true;
        immutable opening = atomicLoad!(MemoryOrder.acq)(admissionGate_);
        if ((opening & generationAdmissionClosed) == 0)
            return false;

        bool actorBusy;
        foreach (ref actor; actors_)
        {
            if (!actor.valid) continue;
            immutable retired = actor.retired;
            if (!retired)
            {
                actorBusy = true;
                continue;
            }
            immutable reclaimed = actor.reclaim();
            check(reclaimed == ActorReclaimResult.reclaimed,
                "module generation reclaims retired actor");
            --actorCount_;
        }
        if (actorBusy) return false;

        immutable closing = atomicLoad!(MemoryOrder.acq)(admissionGate_);
        if ((closing & generationAdmissionCount) != 0)
            return false;
        foreach (kind; GenerationClaimKind.destructor
                .. GenerationClaimKind.count)
            check(atomicLoad!(MemoryOrder.acq)(claims_[kind]) == 0,
                "zero aggregate claim count has zero diagnostics");
        atomicStore!(MemoryOrder.rel)(unloaded_, 1);
        return true;
    }

    @property size_t actorCount() const nothrow @nogc @system { return actorCount_; }
    ulong claims(GenerationClaimKind kind) const nothrow @nogc @system
    {
        return atomicLoad!(MemoryOrder.acq)(claims_[kind]);
    }
    @property bool unloaded() const nothrow @nogc @system
    {
        return atomicLoad!(MemoryOrder.acq)(unloaded_) != 0;
    }
    @property shared(int)* unloadMarker() nothrow @nogc @system { return &unloaded_; }
}

private struct ModuleCallbackState
{
    shared int* arrived;
    shared int* release;
    shared int* unloaded;
    shared int* bad;
}

private void stalledModuleCallback(
        scope ref ActorBorrow!ModuleCallbackState actor,
        scope ref ActorContext) nothrow @nogc @system
{
    atomicStore!(MemoryOrder.rel)(*actor.value.arrived, 1);
    while (atomicLoad!(MemoryOrder.acq)(*actor.value.release) == 0) {}
    if (atomicLoad!(MemoryOrder.acq)(*actor.value.unloaded) != 0)
        atomicFetchAdd!(MemoryOrder.rel)(*actor.value.bad, 1);
}

private class SingleActorConsumer
{
    AntFarm* farm;
    shared int done;

    this(AntFarm* actorFarm)
    {
        farm = actorFarm;
    }

    void run()
    {
        ConsumerView view;
        check(view.subscribe(farm) >= 0,
            "module generation consumer subscribe");
        while (!view.consumeNext()) Thread.yield();
        view.unsubscribe();
        atomicStore!(MemoryOrder.rel)(done, 1);
    }
}

private void adoptActor(T)(TestModuleGeneration generation,
        ref ActorOwner!T owner)
{
    auto erased = owner.intoErased();
    generation.adopt(erased);
    check(!owner.valid && !erased.valid,
        "actor ownership transferred into module registry");
}

private void testCallbackBlocksAggregateUnload()
{
    auto rig = new ActorRig(1, 1, 1, true, false);
    shared int arrived, release, bad;
    auto generation = new TestModuleGeneration;
    auto owner = rig.createActor!(ModuleCallbackState, stalledModuleCallback)(
        ModuleCallbackState(&arrived, &release, generation.unloadMarker, &bad),
        "callback-fence actor creation");
    auto handle = owner.handle;
    adoptActor(generation, owner);

    auto consumer = new SingleActorConsumer(rig.farm);
    auto consumerThread = new Thread(&consumer.run);
    consumerThread.start();
    check(handle.wake() == ActorWakeResult.queued, "callback-fence actor wake");
    auto deadline = testDeadline();
    while (rig.runtime.flush(rig.token, 1, DEFAULT_AVG_COST) == 0)
    {
        check(MonoTime.currTime < deadline, "callback-fence publication timeout");
        Thread.yield();
    }
    waitFlag(arrived, deadline, "old-generation callback did not stall");

    generation.close();
    check(!generation.acquire(GenerationClaimKind.sender),
        "closed module generation rejects new code admission");
    check(generation.actorCount == 1 && !generation.tryUnload()
            && !generation.unloaded,
        "running old-generation callback blocks aggregate unload");

    atomicStore!(MemoryOrder.rel)(release, 1);
    consumerThread.join();
    check(atomicLoad!(MemoryOrder.acq)(consumer.done) == 1,
        "callback-fence consumer returned");
    check(generation.tryUnload() && generation.actorCount == 0,
        "aggregate unload crosses after old callback retirement");
    check(atomicLoad!(MemoryOrder.acq)(bad) == 0,
        "old callback never observed premature unload");

    rig.close(true, "callback-fence runtime drained");
}

private class ModuleDestructorJob
{
    TestModuleGeneration generation;
    shared int arrived;
    shared int release;
    shared int bad;

    this(TestModuleGeneration initialGeneration)
    {
        generation = initialGeneration;
    }

    void run()
    {
        check(generation.acquire(GenerationClaimKind.destructor),
            "old-generation destructor admitted before close");
        atomicStore!(MemoryOrder.rel)(arrived, 1);
        while (atomicLoad!(MemoryOrder.acq)(release) == 0) {}
        if (generation.unloaded)
            atomicFetchAdd!(MemoryOrder.rel)(bad, 1);
        generation.release(GenerationClaimKind.destructor);
    }
}

private void testDestructorBlocksAggregateUnload()
{
    auto generation = new TestModuleGeneration;
    auto destructor = new ModuleDestructorJob(generation);
    auto thread = new Thread(&destructor.run);
    thread.start();
    auto deadline = testDeadline();
    waitFlag(destructor.arrived, deadline,
        "old-generation destructor did not stall");

    generation.close();
    check(generation.claims(GenerationClaimKind.destructor) == 1
            && !generation.tryUnload() && !generation.unloaded,
        "old-generation destructor blocks aggregate unload");
    atomicStore!(MemoryOrder.rel)(destructor.release, 1);
    thread.join();
    check(atomicLoad!(MemoryOrder.acq)(destructor.bad) == 0,
        "old-generation destructor never observed premature unload");
    check(generation.tryUnload(),
        "aggregate unload crosses after destructor return");
}

private class ModuleSenderJob
{
    TestModuleGeneration generation;
    ActorErasedHandle handle;
    ActorInboxNode* node;
    ActorSendResult result;
    shared int bad;

    this(TestModuleGeneration initialGeneration,
            ActorErasedHandle initialHandle, ActorInboxNode* initialNode)
    {
        generation = initialGeneration;
        handle = initialHandle;
        node = initialNode;
    }

    void run()
    {
        check(generation.acquire(GenerationClaimKind.sender),
            "old-generation sender admitted before close");
        result = handle.send(node);
        if (generation.unloaded)
            atomicFetchAdd!(MemoryOrder.rel)(bad, 1);
        generation.release(GenerationClaimKind.sender);
    }
}

private void testSenderBlocksAggregateUnload()
{
    auto rig = new ActorRig();
    BoundaryResult output;
    auto owner = rig.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&output), "sender-fence actor creation");
    auto handle = owner.handle.erased;
    auto generation = new TestModuleGeneration;
    adoptActor(generation, owner);

    BoundaryMessage message;
    initializeBoundaryMessage(message);
    armBlockingHook(ActorTestPoint.submissionReleased, &message.node);
    auto sender = new ModuleSenderJob(generation, handle, &message.node);
    auto senderThread = new Thread(&sender.run);
    senderThread.start();
    auto deadline = testDeadline();
    waitFlag(g_hookArrived, deadline,
        "old-generation sender did not stall after actor release");

    generation.close();
    while (rig.runtime.live != 0)
    {
        rig.flushAndConsume();
        generation.tryUnload();
        check(MonoTime.currTime < deadline, "sender-fence actor retirement timeout");
        Thread.yield();
    }
    check(generation.actorCount == 0
            && generation.claims(GenerationClaimKind.sender) == 1,
        "sender remains sole aggregate claimant after actor reclamation");
    check(!generation.tryUnload() && !generation.unloaded,
        "old-generation sender frame blocks aggregate unload");

    releaseHook();
    senderThread.join();
    disarmHook();
    check(accepted(sender.result)
            && atomicLoad!(MemoryOrder.acq)(sender.bad) == 0,
        "old-generation sender returns before unload");
    check(output.consumed == 1 && output.bad == 0
            && message.node.available,
        "sender-fence interaction completed before actor reclamation");
    check(generation.tryUnload(),
        "aggregate unload crosses after sender frame return");

    rig.close(true, "sender-fence runtime drained");
}

private struct DetachedNodeState
{
    shared int* popped;
    shared int* bad;
    ActorInboxNode** detached;
}

private void detachInboxNode(scope ref ActorBorrow!DetachedNodeState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    auto node = context.popInbox();
    if (node is null)
    {
        atomicFetchAdd!(MemoryOrder.rel)(*actor.value.bad, 1);
        return;
    }
    *actor.value.detached = node;
    atomicStore!(MemoryOrder.rel)(*actor.value.popped, 1);
    // Deliberate transfer to a resident completion queue. The actor returns
    // without calling complete(), so actor retirement alone no longer
    // describes this node's old-generation ownership.
}

private class DetachedNodeCompletionJob
{
    TestModuleGeneration generation;
    ActorInboxNode* node;
    shared int arrived;
    shared int release;
    shared int bad;

    this(TestModuleGeneration initialGeneration, ActorInboxNode* initialNode)
    {
        generation = initialGeneration;
        node = initialNode;
    }

    void run()
    {
        atomicStore!(MemoryOrder.rel)(arrived, 1);
        while (atomicLoad!(MemoryOrder.acq)(release) == 0) {}
        if (generation.unloaded)
            atomicFetchAdd!(MemoryOrder.rel)(bad, 1);
        node.complete();
        generation.release(GenerationClaimKind.inboxNode);
    }
}

private void testDetachedNodeBlocksAggregateUnload()
{
    auto rig = new ActorRig();
    shared int popped, bad;
    ActorInboxNode* detached;
    auto owner = rig.createActor!(DetachedNodeState, detachInboxNode)(
        DetachedNodeState(&popped, &bad, &detached),
        "detached-node-fence actor creation");
    auto handle = owner.handle;
    auto generation = new TestModuleGeneration;
    adoptActor(generation, owner);
    check(generation.acquire(GenerationClaimKind.inboxNode),
        "inbox node ownership admitted before send");

    BoundaryMessage message;
    initializeBoundaryMessage(message);
    check(accepted(handle.send(&message.node)),
        "detached-node-fence interaction accepted");
    auto deadline = testDeadline();
    rig.waitUntil(() => atomicLoad!(MemoryOrder.acq)(popped) != 0, deadline,
        "detached-node-fence pop timeout");
    check(detached is &message.node && !message.node.available,
        "popped node remains processing after actor callback returns");

    auto completion = new DetachedNodeCompletionJob(generation, detached);
    auto completionThread = new Thread(&completion.run);
    completionThread.start();
    waitFlag(completion.arrived, deadline,
        "detached inbox-node completion did not stall");
    generation.close();
    check(!generation.tryUnload(),
        "detached node first allows actor retirement before unload");
    check(generation.actorCount == 0 && rig.runtime.live == 0
            && generation.claims(GenerationClaimKind.inboxNode) == 1,
        "popped node remains sole aggregate claimant");
    check(!generation.tryUnload() && !generation.unloaded,
        "popped-but-uncompleted node blocks aggregate unload");

    atomicStore!(MemoryOrder.rel)(completion.release, 1);
    completionThread.join();
    check(atomicLoad!(MemoryOrder.acq)(completion.bad) == 0
            && atomicLoad!(MemoryOrder.acq)(bad) == 0
            && message.node.available,
        "detached node completes before unload");
    check(generation.tryUnload(),
        "aggregate unload crosses after detached-node completion");

    rig.close(true, "detached-node-fence runtime drained");
}

void testAggregateModuleUnloadFence()
{
    testCallbackBlocksAggregateUnload();
    testDestructorBlocksAggregateUnload();
    testSenderBlocksAggregateUnload();
    testDetachedNodeBlocksAggregateUnload();
    printf("actor module-generation aggregate unload fence OK\n");
    fflush(stdout);
}

/++
 + Deterministic send/retire, wave, slot-reservation, and copied-owner
 + interleaving tests for antfarm.actors.
 +/
module interleavings_test;

import actors_common;
import antfarm;
import antfarm.actors;
import antfarm.allocation : freeAligned64;
import core.atomic;
import core.stdc.stdio : fflush, printf, stdout;
import core.thread : Thread;
import core.time : MonoTime;

// -------------------------------------------------------------------------
// Send/retire boundary and wave-race hooks
// -------------------------------------------------------------------------

private __gshared shared(int) g_raceArrived;
private __gshared shared(int) g_raceRelease;
private __gshared ActorInboxNode* g_raceNode;

private void claimRaceHook(ActorTestPoint point, ActorInboxNode* node)
    nothrow @nogc @system
{
    if (point != ActorTestPoint.submissionReserved || node != g_raceNode)
        return;
    atomicFetchAdd!(MemoryOrder.acq_rel)(g_raceArrived, 1);
    while (atomicLoad!(MemoryOrder.acq)(g_raceRelease) == 0) {}
}

private void waveReleaseHook(ActorTestPoint point, ActorInboxNode*)
    nothrow @nogc @system
{
    if (point != ActorTestPoint.waveMembershipReleased) return;
    atomicStore!(MemoryOrder.rel)(g_hookArrived, 1);
    while (atomicLoad!(MemoryOrder.acq)(g_hookRelease) == 0) {}
}

// -------------------------------------------------------------------------
// Deterministic send/retire interleavings
// -------------------------------------------------------------------------

private void testCloseBoundary(ActorTestPoint point)
{
    CountedAllocator counts;
    auto rig = new ActorRig(1, 1, 1, true, true, countedPolicy(counts),
        "boundary rig allocation");
    BoundaryResult output;
    auto owner = rig.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&output), "boundary actor allocation");
    auto handle = owner.handle;

    BoundaryMessage message;
    initializeBoundaryMessage(message);
    BoundaryMessage rejected;
    initializeBoundaryMessage(rejected);
    armBlockingHook(point, &message.node);

    auto deadline = testDeadline();
    PausedSender!BoundaryState sender;
    sender.start(handle, &message.node, deadline,
        "sender did not reach forced boundary");

    check(owner.requestRetire() == ActorRetireResult.requested,
        "retirement request at forced boundary");
    check(!owner.retired, "in-flight reservation prevents early retirement");
    check(handle.send(&rejected.node) == ActorSendResult.closed,
        "close rejects a later sender while reservation is paused");

    if (point == ActorTestPoint.inboxPublished
            || point == ActorTestPoint.activationSignalled)
    {
        // The head publication is sufficient for the actor to consume the
        // node; the reservation still prevents final retirement.
        if (point == ActorTestPoint.inboxPublished)
            check(handle.wake() == ActorWakeResult.closed,
                "ordinary wake is closed after retirement");
        rig.flushAndConsume();
        check(output.consumed == 1,
            "published node visible before sender releases reservation");
        check(!owner.retired,
            "processed node still waits for sender reservation release");
    }

    check(accepted(sender.resume()), "pre-close reservation remains accepted");
    rig.drainRetired(owner, deadline, "deterministic boundary drain timeout");

    check(output.consumed == 1 && output.bad == 0,
        "forced-boundary payload consumed exactly once and intact");
    check(output.sum == (message.a ^ message.c),
        "forced-boundary payload checksum");
    check(message.node.available && rejected.node.available,
        "forced-boundary node ownership returned");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "forced-boundary actor reclaim");
    rig.close(true, "forced-boundary runtime drained");
    check(counts.allocations == counts.deallocations,
        "forced-boundary allocator balance");
}

private void testClaimIsNotPublication()
{
    auto rig = new ActorRig();
    scope (exit) rig.close();
    BoundaryResult output;
    auto owner = rig.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&output));
    auto handle = owner.handle;

    BoundaryMessage message;
    initializeBoundaryMessage(message);
    armBlockingHook(ActorTestPoint.nodeClaimed, &message.node);
    auto deadline = testDeadline();
    PausedSender!BoundaryState sender;
    sender.start(handle, &message.node, deadline,
        "sender did not pause after node claim");

    check(!message.node.available, "claimed node is caller-inaccessible");
    check(handle.wake() == ActorWakeResult.queued,
        "independent activation while claimed node is unpublished");
    rig.waitUntil(() => output.activations != 0, deadline,
        "unpublished-node activation timeout");
    check(output.consumed == 0,
        "node claim alone does not expose partially published payload");

    check(accepted(sender.resume()), "claimed node send completes");
    check(owner.requestRetire() == ActorRetireResult.requested,
        "claim/publication retirement");
    rig.drainRetired(owner, deadline, "deterministic boundary drain timeout");
    check(output.consumed == 1 && output.bad == 0 && message.node.available,
        "published payload appears once and intact");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "claim/publication reclaim");
}

private void testReleasedReservationIsQuiescent()
{
    auto rig = new ActorRig();
    BoundaryResult output;
    auto owner = rig.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&output));
    auto handle = owner.handle;

    BoundaryMessage message;
    initializeBoundaryMessage(message);
    armBlockingHook(ActorTestPoint.submissionReleased, &message.node);
    auto deadline = testDeadline();
    PausedSender!BoundaryState sender;
    sender.start(handle, &message.node, deadline,
        "sender did not pause after reservation release");

    check(owner.requestRetire() == ActorRetireResult.requested,
        "retire after submission reservation release");
    rig.drainRetired(owner, deadline, "deterministic boundary drain timeout");
    check(output.consumed == 1 && output.bad == 0 && message.node.available,
        "released reservation no longer delays drain or retirement");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "old generation reclaims while send frame returns locally");

    // Reuse the stable slot while the old send is stopped after its final
    // slot access. This pins down the exact end of submission quiescence.
    auto replacement = rig.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&output));
    check(replacement.handle.generation != handle.generation,
        "slot reuse after sender reservation release");
    check(replacement.requestRetire() == ActorRetireResult.requested
            && replacement.retired,
        "replacement idle retirement");
    check(replacement.reclaim() == ActorReclaimResult.reclaimed,
        "replacement reclaim");

    check(accepted(sender.resume()),
        "old accepted send returns after safe slot reuse");
    rig.close(true, "released-reservation runtime drained");
}

private void testContendedNodeClaimDuringClose()
{
    enum senderCount = 8;
    auto rig = new ActorRig();
    scope (exit) rig.close();
    BoundaryResult output;
    auto owner = rig.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&output));
    auto handle = owner.handle;

    BoundaryMessage message;
    initializeBoundaryMessage(message);
    g_raceNode = &message.node;
    atomicStore!(MemoryOrder.rel)(g_raceArrived, 0);
    atomicStore!(MemoryOrder.rel)(g_raceRelease, 0);
    setActorTestHook(&claimRaceHook);
    NodeSender!BoundaryState[senderCount] senders;
    Thread[senderCount] threads;
    foreach (i; 0 .. senderCount)
    {
        senders[i] = new NodeSender!BoundaryState(handle, &message.node);
        threads[i] = new Thread(&senders[i].run);
        threads[i].start();
    }
    auto deadline = testDeadline();
    while (atomicLoad!(MemoryOrder.acq)(g_raceArrived) != senderCount)
    {
        check(MonoTime.currTime < deadline,
            "claim-race reservations did not rendezvous");
        Thread.yield();
    }

    check(owner.requestRetire() == ActorRetireResult.requested,
        "claim-race close after all reservations");
    check(!owner.retired, "claim-race reservations prevent premature retirement");
    atomicStore!(MemoryOrder.rel)(g_raceRelease, 1);
    foreach (thread; threads) thread.join();
    setActorTestHook(null);
    g_raceNode = null;

    size_t acceptedCount;
    size_t busyCount;
    foreach (sender; senders)
    {
        if (accepted(sender.result)) ++acceptedCount;
        else if (sender.result == ActorSendResult.nodeBusy) ++busyCount;
    }
    check(acceptedCount == 1 && busyCount == senderCount - 1,
        "exactly one pre-close reservation claims a contended node");
    rig.drainRetired(owner, deadline, "deterministic boundary drain timeout");
    check(output.consumed == 1 && output.bad == 0 && message.node.available,
        "contended node delivered and completed exactly once");
    check(owner.reclaim() == ActorReclaimResult.reclaimed, "claim-race reclaim");
}

// -------------------------------------------------------------------------
// Wave admission, signal race, membership pin, and credit tests
// -------------------------------------------------------------------------

private struct WavePinResult
{
    ulong waveCalls;
    ulong autonomousCalls;
    ulong inboxNodes;
}

private struct WavePinState { WavePinResult* result; }

private void wavePinDormant(scope ref ActorBorrow!WavePinState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    ++actor.value.result.autonomousCalls;
    while (auto node = context.popInbox())
    {
        ++actor.value.result.inboxNodes;
        node.complete();
    }
}

private void wavePinOperation(scope ref ActorBorrow!WavePinState actor)
    nothrow @nogc @system
{
    ++actor.value.result.waveCalls;
}

private alias WaveRacePublisher = WavePublisher!(WavePinState, wavePinOperation);

/// Force either a signal in the CAS/owner-store gap, or an accepted sender
/// whose zero-owner check preceded admission and whose signal follows it.
void testWaveSignalRace(bool send, bool lateSender = false)
{
    auto rig = new ActorRig(1, 1, 2);
    scope (exit) rig.close();
    WavePinResult output;
    auto owner = rig.createActor!(WavePinState, wavePinDormant)(
        WavePinState(&output), "wave signal actor allocation");
    auto handle = owner.handle;
    auto deadline = testDeadline();
    ActorInboxNode node;
    node.initialize(null);
    ActorSendResult sent;
    Thread sender;
    if (lateSender)
    {
        // Release/acquire hook flags publish the selected seam and join the
        // sender's owner check before wave admission, then resume its signal.
        armBlockingHook(ActorTestPoint.submissionReserved, &node);
        sender = new Thread({ sent = handle.send(&node); });
        sender.start();
        waitFlag(g_hookArrived, deadline, "wave late sender reservation timeout");
    }
    else
    {
        // The hook's release/acquire flags order our signal strictly after
        // lifecycle reservation and before the publisher's owner store.
        armWaveReserveOnly();
    }
    auto publisher = new WaveRacePublisher(rig.farm, handle);
    publisher.start();
    if (lateSender)
    {
        waitFlag(publisher.published, deadline, "wave late sender publication timeout");
        releaseHook();
        sender.join();
    }
    else
    {
        waitFlag(g_waveReserveArrived, deadline, "wave signal reservation timeout");
        if (send) sent = handle.send(&node);
        else check(handle.wake() == ActorWakeResult.coalesced,
            "wave reservation wake coalesces");
        atomicStore!(MemoryOrder.rel)(g_waveReserveRelease, 1);
        waitFlag(publisher.published, deadline, "wave signal publication timeout");
    }
    disarmHook();
    if (send) check(sent == ActorSendResult.coalesced,
        "wave reservation send coalesces");
    check(publisher.written == 1, "wave signal member admitted");
    // Join the publisher before reading its completion handle; consumption
    // remains on this thread so the post-wave activation cannot run early.
    publisher.sealAndJoin(deadline);
    rig.waitUntil(() => publisher.completion.finished, deadline,
        "wave signal completion timeout", 1, DEFAULT_AVG_COST, false, true);
    check(output.waveCalls == 1 && output.autonomousCalls == 0,
        "wave operation completes before autonomous activation");
    check(rig.runtime.ready == 1, "wave signal queues post-wave activation");
    rig.waitUntil(() => output.autonomousCalls != 0, deadline,
        "wave signal autonomous timeout", 1, avgCostForChunk(32));
    check(output.autonomousCalls == 1 && output.inboxNodes == (send ? 1 : 0),
        "wave signal honoured exactly once");
    if (send) check(node.available && node.outcome == ActorNodeOutcome.completed,
        "wave signal send completed");
    check(!publisher.completion.failed,
        "benign wave signal must not fail the completed wave");
    check(publisher.completion.interrupted,
        "wave records the observed signal independently of failure");
    if (lateSender)
    {
        auto old = publisher.completion;
        publisher.wave.begin(rig.farm);
        check(!old.valid && !old.interrupted && !old.failed && !old.finished,
            "reused wave invalidates old outcome observations");
        auto fresh = publisher.wave.handle;
        check(!fresh.interrupted && !fresh.failed,
            "new generation clears sticky outcomes");
        ActorHandle!WavePinState[2] duplicates = [handle, handle];
        check(publisher.wave.publish!wavePinOperation(duplicates[], rig.token) == 0,
            "duplicate wave member rejected");
        auto rejected = publisher.wave.seal();
        check(rejected.finished && rejected.failed && !rejected.interrupted,
            "duplicate rejection remains structural failure");
    }
    check(owner.requestRetire() == ActorRetireResult.requested && owner.retired,
        "wave signal actor retires after drain");
    check(owner.reclaim() == ActorReclaimResult.reclaimed, "wave signal reclaim");
    printf("actor wave signal race OK (send=%d late=%d)\n", send, lateSender);
}

void testWaveMembershipPinsRetiredActor()
{
    Quarantine quarantine;
    auto rig = new ActorRig(1, 1, 2, true, true, quarantine.policy(),
        "wave-race rig allocation");
    scope (exit) rig.close();
    WavePinResult output;
    auto owner = rig.createActor!(WavePinState, wavePinDormant)(
        WavePinState(&output), "wave-race actor allocation");

    armWaveReserveOnly();
    auto publisher = new WaveRacePublisher(rig.farm, owner.handle);
    publisher.start();
    auto deadline = testDeadline();
    waitFlag(g_waveReserveArrived, deadline,
        "wave publisher did not pause after lifecycle reservation");

    // The lifecycle reservation won, but waveOwner is deliberately not yet
    // visible. Retirement may therefore close this actor and must be joined
    // through the wave callback's pending path.
    check(owner.requestRetire() == ActorRetireResult.requested,
        "wave-race retirement wins before membership publication");
    check(!owner.retired, "reserved wave payload prevents immediate retirement");

    atomicStore!(MemoryOrder.rel)(g_waveReserveRelease, 1);
    waitFlag(publisher.published, deadline, "wave-race table publication timeout");
    setActorTestHook(null);
    check(publisher.written == 1, "retirement race preserves reserved wave payload");

    rig.waitUntil(() => publisher.wave.handle.progress == 1, deadline,
        "wave-race payload completion timeout", 1, DEFAULT_AVG_COST, false, true);
    rig.drainRetired(owner, deadline, "wave-race retirement drain timeout",
        1, avgCostForChunk(32));

    check(output.waveCalls == 1 && output.autonomousCalls == 0,
        "wave-race operation executes before retirement without overlap");
    check(!publisher.wave.handle.finished,
        "open aggregate retains completed actor membership");
    check(owner.reclaim() == ActorReclaimResult.busy,
        "wave membership pins retired actor state and runtime");

    armBlockingHook(ActorTestPoint.waveMembershipReleased);
    atomicStore!(MemoryOrder.rel)(publisher.sealRequested, 1);
    waitFlag(g_hookArrived, deadline, "wave membership release boundary timeout");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "owner release immediately permits actor reclamation");
    rig.destroyRuntime(true, "wave-race runtime drained");
    releaseHook();
    waitFlag(publisher.done, deadline, "wave-race seal timeout");
    publisher.thread.join();
    disarmHook();
    check(publisher.completion.finished && !publisher.completion.failed
            && publisher.completion.interrupted,
        "raced retirement finishes the sealed wave as interrupted");
    check(quarantine.count == 3, "actor state, slots and runtime quarantined");
    foreach (i; 0 .. quarantine.count)
    {
        foreach (byte_; (cast(ubyte*) quarantine.pointers[i])[0 .. quarantine.sizes[i]])
            check(byte_ == 0xDD, "wave touched reclaimed runtime storage");
        freeAligned64(quarantine.pointers[i]);
    }
}

void testWaveReleaseAllowsImmediateReuse()
{
    auto rig = new ActorRig(2, 1, 2);
    scope (exit) rig.close();
    WavePinResult[2] outputs;
    ActorOwner!WavePinState[2] owners;
    foreach (i; 0 .. owners.length)
        owners[i] = rig.createActor!(WavePinState, wavePinDormant)(
            WavePinState(&outputs[i]), "wave release actor allocation");

    auto publisher = new WaveRacePublisher(rig.farm, owners[0].handle);
    publisher.start();
    auto deadline = testDeadline();
    waitFlag(publisher.published, deadline, "wave release publication timeout");
    rig.waitUntil(() => publisher.wave.handle.progress == 1, deadline,
        "wave release completion timeout", 1, DEFAULT_AVG_COST, false, true);
    atomicStore!(MemoryOrder.rel)(g_hookArrived, 0);
    atomicStore!(MemoryOrder.rel)(g_hookRelease, 0);
    setActorTestHook(&waveReleaseHook);
    atomicStore!(MemoryOrder.rel)(publisher.sealRequested, 1);
    waitFlag(g_hookArrived, deadline, "wave release did not pause after unpin");

    // Releasing the pin permits immediate reuse, even before the previous
    // wave has published aggregate completion. Make the reused slot the new
    // list head, with another member behind it: any late clearing of its
    // waveNext would lose that member and leave its lifetime pin stuck.
    ActorWave next;
    next.begin(rig.farm);
    ActorHandle!WavePinState[2] members = [owners[1].handle, owners[0].handle];
    check(next.publish!wavePinOperation(members[], rig.token, avgCostForChunk(32)) == 2,
        "released actor accepts a new wave immediately");
    releaseHook();
    publisher.thread.join();
    setActorTestHook(null);
    check(publisher.completion.finished && !publisher.completion.failed,
        "previous wave completes after actor reuse");

    auto completion = next.seal();
    rig.waitUntil(() => completion.finished, deadline,
        "replacement wave completion timeout", 1, DEFAULT_AVG_COST, false, true);
    check(!completion.failed && outputs[0].waveCalls == 2
            && outputs[1].waveCalls == 1,
        "both generations of wave operations run exactly once");
    foreach (ref owner; owners)
    {
        check(owner.requestRetire() == ActorRetireResult.requested,
            "replacement wave releases every actor membership");
        check(owner.reclaim() == ActorReclaimResult.reclaimed,
            "replacement wave permits actor reclamation");
    }
}

private void testRetirementJoinsLateSignal()
{
    auto rig = new ActorRig();
    scope (exit) rig.close();
    BoundaryResult output;
    auto owner = rig.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&output), "retirement join actor allocation");
    BoundaryMessage message;
    initializeBoundaryMessage(message);

    armRetirementJoinHook(ActorTestPoint.submissionReserved, &message.node);
    immutable deadline = testDeadline();
    PausedSender!BoundaryState sender;
    sender.start(owner.handle, &message.node, deadline,
        "retirement join sender reservation");

    ActorRetireResult result;
    auto retireThread = new Thread({ result = owner.requestRetire(); });
    retireThread.start();
    waitFlag(g_retirementIdleArrived, deadline,
        "retirement did not sample idle before joining submissions");

    // L was sampled idle, but this accepted sender queues an activation and
    // drops the last reservation before retirement reads the closed gate.
    check(accepted(sender.resume(false)), "retirement join accepted sender");
    check(rig.runtime.ready == 1 && !owner.retired,
        "late signal remains queued before retirement resumes");
    atomicStore!(MemoryOrder.rel)(g_retirementIdleRelease, 1);
    retireThread.join();
    disarmHook();
    check(result == ActorRetireResult.requested && !owner.retired,
        "idle sample must be refreshed after the submission join");
    rig.drainRetired(owner, deadline, "deterministic boundary drain timeout");
    check(output.consumed == 1 && output.bad == 0 && message.node.available,
        "retirement join preserves the accepted message");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "retirement join reclamation");
}

// -------------------------------------------------------------------------
// Retirement gate-before-inbox ordering
// -------------------------------------------------------------------------

private struct GateOrderState { int unused; }

private __gshared shared(int) g_gateBlockHandler;
private __gshared shared(int) g_gateInHandler;
private __gshared shared(int) g_gateReleaseHandler;
private __gshared shared(int) g_gateSelfRetire;
private __gshared shared(int) g_gateProcessed;
private __gshared shared(int) g_gateArm = -1;
private __gshared shared(int) g_gateArrived;
private __gshared shared(int) g_gateRelease;

private void gateOrderActor(scope ref ActorBorrow!GateOrderState,
        scope ref ActorContext context) nothrow @nogc @system
{
    if (cas(&g_gateBlockHandler, 1, 0))
    {
        atomicStore!(MemoryOrder.rel)(g_gateInHandler, 1);
        while (atomicLoad!(MemoryOrder.acq)(g_gateReleaseHandler) == 0) {}
    }
    while (auto node = context.popInbox())
    {
        atomicFetchAdd!(MemoryOrder.acq_rel)(g_gateProcessed, 1);
        node.complete();
    }
    if (cas(&g_gateSelfRetire, 1, 0)) context.retire();
}

/// Parks once at the armed retirement seam (between the gate and inbox
/// reads); the sender's reservation stall goes through blockingActorHook.
private void gateOrderHook(ActorTestPoint point, ActorInboxNode* node)
    nothrow @nogc @system
{
    if (cast(int) point == atomicLoad!(MemoryOrder.acq)(g_gateArm)
            && cas(&g_gateArm, cast(int) point, -1))
    {
        atomicStore!(MemoryOrder.rel)(g_gateArrived, 1);
        while (atomicLoad!(MemoryOrder.acq)(g_gateRelease) == 0) {}
        return;
    }
    blockingActorHook(point, node);
}

private enum GateOrderMode { exit, entry, self }

/// A sender reserved before the close finishes its push, signal and
/// release while retirement is parked between its gate and inbox reads.
/// The actor is already PENDING (a retirement drive or an earlier send),
/// so the late signal rewrites the lifecycle word with the same value and
/// the retirement CAS cannot notice it; only the gate-before-inbox order
/// keeps the accepted message from being dropped at RETIRED.
private void testRetirementGateBeforeInbox(GateOrderMode mode)
{
    auto rig = new ActorRig(1, 1, 1, true, false);
    scope (exit) rig.close();
    auto owner = rig.createActor!(GateOrderState, gateOrderActor)(
        GateOrderState(0), "gate order actor allocation");
    auto handle = owner.handle;

    shared int stopConsumer;
    auto consumerJob = new BackgroundConsumer(rig.farm, &stopConsumer);
    auto consumer = new Thread(&consumerJob.run);
    consumer.start();
    scope (exit) { atomicStore!(MemoryOrder.rel)(stopConsumer, 1); consumer.join(); }

    ActorInboxNode late;
    late.initialize(null, 2);
    ActorInboxNode early;
    early.initialize(null, 1);
    atomicStore!(MemoryOrder.rel)(g_gateBlockHandler, 0);
    atomicStore!(MemoryOrder.rel)(g_gateInHandler, 0);
    atomicStore!(MemoryOrder.rel)(g_gateReleaseHandler, 0);
    atomicStore!(MemoryOrder.rel)(g_gateSelfRetire, 0);
    atomicStore!(MemoryOrder.rel)(g_gateProcessed, 0);
    atomicStore!(MemoryOrder.rel)(g_gateArm, -1);
    atomicStore!(MemoryOrder.rel)(g_gateArrived, 0);
    atomicStore!(MemoryOrder.rel)(g_gateRelease, 0);
    armBlockingHook(ActorTestPoint.submissionReserved, &late, &gateOrderHook);
    scope (exit) disarmHook();
    immutable deadline = testDeadline();

    ActorSendResult lateResult;
    auto sender = new Thread({ lateResult = handle.send(&late); });
    immutable expected = mode == GateOrderMode.self ? 2 : 1;
    final switch (mode)
    {
    case GateOrderMode.exit:
    case GateOrderMode.self:
        atomicStore!(MemoryOrder.rel)(g_gateBlockHandler, 1);
        if (mode == GateOrderMode.self)
            atomicStore!(MemoryOrder.rel)(g_gateSelfRetire, 1);
        check(handle.wake() == ActorWakeResult.queued, "gate order wake");
        while (rig.runtime.flush(rig.token, 8, DEFAULT_AVG_COST) == 0)
            Thread.yield();
        waitFlag(g_gateInHandler, deadline, "gate order handler start");
        if (mode == GateOrderMode.self)
            check(accepted(handle.send(&early)),
                "gate order early send while running");
        sender.start();
        waitFlag(g_hookArrived, deadline, "gate order sender reservation");
        if (mode == GateOrderMode.exit)
            check(owner.requestRetire() == ActorRetireResult.requested,
                "gate order retirement while running");
        atomicStore!(MemoryOrder.rel)(g_gateArm,
            cast(int) ActorTestPoint.retirementExitGateObserved);
        atomicStore!(MemoryOrder.rel)(g_gateReleaseHandler, 1);
        break;
    case GateOrderMode.entry:
        check(handle.wake() == ActorWakeResult.queued, "gate order wake");
        sender.start();
        waitFlag(g_hookArrived, deadline, "gate order sender reservation");
        check(owner.requestRetire() == ActorRetireResult.requested,
            "gate order retirement while scheduled");
        atomicStore!(MemoryOrder.rel)(g_gateArm,
            cast(int) ActorTestPoint.retirementEntryGateObserved);
        while (rig.runtime.flush(rig.token, 8, DEFAULT_AVG_COST) == 0)
            Thread.yield();
        break;
    }
    waitFlag(g_gateArrived, deadline, "gate order retirement seam");
    releaseHook();
    sender.join();
    check(accepted(lateResult), "gate order late sender accepted");
    atomicStore!(MemoryOrder.rel)(g_gateRelease, 1);

    rig.waitUntil(() => owner.retired && late.available, deadline,
        "gate order drain timeout", 8, DEFAULT_AVG_COST, true, false);
    check(atomicLoad!(MemoryOrder.acq)(g_gateProcessed) == expected,
        "gate order retirement processes every accepted message");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "gate order reclamation");
}

private void waveCreditHook(ActorTestPoint point, ActorInboxNode*)
    nothrow @nogc @system
{
    if (point != ActorTestPoint.waveTableProgressRecorded) return;
    if (cas(&g_hookArrived, 0, 1))
        while (atomicLoad!(MemoryOrder.acq)(g_hookRelease) == 0) {}
}

void testWaveCompletionCreditPinsDescriptor(bool twoTables)
{
    auto rig = new ActorRig(2, 2, 1, true, false);
    scope (exit) rig.close();
    WavePinResult[2] outputs;
    ActorOwner!WavePinState[2] owners;
    foreach (i; 0 .. 2)
        owners[i] = rig.createActor!(WavePinState, wavePinDormant)(
            WavePinState(&outputs[i]));
    ActorWave wave;
    wave.begin(rig.farm);
    ActorHandle!WavePinState[2] members = [owners[0].handle, owners[1].handle];
    atomicStore(g_hookArrived, 0);
    atomicStore(g_hookRelease, 0);
    setActorTestHook(&waveCreditHook);
    shared int started;
    auto worker = new Thread({
        ConsumerView view;
        check(view.subscribe(rig.farm) >= 0, "credit regression subscribe");
        scope (exit) view.unsubscribe();
        atomicStore(started, 1);
        while (!view.consumeNext()) Thread.yield();
    });
    worker.start();
    auto deadline = testDeadline();
    waitFlag(started, deadline, "credit regression worker start");
    check(wave.publish!wavePinOperation(members[0 .. 1], rig.token, avgCostForChunk(32)) == 1,
        "credit regression publish");
    waitFlag(g_hookArrived, deadline, "credit regression notification pause");
    check(wave.handle.progress == 1 && wave.handle.length == 1,
        "credit regression progress recorded");
    if (twoTables)
        check(wave.publish!wavePinOperation(members[1 .. 2], rig.token, avgCostForChunk(32)) == 1,
            "credit regression second table");
    auto old = wave.seal();
    check(!old.finished, "progress equality must not release active table notification");
    if (twoTables)
    {
        auto other = new Thread({
            ConsumerView view;
            check(view.subscribe(rig.farm) >= 0, "credit regression second subscribe");
            scope (exit) view.unsubscribe();
            while (wave.handle.progress != 2)
            {
                view.consumeNext();
                check(MonoTime.currTime < deadline, "credit regression second consumer timeout");
            }
        });
        other.start();
        other.join(); // the second hook has returned, the first is still paused
        check(old.progress == 2 && old.length == 2 && !old.finished,
            "another hook must not finish while a peer still holds credit");
    }
    check(owners[0].handle.wake() == ActorWakeResult.waveOwned,
        "active notification retains membership");
    releaseHook();
    while (!old.finished)
        check(MonoTime.currTime < deadline, "credit regression finish timeout");
    // Reuse before joining the old notification's thread: dropping the final
    // credit must really be its last descriptor access.
    wave.begin(rig.farm);
    check(wave.seal().finished && !old.valid,
        "credit regression immediate descriptor reuse");
    worker.join();
    setActorTestHook(null);
    check(outputs[0].waveCalls == 1 && outputs[1].waveCalls == (twoTables ? 1 : 0),
        "credit regression exactly once");
    foreach (ref owner; owners)
    {
        check(owner.requestRetire() == ActorRetireResult.requested,
            "credit regression retire");
        check(owner.reclaim() == ActorReclaimResult.reclaimed,
            "credit regression reclaim");
    }
}

// Contract characterization, not a bug reproduction. Public `finished` is
// stored before the optional user completion callback runs. An owner may
// observe `finished` and `begin` a new generation while that callback is
// still executing. The callback's context must outlive the callback; an old
// callback must not touch a reused descriptor without its own synchronization.
private struct CompletionContractProbe
{
    ActorWave* wave;
    shared int entered;
    shared int go;
    ulong observedGeneration;
}

private void completionContractCallback(void* p) nothrow @nogc @system
{
    auto probe = cast(CompletionContractProbe*) p;
    atomicStore!(MemoryOrder.rel)(probe.entered, 1);
    while (atomicLoad!(MemoryOrder.acq)(probe.go) == 0) pause();
    probe.observedGeneration = probe.wave.handle.generation;
}

void testCompletionCallbackRunsAfterFinished()
{
    auto farm = AntFarm.create();
    scope (exit) farm.destroy();
    ActorWave wave;
    CompletionContractProbe probe;
    probe.wave = &wave;
    wave.begin(farm, ActorWaveCompletionHook(&probe, &completionContractCallback));
    auto old = wave.handle;
    check(old.generation == 1, "completion contract starts at generation 1");
    auto sealer = new Thread({ wave.seal(); });
    sealer.start();
    immutable deadline = testDeadline();
    waitFlag(probe.entered, deadline, "completion contract callback did not start");
    check(old.finished, "finished is visible before the completion callback returns");
    wave.begin(farm);
    check(wave.handle.generation == 2 && wave.handle.generation != old.generation,
        "begin is allowed while the old completion callback is still running");
    check(!old.valid, "old handle does not track the new generation");
    atomicStore!(MemoryOrder.rel)(probe.go, 1);
    sealer.join();
    check(probe.observedGeneration == 2,
        "old completion callback can observe the new generation");
    check(wave.seal().finished, "completion contract seals the new generation");
    printf("actor completion-callback contract OK (callback may outlive finished)\n");
    fflush(stdout);
}

void testDeterministicInterleavings()
{
    testClaimIsNotPublication();
    testCloseBoundary(ActorTestPoint.submissionReserved);
    testCloseBoundary(ActorTestPoint.nodeClaimed);
    testCloseBoundary(ActorTestPoint.inboxPublished);
    testCloseBoundary(ActorTestPoint.activationSignalled);
    testContendedNodeClaimDuringClose();
    testReleasedReservationIsQuiescent();
    testWaveSignalRace(false);
    testWaveSignalRace(true);
    testWaveSignalRace(true, true);
    testWaveCompletionCreditPinsDescriptor(false);
    testWaveCompletionCreditPinsDescriptor(true);
    testWaveMembershipPinsRetiredActor();
    testWaveReleaseAllowsImmediateReuse();
    testRetirementJoinsLateSignal();
    testRetirementGateBeforeInbox(GateOrderMode.exit);
    testRetirementGateBeforeInbox(GateOrderMode.entry);
    testRetirementGateBeforeInbox(GateOrderMode.self);
    printf("actor deterministic interleavings OK\n");
    fflush(stdout);
}

// -------------------------------------------------------------------------
// Final-access pins, chunked slot reservation, occupancy gate, copied owners
// -------------------------------------------------------------------------

private void verifyReplacementAdmission(AntFarm* farm, ActorRuntime* runtime,
        ref ActorOwner!BoundaryState replacement)
{
    auto token = farm.registerProducer(Tier.small);
    ConsumerView view;
    check(view.subscribe(farm) >= 0, "replacement subscription");
    BoundaryMessage message;
    initializeBoundaryMessage(message);
    check(replacement.handle.send(&message.node) == ActorSendResult.queued,
        "new generation admission survives delayed old owner");
    check(replacement.handle.wake() == ActorWakeResult.coalesced,
        "new generation wake survives delayed old owner");
    auto deadline = testDeadline();
    while (!message.node.available)
    {
        runtime.flush(token, 1, DEFAULT_AVG_COST);
        view.consumeNext();
        check(MonoTime.currTime < deadline, "replacement message completion timeout");
    }
    check(replacement.requestRetire() == ActorRetireResult.requested &&
        replacement.reclaim() == ActorReclaimResult.reclaimed,
        "replacement remains independently reclaimable");
    view.unsubscribe();
    farm.unregisterProducer(token);
}

private struct PinnedRunningState
{
    shared int* entered;
    shared int* release;
}

private void pinnedRunningActor(scope ref ActorBorrow!PinnedRunningState actor,
        scope ref ActorContext) nothrow @nogc @system
{
    atomicStore!(MemoryOrder.rel)(*actor.value.entered, 1);
    while (atomicLoad!(MemoryOrder.acq)(*actor.value.release) == 0) {}
}

private void replacementRetirementHook(ActorTestPoint point, ActorInboxNode*)
    nothrow @nogc @system
{
    if (point != ActorTestPoint.retirementBeforeGateClose) return;
    atomicStore!(MemoryOrder.rel)(g_raceArrived, 1);
    while (atomicLoad!(MemoryOrder.acq)(g_raceRelease) == 0) {}
}

private void testRetirementFinalAccess()
{
    // Idle terminal publication releases the pin itself. Reuse the slot while the
    // old retirement call is still on its stack; it must not later clear a
    // new generation's pin or close its submission gate.
    {
        auto rig = new ActorRig(1, 1, 1, false, false);
        scope (exit) rig.close();
        BoundaryResult result;
        auto owner = rig.runtime.createActor!(BoundaryState, boundaryActor)(
            BoundaryState(&result)).intoErased();
        auto copy = testDuplicateActorOwner(owner);
        armBlockingHook(ActorTestPoint.retirementAfterPublish);
        ActorRetireResult retired;
        auto thread = new Thread({ retired = owner.requestRetire(); });
        thread.start();
        waitFlag(g_hookArrived, testDeadline(), "idle retirement final access");
        atomicStore(g_hookTarget, -1);
        check(copy.retired && copy.reclaim() == ActorReclaimResult.reclaimed,
            "terminal publication releases idle pin");
        auto replacementOwner = rig.runtime.createActor!(BoundaryState, boundaryActor)(
            BoundaryState(&result)).intoErased();
        auto replacementCopy = testDuplicateActorOwner(replacementOwner);
        atomicStore(g_raceArrived, 0);
        atomicStore(g_raceRelease, 0);
        setActorTestHook(&replacementRetirementHook);
        auto nextRequest = new Thread({
            check(replacementOwner.requestRetire() == ActorRetireResult.requested,
                "replacement retirement completes");
        });
        nextRequest.start();
        waitFlag(g_raceArrived, testDeadline(), "replacement pin acquired");
        releaseHook();
        thread.join();
        check(retired == ActorRetireResult.requested, "old retirement returns after reuse");
        check(owner.reclaim() == ActorReclaimResult.staleOwner, "old owner remains stale");
        check(replacementCopy.requestRetire() == ActorRetireResult.busy,
            "old retirement cannot clear the replacement generation's pin");
        atomicStore(g_raceRelease, 1);
        nextRequest.join();
        setActorTestHook(null);
        check(replacementCopy.reclaim() == ActorReclaimResult.reclaimed,
            "replacement keeps sole reclaim authority");
        auto finalOwner = rig.runtime.createActor!(BoundaryState, boundaryActor)(
            BoundaryState(&result));
        verifyReplacementAdmission(rig.farm, rig.runtime, finalOwner);
    }
    // A running callback may publish RETIRED before the external request
    // finishes. Its transition must retain the pin until the separate unpin.
    {
        auto rig = new ActorRig(1, 1, 1, true, false);
        scope (exit) rig.close();
        shared int entered, release;
        auto owner = rig.runtime.createActor!(PinnedRunningState, pinnedRunningActor)(
            PinnedRunningState(&entered, &release)).intoErased();
        auto copy = testDuplicateActorOwner(owner);
        check(owner.handle.wake() == ActorWakeResult.queued, "running pin wake");
        auto consumer = new Thread({
            ConsumerView view;
            check(view.subscribe(rig.farm) >= 0, "running pin subscription");
            while (atomicLoad!(MemoryOrder.acq)(entered) == 0) view.consumeNext();
            view.unsubscribe();
        });
        consumer.start();
        auto deadline = testDeadline();
        while (atomicLoad!(MemoryOrder.acq)(entered) == 0)
        {
            rig.runtime.flush(rig.token, 1);
            check(MonoTime.currTime < deadline, "running pin entry timeout");
        }
        armBlockingHook(ActorTestPoint.retirementBeforeUnpin);
        ActorRetireResult retired;
        auto thread = new Thread({ retired = owner.requestRetire(); });
        thread.start();
        waitFlag(g_hookArrived, deadline, "running retirement before unpin");
        check(copy.requestRetire() == ActorRetireResult.busy,
            "running exclusive retirement pin");
        atomicStore!(MemoryOrder.rel)(release, 1);
        consumer.join();
        check(copy.retired && copy.reclaim() == ActorReclaimResult.busy,
            "callback retirement retains external pin");
        releaseHook();
        thread.join();
        setActorTestHook(null);
        check(retired == ActorRetireResult.requested
            && copy.reclaim() == ActorReclaimResult.reclaimed,
            "running final unpin");
        rig.farm.unregisterProducer(rig.token);
        rig.hasToken = false;
        BoundaryResult result;
        auto replacement = rig.runtime.createActor!(BoundaryState, boundaryActor)(
            BoundaryState(&result));
        verifyReplacementAdmission(rig.farm, rig.runtime, replacement);
    }
}

private __gshared ActorRuntime* g_reservationRuntime;
private __gshared size_t g_reservationChunks;
private __gshared size_t[65] g_reservationOccupancy;

private void reservationChunkHook(ActorTestPoint point, ActorInboxNode* node)
    nothrow @nogc @system
{
    if (point != ActorTestPoint.freeSlotsChunkReleased) return;
    immutable index = g_reservationChunks++;
    if (index >= g_reservationOccupancy.length) fatal("too many reservation chunks");
    g_reservationOccupancy[index] = g_reservationRuntime.live;
    if (index == 0) blockingActorHook(point, node);
}

private void testChunkedSlotReservation()
{
    enum size_t capacity = 4097;
    auto rig = new ActorRig(capacity, 1, 1, false, false);
    scope (exit) rig.close();
    BoundaryResult result;
    auto owner = rig.runtime.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&result));
    check(owner.requestRetire() == ActorRetireResult.requested,
        "reservation competitor retired");
    g_reservationRuntime = rig.runtime;
    g_reservationChunks = 0;
    armBlockingHook(ActorTestPoint.freeSlotsChunkReleased, null, &reservationChunkHook);
    size_t reserved;
    auto creator = new Thread({
        reserved = testActorSlotReservation(rig.runtime, capacity);
    });
    creator.start();
    auto deadline = testDeadline();
    waitFlag(g_hookArrived, deadline, "reservation first chunk released");
    check(rig.runtime.live == 65, "first chunk counts exactly 64 reservations");
    shared int reclaimed;
    auto reclaimer = new Thread({
        check(owner.reclaim() == ActorReclaimResult.reclaimed,
            "remote reclaim between reservation chunks");
        atomicStore!(MemoryOrder.rel)(reclaimed, 1);
    });
    reclaimer.start();
    waitFlag(reclaimed, deadline, "reclaim must finish while batch is paused");
    reclaimer.join();
    check(rig.runtime.live == 64, "remote reclaim preserves reserved occupancy");
    releaseHook();
    creator.join();
    setActorTestHook(null);
    check(reserved == capacity && g_reservationChunks == 65,
        "batch includes returned slot without losing reservations");
    foreach (i; 0 .. g_reservationChunks)
        check(g_reservationOccupancy[i] ==
            (i == 0 ? 65 : i == 64 ? capacity : (i + 1) * 64),
            "each gate hold detaches at most 64 slots");
    check(rig.runtime.quiescent, "reservation rollback restores empty runtime");
    check(testActorSlotReservation(rig.runtime, capacity + 1) == capacity
        && rig.runtime.quiescent, "partial reservation rollback retains every slot");
    g_reservationRuntime = null;
}

private void testOccupancyFinalGate()
{
    auto rig = new ActorRig(1, 1, 1, false, false);
    scope (exit) rig.close();
    BoundaryResult result;
    auto owner = rig.runtime.createActor!(BoundaryState, boundaryActor)(
        BoundaryState(&result));
    check(rig.runtime.live == 1, "occupied actor count");
    check(owner.requestRetire() == ActorRetireResult.requested, "occupancy retirement");
    armBlockingHook(ActorTestPoint.freeSlotBeforeUnlock);
    ActorReclaimResult reclaimed;
    auto thread = new Thread({ reclaimed = owner.reclaim(); });
    thread.start();
    waitFlag(g_hookArrived, testDeadline(), "occupancy final gate boundary");
    check(rig.runtime.live == 0 && !rig.runtime.quiescent,
        "zero occupancy cannot hide an unreleased free-slot gate");
    releaseHook();
    thread.join();
    setActorTestHook(null);
    check(reclaimed == ActorReclaimResult.reclaimed && rig.runtime.quiescent,
        "released free-slot gate completes occupancy accounting");
}

void testCopiedOwners()
{
    testChunkedSlotReservation();
    testOccupancyFinalGate();
    testRetirementFinalAccess();
    // Pause every final-access boundary of a retirement request. A copied
    // owner must neither close a reused slot nor free state beneath this call.
    foreach (point; [ActorTestPoint.retirementBeforeGateClose,
            ActorTestPoint.retirementBeforePublish])
    {
        auto rig = new ActorRig(1, 1, 1, false, false);
        scope (exit) rig.close();
        BoundaryResult result;
        auto owner = rig.runtime.createActor!(BoundaryState, boundaryActor)(
            BoundaryState(&result)).intoErased();
        auto copy = testDuplicateActorOwner(owner);
        armBlockingHook(point);
        ActorRetireResult retired;
        auto thread = new Thread({ retired = owner.requestRetire(); });
        thread.start();
        waitFlag(g_hookArrived, testDeadline(), "copied retire did not reach boundary");
        BoundaryMessage rejected;
        initializeBoundaryMessage(rejected);
        check(copy.handle.wake() == ActorWakeResult.closed
            && copy.handle.send(&rejected.node) == ActorSendResult.closed
            && rejected.node.available,
            "closing idle lifecycle rejects wake and new sender without mutation");
        check(copy.reclaim() == ActorReclaimResult.busy,
            "retirement pin blocks copied reclaim");
        auto competing = copy.requestRetire();
        check(competing == ActorRetireResult.busy ||
                competing == ActorRetireResult.alreadyRetired,
            "copied retirement cannot enter pinned generation");
        releaseHook();
        thread.join();
        setActorTestHook(null);
        check(retired == ActorRetireResult.requested && copy.retired,
            "pinned retirement completes");
        check(copy.reclaim() == ActorReclaimResult.reclaimed,
            "copied reclaim after unpin");
        check(owner.reclaim() == ActorReclaimResult.staleOwner,
            "vacant generation is stale");
        auto replacement = rig.runtime.createActor!(BoundaryState, boundaryActor)(
            BoundaryState(&result));
        check(owner.requestRetire() == ActorRetireResult.staleOwner,
            "old retirement cannot affect replacement");
        verifyReplacementAdmission(rig.farm, rig.runtime, replacement);
    }
    foreach (point; [ActorTestPoint.reclaimBeforeClaim,
            ActorTestPoint.reclaimClaimed])
    {
        auto rig = new ActorRig(1, 1, 1, false, false);
        scope (exit) rig.close();
        BoundaryResult result;
        auto owner = rig.runtime.createActor!(BoundaryState, boundaryActor)(
            BoundaryState(&result)).intoErased();
        auto copy = testDuplicateActorOwner(owner);
        check(owner.requestRetire() == ActorRetireResult.requested,
            "reclaim race retirement");
        armBlockingHook(point);
        ActorReclaimResult reclaimed;
        auto thread = new Thread({ reclaimed = owner.reclaim(); });
        thread.start();
        waitFlag(g_hookArrived, testDeadline(), "copied reclaim did not reach boundary");
        atomicStore(g_hookTarget, -1); // Only the first caller stays paused.
        if (point == ActorTestPoint.reclaimBeforeClaim)
        {
            check(copy.reclaim() == ActorReclaimResult.reclaimed,
                "second caller wins unclaimed generation");
            auto replacement = rig.runtime.createActor!(BoundaryState, boundaryActor)(
                BoundaryState(&result));
            releaseHook();
            thread.join();
            check(reclaimed == ActorReclaimResult.busy,
                "old exact-word CAS cannot claim reused generation");
            verifyReplacementAdmission(rig.farm, rig.runtime, replacement);
        }
        else
        {
            check(copy.reclaim() == ActorReclaimResult.busy,
                "exclusive reclaim blocks duplicate free");
            check(copy.handle.wake() == ActorWakeResult.closed,
                "reclaiming generation rejects wake");
            check(copy.requestRetire() == ActorRetireResult.alreadyRetired,
                "reclaiming generation rejects gate writes");
            releaseHook();
            thread.join();
            check(reclaimed == ActorReclaimResult.reclaimed,
                "exclusive reclaimer finishes");
            check(copy.reclaim() == ActorReclaimResult.staleOwner,
                "losing copy becomes stale");
        }
        setActorTestHook(null);
    }
}

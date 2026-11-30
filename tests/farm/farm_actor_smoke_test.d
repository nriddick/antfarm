module farm_actor_smoke_test;

import antfarm.actors;
import antfarm.allocation : allocateAligned64, freeAligned64;
import antfarm.templates;
import core.atomic;
import core.memory : GC;
import core.stdc.stdio : fflush, printf, stdout;
import core.stdc.stdlib : free, malloc;
import core.stdc.string : memset;
import core.thread : Thread;
import core.time : MonoTime, seconds;
import farm_common;

// ---------------------------------------------------------------------
// Experimental actor payload: non-GC storage, serial mutation, retirement
// ---------------------------------------------------------------------

struct ActorAllocCounts
{
    size_t allocations;
    size_t deallocations;
}

void* actorTestAllocate(void* context, size_t bytes, size_t alignment)
    nothrow @nogc @system
{
    if (alignment > 64) return null;
    auto counts = cast(ActorAllocCounts*) context;
    ++counts.allocations;
    return allocateAligned64(bytes);
}

void actorTestDeallocate(void* context, void* memory, size_t, size_t)
    nothrow @nogc @system
{
    auto counts = cast(ActorAllocCounts*) context;
    ++counts.deallocations;
    freeAligned64(memory);
}

struct ActorCounterState
{
    ulong mutations;
    ulong target;
}

__gshared shared(long) g_actorEntries;
__gshared shared(long) g_actorConcurrent;
__gshared shared(long) g_actorCalls;

void actorCounter(scope ref ActorBorrow!ActorCounterState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    immutable entered = atomicFetchAdd!(MemoryOrder.acq_rel)(
        g_actorEntries, 1L);
    if (entered != 0)
        atomicFetchAdd!(MemoryOrder.rel)(g_actorConcurrent, 1L);

    atomicFetchAdd!(MemoryOrder.rel)(g_actorCalls, 1L);
    ++actor.value.mutations;
    immutable finished = actor.value.mutations == actor.value.target;

    atomicFetchSub!(MemoryOrder.rel)(g_actorEntries, 1L);
    if (finished)
        context.retire();
    else
        context.republish();
}

private alias ScopedActorCounterHandler = void function(
        scope ref ActorBorrow!ActorCounterState, scope ref ActorContext)
    nothrow @nogc @system;
private alias UnscopedActorCounterHandler = void function(
        ref ActorBorrow!ActorCounterState, ref ActorContext)
    nothrow @nogc @system;
static assert(is(typeof(&actorCounter) : ScopedActorCounterHandler));
static assert(!is(UnscopedActorCounterHandler : ScopedActorCounterHandler),
    "unscoped actor handlers must not satisfy the callback contract");

struct ErasedActorResult
{
    ulong activations;
    ulong messages;
    ulong sum;
    size_t observedSize;
    size_t observedAlignment;
}

struct ErasedActorState
{
    ErasedActorResult* result;
    ulong target;
}

void erasedActor(scope ref ActorErasedBorrow actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    ref ErasedActorState state = actor.value!ErasedActorState();
    ++state.result.activations;
    state.result.observedSize = actor.stateSize;
    state.result.observedAlignment = actor.stateAlignment;
    while (true)
    {
        auto node = context.popInbox();
        if (node is null) break;
        ++state.result.messages;
        state.result.sum += node.tag;
        node.complete();
    }
    if (state.result.activations == state.target)
        context.retire();
    else
        context.republish();
}

private alias UnscopedErasedHandler = void function(
        ref ActorErasedBorrow, ref ActorContext) nothrow @nogc @system;
static assert(is(typeof(&erasedActor) : ActorErasedHandler));
static assert(!is(UnscopedErasedHandler : ActorErasedHandler),
    "unscoped erased handlers must not satisfy the callback contract");

struct ActorInboxState
{
    ulong consumed;
    ulong sum;
}

struct ActorInboxMessage
{
    ActorInboxNode node;
    ulong value;
}

__gshared shared(long) g_inboxEntries;
__gshared shared(long) g_inboxConcurrent;
__gshared shared(long) g_inboxActivations;
__gshared shared(long) g_inboxConsumed;
__gshared shared(ulong) g_inboxSum;
__gshared shared(long) g_inboxAccepted;
__gshared shared(long) g_inboxClosed;
__gshared shared(long) g_inboxUnexpected;

void inboxActor(scope ref ActorBorrow!ActorInboxState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    enum drainLimit = 7;
    immutable entered = atomicFetchAdd!(MemoryOrder.acq_rel)(
        g_inboxEntries, 1L);
    if (entered != 0)
        atomicFetchAdd!(MemoryOrder.rel)(g_inboxConcurrent, 1L);
    atomicFetchAdd!(MemoryOrder.rel)(g_inboxActivations, 1L);

    foreach (_; 0 .. drainLimit)
    {
        auto node = context.popInbox();
        if (node is null) break;
        auto message = cast(ActorInboxMessage*) node.payload;
        ++actor.value.consumed;
        actor.value.sum += message.value;
        atomicFetchAdd!(MemoryOrder.rel)(g_inboxConsumed, 1L);
        atomicFetchAdd!(MemoryOrder.rel)(g_inboxSum, message.value);
        node.complete();
    }

    atomicFetchSub!(MemoryOrder.rel)(g_inboxEntries, 1L);
}

struct ActorWaveShared
{
    ulong* values;
    ulong* observed;
    size_t count;
}

struct ActorWaveState
{
    ActorWaveShared* sharedState;
    size_t index;
    ulong localValue;
    ulong neighborValue;
}

__gshared shared(long) g_waveAutonomousCalls;

void actorWaveCompletion(void* context) nothrow @nogc @system
{
    auto completions = cast(shared(long)*) context;
    atomicFetchAdd!(MemoryOrder.rel)(*completions, 1L);
}

void actorWaveDormant(scope ref ActorBorrow!ActorWaveState,
        scope ref ActorContext) nothrow @nogc @system
{
    atomicFetchAdd!(MemoryOrder.rel)(g_waveAutonomousCalls, 1L);
}

void actorWaveProduce(scope ref ActorBorrow!ActorWaveState actor)
    nothrow @nogc @system
{
    actor.value.localValue = cast(ulong) actor.value.index * 3UL + 11UL;
    actor.value.sharedState.values[actor.value.index] = actor.value.localValue;
}

void actorWaveObserve(scope ref ActorBorrow!ActorWaveState actor)
    nothrow @nogc @system
{
    immutable neighbor = (actor.value.index + 1)
        % actor.value.sharedState.count;
    actor.value.neighborValue = actor.value.sharedState.values[neighbor];
    actor.value.sharedState.observed[actor.value.index]
        = actor.value.neighborValue;
}

class ActorConsumerJob
{
    AntFarm* farm;
    shared int* stop;
    MonoTime deadline;

    this(AntFarm* actorFarm, shared int* stopFlag, MonoTime limit)
    {
        farm = actorFarm;
        stop = stopFlag;
        deadline = limit;
    }

    void run()
    {
        ConsumerView view;
        if (view.subscribe(farm) < 0)
            fatal("actor consumer subscribe failed");
        while (atomicLoad!(MemoryOrder.acq)(*stop) == 0)
        {
            if (!view.consumeNext())
            {
                if (MonoTime.currTime >= deadline)
                    fatal("actor consumer timeout");
                Thread.yield();
            }
        }
        while (view.consumeNext()) {}
        view.unsubscribe();
    }
}

class ActorInboxProducerJob
{
    ActorHandle!ActorInboxState handle;
    ActorInboxMessage* messages;
    size_t acceptedCount;
    size_t closedCount;
    shared long* ready;
    shared int* releaseClosedPhase;

    this(ActorHandle!ActorInboxState actorHandle,
            ActorInboxMessage* first, size_t accepted,
            size_t closed, shared long* readyCount,
            shared int* releaseFlag)
    {
        handle = actorHandle;
        messages = first;
        acceptedCount = accepted;
        closedCount = closed;
        ready = readyCount;
        releaseClosedPhase = releaseFlag;
    }

    void run()
    {
        foreach (i; 0 .. acceptedCount)
        {
            immutable result = handle.send(&messages[i].node);
            if (result == ActorSendResult.queued
                    || result == ActorSendResult.coalesced)
                atomicFetchAdd!(MemoryOrder.rel)(g_inboxAccepted, 1L);
            else
                atomicFetchAdd!(MemoryOrder.rel)(g_inboxUnexpected, 1L);
        }

        atomicFetchAdd!(MemoryOrder.rel)(*ready, 1L);
        while (atomicLoad!(MemoryOrder.acq)(*releaseClosedPhase) == 0)
            Thread.yield();

        foreach (i; acceptedCount .. acceptedCount + closedCount)
        {
            immutable result = handle.send(&messages[i].node);
            if (result == ActorSendResult.closed)
                atomicFetchAdd!(MemoryOrder.rel)(g_inboxClosed, 1L);
            else
                atomicFetchAdd!(MemoryOrder.rel)(g_inboxUnexpected, 1L);
        }
    }
}

void testActorWave()
{
    enum actorCount = 64;
    enum tableActors = 7;
    enum consumerCount = 4;
    auto farm = AntFarm.create(2, 8, consumerCount,
        0, 0, 1, 4096);
    scope (exit) farm.destroy();

    ActorAllocCounts counts;
    auto allocator = ActorAllocator(&counts,
        &actorTestAllocate, &actorTestDeallocate);
    auto actors = ActorRuntime.create(farm, actorCount, allocator);
    check(actors !is null, "wave actor runtime allocation");

    ulong[actorCount] values;
    ulong[actorCount] observed;
    ActorWaveShared sharedState = ActorWaveShared(
        values.ptr, observed.ptr, actorCount);
    ActorOwner!ActorWaveState[actorCount] owners;
    ActorHandle!ActorWaveState[actorCount] handles;
    foreach (i; 0 .. actorCount)
    {
        auto initial = ActorWaveState(&sharedState, i, 0, 0);
        owners[i] = actors.createActor!(ActorWaveState, actorWaveDormant)(
            initial);
        check(owners[i].valid, "wave actor creation");
        handles[i] = owners[i].handle;
    }
    atomicStore!(MemoryOrder.raw)(g_waveAutonomousCalls, 0L);

    shared int stop;
    auto deadline = MonoTime.currTime + 30.seconds;
    ActorConsumerJob[consumerCount] consumerJobs;
    Thread[consumerCount] consumers;
    foreach (i; 0 .. consumerCount)
    {
        consumerJobs[i] = new ActorConsumerJob(farm, &stop, deadline);
        consumers[i] = new Thread(&consumerJobs[i].run);
        consumers[i].start();
    }

    auto token = farm.registerProducer(Tier.small);
    check(token.valid, "wave producer registration");
    ActorWave wave;
    shared long waveCompletions;

    // Membership outlives an individual table callback. Even after this
    // actor has returned to idle, it cannot be admitted a second time while
    // its aggregate wave remains open.
    wave.begin(farm);
    check(wave.publish!actorWaveProduce(handles[0 .. 1], token, avgCostForChunk(8)) == 1,
        "single actor wave table publication");
    while (wave.handle.progress != 1)
    {
        if (MonoTime.currTime >= deadline)
            fatal("open actor wave table completion timeout");
        Thread.yield();
    }
    check(handles[0].wake() == ActorWakeResult.waveOwned,
        "autonomous wake rejected while actor belongs to open wave");
    ActorInboxNode waveSendProbe;
    waveSendProbe.initialize();
    check(handles[0].send(&waveSendProbe) == ActorSendResult.waveOwned
            && waveSendProbe.available,
        "inbox send rejected without taking node from open wave");
    check(owners[0].requestRetire() == ActorRetireResult.waveOwned,
        "retirement rejected while actor belongs to open wave");
    check(wave.publish!actorWaveProduce(handles[0 .. 1], token, avgCostForChunk(8)) == 0
            && wave.handle.failed,
        "completed table retains aggregate wave membership");
    auto overlapRejected = wave.seal();
    while (!overlapRejected.finished) Thread.yield();
    check(overlapRejected.failed && overlapRejected.length == 1,
        "overlap rejection preserves prior table completion");

    wave.begin(farm, ActorWaveCompletionHook(
        cast(void*) &waveCompletions, &actorWaveCompletion));
    size_t offset;
    ulong firstTableCount;
    while (offset < actorCount)
    {
        immutable candidatePast = offset + tableActors < actorCount
            ? offset + tableActors : actorCount;
        immutable written = wave.publish!actorWaveProduce(
            handles[offset .. candidatePast], token, avgCostForChunk(8));
        if (written == 0)
        {
            check(!wave.handle.failed, "wave publication backpressure only");
            if (MonoTime.currTime >= deadline)
                fatal("actor wave publication timeout");
            Thread.yield();
            continue;
        }
        offset += written;
        ++firstTableCount;
        check(!wave.handle.finished,
            "open wave cannot finish at transient Wprogress equality");
    }
    check(firstTableCount > 1, "actor wave spans multiple Farm tables");
    auto first = wave.seal();
    while (!first.finished)
    {
        if (MonoTime.currTime >= deadline)
            fatal("first actor wave completion timeout");
        Thread.yield();
    }
    check(!first.failed, "first actor wave completes cleanly");
    while (atomicLoad!(MemoryOrder.acq)(waveCompletions) != 1)
    {
        if (MonoTime.currTime >= deadline)
            fatal("actor wave completion hook timeout");
        Thread.yield();
    }
    check(first.progress == first.length
            && first.length == firstTableCount,
        "wave aggregates exact physical table count");
    foreach (i; 0 .. actorCount)
        check(values[i] == cast(ulong) i * 3UL + 11UL,
            "first wave publishes actor writes");

    // Reusing the stable descriptor creates a new observation generation.
    // The second phase is published only after acquiring first.finished and
    // therefore may read every entity result produced by the first phase.
    wave.begin(farm);
    check(!first.valid, "reused actor wave invalidates old handle");
    offset = 0;
    while (offset < actorCount)
    {
        immutable candidatePast = offset + tableActors < actorCount
            ? offset + tableActors : actorCount;
        immutable written = wave.publish!actorWaveObserve(
            handles[offset .. candidatePast], token, avgCostForChunk(8));
        if (written == 0)
        {
            check(!wave.handle.failed,
                "dependent wave publication backpressure only");
            if (MonoTime.currTime >= deadline)
                fatal("dependent actor wave publication timeout");
            Thread.yield();
            continue;
        }
        offset += written;
    }
    auto second = wave.seal();
    while (!second.finished)
    {
        if (MonoTime.currTime >= deadline)
            fatal("dependent actor wave completion timeout");
        Thread.yield();
    }
    check(!second.failed, "dependent actor wave completes cleanly");
    foreach (i; 0 .. actorCount)
    {
        immutable neighbor = (i + 1) % actorCount;
        check(observed[i] == cast(ulong) neighbor * 3UL + 11UL,
            "dependent wave observes predecessor state");
    }

    // Reservation makes duplicate membership a structural failure before a
    // table becomes visible, and cancellation restores the actor to idle.
    wave.begin(farm);
    ActorHandle!ActorWaveState[2] duplicate;
    duplicate[0] = handles[0];
    duplicate[1] = handles[0];
    check(wave.publish!actorWaveProduce(duplicate[], token, avgCostForChunk(8)) == 0,
        "duplicate actor rejected from wave");
    auto rejected = wave.seal();
    check(rejected.finished && rejected.failed
            && rejected.length == 0 && rejected.progress == 0,
        "rejected empty wave finishes with failure");

    atomicStore!(MemoryOrder.rel)(stop, 1);
    foreach (thread; consumers) thread.join();
    farm.unregisterProducer(token);
    check(atomicLoad!(MemoryOrder.acq)(g_waveAutonomousCalls) == 0,
        "wave dispatch does not enter autonomous actor handler");

    foreach (ref owner; owners)
    {
        check(owner.requestRetire() == ActorRetireResult.requested
                && owner.retired,
            "wave actor retires from restored idle state");
        check(owner.reclaim() == ActorReclaimResult.reclaimed,
            "wave actor reclamation");
    }
    check(actors.live == 0 && actors.ready == 0,
        "wave actor runtime drained");
    actors.destroy();
    check(counts.allocations == counts.deallocations,
        "wave actor allocator pairing");

    printf("testActorWave OK\n"); fflush(stdout);
}

void testRuntimeQuiescent()
{
    auto farm = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
    scope (exit) farm.destroy();
    auto actors = ActorRuntime.create(farm, 1);
    check(actors !is null, "quiescent runtime allocation");
    check(actors.quiescent, "empty runtime is quiescent");

    auto owner = actors.createActor!(ActorCounterState, actorCounter)(
        ActorCounterState(0, 3));
    check(owner.valid, "quiescent actor creation");
    check(!actors.quiescent, "a live actor is not quiescent");
    check(owner.handle.wake() == ActorWakeResult.queued, "quiescent actor wake");
    check(actors.ready == 1 && !actors.quiescent, "a queued actor is not quiescent");

    ConsumerView view;
    check(view.subscribe(farm) >= 0, "quiescent consumer subscribe");
    auto token = farm.registerProducer(Tier.small);
    check(token.valid, "quiescent producer registration");
    auto deadline = MonoTime.currTime + 30.seconds;
    while (!owner.retired)
    {
        actors.flush(token);
        while (view.consumeNext()) {}
        if (MonoTime.currTime >= deadline)
            fatal("quiescent actor retirement timeout");
    }
    check(!actors.quiescent, "a retired, unreclaimed actor is still live");
    view.unsubscribe();
    farm.unregisterProducer(token);
    check(owner.reclaim() == ActorReclaimResult.reclaimed, "quiescent actor reclaim");
    check(actors.quiescent, "reclaimed runtime with joined consumers is quiescent");
    actors.destroy();
    printf("testRuntimeQuiescent OK\n"); fflush(stdout);
}

void testActorPayload()
{
    enum consumerCount = 4;
    enum target = 500;
    auto farm = AntFarm.create(2, 8, consumerCount,
        0, 0, 1, 4096);
    scope (exit) farm.destroy();

    ActorAllocCounts counts;
    auto allocator = ActorAllocator(&counts,
        &actorTestAllocate, &actorTestDeallocate);
    auto actors = ActorRuntime.create(farm, 1, allocator);
    check(actors !is null, "actor runtime allocation");

    atomicStore!(MemoryOrder.raw)(g_actorEntries, 0L);
    atomicStore!(MemoryOrder.raw)(g_actorConcurrent, 0L);
    atomicStore!(MemoryOrder.raw)(g_actorCalls, 0L);
    auto owner = actors.createActor!(ActorCounterState, actorCounter)(
        ActorCounterState(0, target));
    check(owner.valid, "actor creation");
    auto exhausted = actors.createActor!(ActorCounterState, actorCounter)(
        ActorCounterState(0, 1));
    check(!exhausted.valid, "actor capacity exhaustion is explicit");
    auto oldHandle = owner.handle;
    immutable warmAllocations = counts.allocations;
    check(oldHandle.wake() == ActorWakeResult.queued,
        "first actor wake queues");

    shared int stop;
    auto deadline = MonoTime.currTime + 30.seconds;
    ActorConsumerJob[consumerCount] consumerJobs;
    Thread[consumerCount] consumers;
    foreach (i; 0 .. consumerCount)
    {
        consumerJobs[i] = new ActorConsumerJob(farm, &stop, deadline);
        consumers[i] = new Thread(&consumerJobs[i].run);
        consumers[i].start();
    }

    auto token = farm.registerProducer(Tier.small);
    check(token.valid, "actor producer registration");
    GC.disable();
    while (!owner.retired)
    {
        actors.flush(token, 32, avgCostForChunk(8));
        // Exercise coalescing while the actor is already queued or running.
        immutable wakeResult = oldHandle.wake();
        check(wakeResult == ActorWakeResult.coalesced
                || wakeResult == ActorWakeResult.closed,
            "actor repeated wake coalesces");
        if (MonoTime.currTime >= deadline)
            fatal("actor retirement timeout");
        Thread.yield();
    }
    GC.enable();
    atomicStore!(MemoryOrder.rel)(stop, 1);
    foreach (thread; consumers) thread.join();
    farm.unregisterProducer(token);

    check(atomicLoad!(MemoryOrder.acq)(g_actorEntries) == 0,
        "actor entry counter drained");
    check(atomicLoad!(MemoryOrder.acq)(g_actorConcurrent) == 0,
        "one exclusive actor borrow at a time");
    check(atomicLoad!(MemoryOrder.acq)(g_actorCalls) == target,
        "actor external state mutated exactly once per activation");
    check(counts.allocations == warmAllocations,
        "actor warm path performs no allocator calls");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "actor explicit reclamation");
    check(oldHandle.wake() == ActorWakeResult.staleHandle,
        "reclaimed actor handle is stale");

    // Reuse the stable slot and prove the old generation cannot affect it.
    auto replacement = actors.createActor!(ActorCounterState, actorCounter)(
        ActorCounterState(0, 1));
    check(replacement.valid, "actor slot reuse");
    auto replacementHandle = replacement.handle;
    check(replacementHandle.generation != oldHandle.generation,
        "actor generation advances on reuse");
    check(oldHandle.wake() == ActorWakeResult.staleHandle,
        "old actor generation stays stale after reuse");

    ConsumerView replacementView;
    check(replacementView.subscribe(farm) >= 0,
        "replacement actor consumer subscribe");
    token = farm.registerProducer(Tier.small);
    check(replacementHandle.wake() == ActorWakeResult.queued,
        "replacement actor wake");
    while (!replacement.retired)
    {
        actors.flush(token);
        while (replacementView.consumeNext()) {}
    }
    replacementView.unsubscribe();
    farm.unregisterProducer(token);
    check(replacement.reclaim() == ActorReclaimResult.reclaimed,
        "replacement actor reclamation");

    // Retirement of a scheduled actor closes it without entering user code.
    auto closed = actors.createActor!(ActorCounterState, actorCounter)(
        ActorCounterState(0, 10));
    auto closedHandle = closed.handle;
    immutable callsBeforeClose = atomicLoad!(MemoryOrder.acq)(g_actorCalls);
    check(closedHandle.wake() == ActorWakeResult.queued,
        "scheduled actor before close");
    check(closed.requestRetire() == ActorRetireResult.requested,
        "scheduled actor retirement requested");
    ConsumerView closedView;
    check(closedView.subscribe(farm) >= 0,
        "closed actor consumer subscribe");
    token = farm.registerProducer(Tier.small);
    while (!closed.retired)
    {
        actors.flush(token);
        while (closedView.consumeNext()) {}
    }
    closedView.unsubscribe();
    farm.unregisterProducer(token);
    check(atomicLoad!(MemoryOrder.acq)(g_actorCalls) == callsBeforeClose,
        "closed scheduled actor does not enter user code");
    check(closed.reclaim() == ActorReclaimResult.reclaimed,
        "closed actor reclamation");

    // An idle actor retires synchronously because no activation owns it.
    auto idle = actors.createActor!(ActorCounterState, actorCounter)(
        ActorCounterState(0, 1));
    check(idle.requestRetire() == ActorRetireResult.requested
            && idle.retired,
        "idle actor retirement");
    check(idle.reclaim() == ActorReclaimResult.reclaimed,
        "idle actor reclamation");
    check(actors.live == 0 && actors.ready == 0,
        "actor runtime drained");
    actors.destroy();
    check(counts.allocations == counts.deallocations,
        "actor allocator pairing");

    printf("testActorPayload OK\n"); fflush(stdout);
}

void testActorErasedAdapter()
{
    auto farm = AntFarm.create(2, 4, 1, 0, 0, 1, 256);
    scope (exit) farm.destroy();

    ActorAllocCounts counts;
    auto allocator = ActorAllocator(&counts,
        &actorTestAllocate, &actorTestDeallocate);
    auto actors = ActorRuntime.create(farm, 1, allocator);
    check(actors !is null, "erased actor runtime allocation");
    auto adapter = actors.erasedAdapter;
    check(adapter.valid, "erased actor adapter validity");

    ActorErasedAdapter emptyAdapter;
    ErasedActorResult result;
    auto initial = ErasedActorState(&result, 3);
    check(!emptyAdapter.createActor(&initial, initial.sizeof,
            initial.alignof, &erasedActor).valid,
        "empty erased adapter rejects creation");
    check(!adapter.createActor(&initial, initial.sizeof, 3,
            &erasedActor).valid,
        "erased adapter rejects non-power-of-two alignment");
    check(!adapter.createActor(null, initial.sizeof, initial.alignof,
            &erasedActor).valid,
        "erased adapter rejects null initial state");

    auto owner = adapter.createActor(&initial, initial.sizeof,
        initial.alignof, &erasedActor);
    check(owner.valid, "erased actor creation");
    auto handle = owner.handle;
    immutable warmAllocations = counts.allocations;

    ActorInboxNode message;
    message.initialize(null, 0x1234_5678UL);
    immutable sent = handle.send(&message);
    check(sent == ActorSendResult.queued
            || sent == ActorSendResult.coalesced,
        "erased actor inbox send");

    ConsumerView view;
    check(view.subscribe(farm) >= 0, "erased actor consumer subscribe");
    auto token = farm.registerProducer(Tier.small);
    check(token.valid, "erased actor producer registration");
    auto deadline = MonoTime.currTime + 30.seconds;
    while (!owner.retired)
    {
        actors.flush(token);
        while (view.consumeNext()) {}
        if (MonoTime.currTime >= deadline)
            fatal("erased actor retirement timeout");
    }
    view.unsubscribe();
    farm.unregisterProducer(token);

    check(result.activations == initial.target && result.messages == 1
            && result.sum == message.tag,
        "erased actor dispatch and inbox state");
    check(result.observedSize == ErasedActorState.sizeof
            && result.observedAlignment == ErasedActorState.alignof,
        "erased borrow preserves state metadata");
    check(message.available, "erased actor completes inbox node");
    check(counts.allocations == warmAllocations,
        "erased actor warm path performs no allocator calls");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "erased actor reclamation");
    check(handle.wake() == ActorWakeResult.staleHandle,
        "erased actor handle becomes stale");

    // A typed module can hand its unique owner to a resident registry without
    // retaining T in that registry's layout.
    auto typed = actors.createActor!(ActorCounterState, actorCounter)(
        ActorCounterState(0, 1));
    check(typed.valid, "typed actor before owner erasure");
    auto typedHandle = typed.handle;
    ActorErasedHandle erasedHandle = typedHandle.erased;
    auto erasedOwner = typed.intoErased();
    check(!typed.valid && erasedOwner.valid
            && erasedHandle.generation == erasedOwner.generation,
        "typed owner transfers to erased registry form");
    check(erasedOwner.requestRetire() == ActorRetireResult.requested
            && erasedOwner.retired,
        "erased owner retires typed idle actor");
    check(erasedOwner.reclaim() == ActorReclaimResult.reclaimed,
        "erased owner reclaims typed actor");
    check(erasedHandle.wake() == ActorWakeResult.staleHandle,
        "erased typed handle becomes stale");

    check(actors.live == 0 && actors.ready == 0,
        "erased actor runtime drained");
    actors.destroy();
    check(counts.allocations == counts.deallocations,
        "erased actor allocator pairing");

    printf("testActorErasedAdapter OK\n"); fflush(stdout);
}

void testActorInbox()
{
    enum consumerCount = 4;
    enum producerCount = 4;
    enum acceptedPerProducer = 256;
    enum closedPerProducer = 128;
    enum messagesPerProducer = acceptedPerProducer + closedPerProducer;
    enum messageCount = producerCount * messagesPerProducer;

    auto farm = AntFarm.create(2, 8, consumerCount,
        0, 0, 1, 4096);
    scope (exit) farm.destroy();

    ActorAllocCounts counts;
    auto allocator = ActorAllocator(&counts,
        &actorTestAllocate, &actorTestDeallocate);
    auto actors = ActorRuntime.create(farm, 1, allocator);
    check(actors !is null, "inbox actor runtime allocation");
    auto owner = actors.createActor!(ActorInboxState, inboxActor)(
        ActorInboxState.init);
    check(owner.valid, "inbox actor creation");
    auto handle = owner.handle;
    immutable warmAllocations = counts.allocations;

    auto messages = cast(ActorInboxMessage*) malloc(
        messageCount * ActorInboxMessage.sizeof);
    check(messages !is null, "inbox message allocation");
    scope (exit) free(messages);
    memset(messages, 0, messageCount * ActorInboxMessage.sizeof);
    ulong expectedSum;
    foreach (producer; 0 .. producerCount)
    {
        foreach (i; 0 .. messagesPerProducer)
        {
            immutable index = producer * messagesPerProducer + i;
            messages[index].value = index + 1;
            messages[index].node.initialize(&messages[index], index);
            if (i < acceptedPerProducer)
                expectedSum += messages[index].value;
        }
    }

    atomicStore!(MemoryOrder.raw)(g_inboxEntries, 0L);
    atomicStore!(MemoryOrder.raw)(g_inboxConcurrent, 0L);
    atomicStore!(MemoryOrder.raw)(g_inboxActivations, 0L);
    atomicStore!(MemoryOrder.raw)(g_inboxConsumed, 0L);
    atomicStore!(MemoryOrder.raw)(g_inboxSum, 0UL);
    atomicStore!(MemoryOrder.raw)(g_inboxAccepted, 0L);
    atomicStore!(MemoryOrder.raw)(g_inboxClosed, 0L);
    atomicStore!(MemoryOrder.raw)(g_inboxUnexpected, 0L);

    ActorInboxMessage busyProbe;
    busyProbe.value = messageCount + 1;
    busyProbe.node.initialize(&busyProbe, messageCount);
    immutable probeResult = handle.send(&busyProbe.node);
    check(probeResult == ActorSendResult.queued
            || probeResult == ActorSendResult.coalesced,
        "first inbox node submission accepted");
    atomicFetchAdd!(MemoryOrder.rel)(g_inboxAccepted, 1L);
    expectedSum += busyProbe.value;
    check(handle.send(&busyProbe.node) == ActorSendResult.nodeBusy,
        "owned inbox node cannot be submitted twice");

    shared int stopConsumers;
    shared int releaseClosedPhase;
    shared long producersReady;
    auto deadline = MonoTime.currTime + 30.seconds;
    ActorConsumerJob[consumerCount] consumerJobs;
    Thread[consumerCount] consumers;
    foreach (i; 0 .. consumerCount)
    {
        consumerJobs[i] = new ActorConsumerJob(
            farm, &stopConsumers, deadline);
        consumers[i] = new Thread(&consumerJobs[i].run);
    }
    ActorInboxProducerJob[producerCount] producerJobs;
    Thread[producerCount] producers;
    foreach (i; 0 .. producerCount)
    {
        producerJobs[i] = new ActorInboxProducerJob(handle,
            messages + i * messagesPerProducer,
            acceptedPerProducer, closedPerProducer,
            &producersReady, &releaseClosedPhase);
        producers[i] = new Thread(&producerJobs[i].run);
    }

    auto token = farm.registerProducer(Tier.small);
    check(token.valid, "inbox producer registration");
    foreach (thread; consumers) thread.start();
    foreach (thread; producers) thread.start();

    GC.disable();
    while (atomicLoad!(MemoryOrder.acq)(producersReady) != producerCount)
    {
        actors.flush(token, 32, avgCostForChunk(8));
        if (MonoTime.currTime >= deadline)
            fatal("actor inbox producer timeout");
        Thread.yield();
    }

    check(owner.requestRetire() == ActorRetireResult.requested,
        "inbox actor retirement closes admission");
    atomicStore!(MemoryOrder.rel)(releaseClosedPhase, 1);
    while (!owner.retired)
    {
        actors.flush(token, 32, avgCostForChunk(8));
        if (MonoTime.currTime >= deadline)
            fatal("actor inbox retirement timeout");
        Thread.yield();
    }
    GC.enable();

    foreach (thread; producers) thread.join();
    atomicStore!(MemoryOrder.rel)(stopConsumers, 1);
    foreach (thread; consumers) thread.join();
    farm.unregisterProducer(token);

    immutable acceptedTotal = producerCount * acceptedPerProducer + 1;
    immutable closedTotal = producerCount * closedPerProducer;
    check(atomicLoad!(MemoryOrder.acq)(g_inboxUnexpected) == 0,
        "inbox sends have deterministic outcomes");
    check(atomicLoad!(MemoryOrder.acq)(g_inboxAccepted) == acceptedTotal,
        "all open-generation sends accepted");
    check(atomicLoad!(MemoryOrder.acq)(g_inboxClosed) == closedTotal,
        "all post-close sends rejected");
    check(atomicLoad!(MemoryOrder.acq)(g_inboxConsumed) == acceptedTotal,
        "all accepted interactions consumed exactly once");
    check(atomicLoad!(MemoryOrder.acq)(g_inboxSum) == expectedSum,
        "inbox payload contents published to actor");
    check(atomicLoad!(MemoryOrder.acq)(g_inboxEntries) == 0
            && atomicLoad!(MemoryOrder.acq)(g_inboxConcurrent) == 0,
        "inbox actor retains exclusive callback ownership");
    check(atomicLoad!(MemoryOrder.acq)(g_inboxActivations) > 1,
        "bounded inbox drain republishes activations");
    foreach (i; 0 .. messageCount)
        check(messages[i].node.available,
            "accepted and rejected inbox nodes returned to caller");
    check(busyProbe.node.available,
        "busy-probe inbox node returned to caller");
    check(handle.send(&messages[0].node) == ActorSendResult.closed,
        "retired generation rejects an available node");
    check(counts.allocations == warmAllocations,
        "inbox warm path performs no actor allocator calls");
    check(owner.reclaim() == ActorReclaimResult.reclaimed,
        "inbox actor explicit reclamation");
    check(handle.send(&messages[0].node) == ActorSendResult.staleHandle,
        "reclaimed inbox handle is stale");

    // Leave one accepted interaction queued while retirement closes the
    // generation. With no consumer active, RETIRED must wait for that node.
    auto drainOwner = actors.createActor!(ActorInboxState, inboxActor)(
        ActorInboxState.init);
    check(drainOwner.valid, "inbox actor slot reuse");
    auto drainHandle = drainOwner.handle;
    ActorInboxMessage retirementProbe;
    retirementProbe.value = 1;
    retirementProbe.node.initialize(&retirementProbe);
    immutable drainSend = drainHandle.send(&retirementProbe.node);
    check(drainSend == ActorSendResult.queued
            || drainSend == ActorSendResult.coalesced,
        "pre-close inbox interaction accepted");
    check(drainOwner.requestRetire() == ActorRetireResult.requested
            && !drainOwner.retired,
        "retirement waits for accepted inbox interaction");
    check(drainHandle.send(&messages[0].node) == ActorSendResult.closed,
        "closing reused generation rejects new interaction");

    ConsumerView drainView;
    check(drainView.subscribe(farm) >= 0,
        "closing inbox actor consumer subscribe");
    token = farm.registerProducer(Tier.small);
    check(token.valid, "closing inbox producer registration");
    while (!drainOwner.retired)
    {
        actors.flush(token);
        while (drainView.consumeNext()) {}
        if (MonoTime.currTime >= deadline)
            fatal("closing inbox drain timeout");
    }
    drainView.unsubscribe();
    farm.unregisterProducer(token);
    check(retirementProbe.node.available,
        "accepted interaction completed before retirement");
    check(drainOwner.reclaim() == ActorReclaimResult.reclaimed,
        "closing inbox actor reclamation");
    check(actors.live == 0 && actors.ready == 0,
        "inbox actor runtime drained");
    actors.destroy();
    check(counts.allocations == counts.deallocations,
        "inbox actor allocator pairing");

    printf("testActorInbox OK\n"); fflush(stdout);
}

void runActorSmokeTests()
{
    testActorWave();
    testRuntimeQuiescent();
    testActorPayload();
    testActorErasedAdapter();
    testActorInbox();
}

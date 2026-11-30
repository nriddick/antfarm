/++
 + Sustained multi-actor contention, bounded ready-queue drain/backlog, and
 + free-slot allocation failure / cross-thread reuse tests for antfarm.actors.
 +/
module contention_test;

import actors_common;
import antfarm;
import antfarm.actors;
import core.atomic;
import core.memory : GC;
import core.stdc.stdio : fflush, printf, stdout;
import core.stdc.stdlib : free, malloc;
import core.stdc.string : memset;
import core.sync.barrier : Barrier;
import core.thread : Thread;
import core.time : MonoTime;

// -------------------------------------------------------------------------
// Multi-actor, multi-producer sustained contention and generation churn
// -------------------------------------------------------------------------

private enum size_t stressActorCount = 8;
private enum size_t stressProducerCount = 6;
private enum size_t stressMessagesPerActor = 96;
version (TSan)
    private enum size_t stressRounds = 4;
else
    private enum size_t stressRounds = 32;
private enum size_t stressMessageCount = stressActorCount
    * stressProducerCount * stressMessagesPerActor;

private struct StressResult
{
    ulong consumed;
    ulong sum;
    ulong bad;
    ulong activations;
}

private struct StressState
{
    size_t actorId;
    ulong[stressProducerCount] nextSequence;
    ulong consumed;
    ulong sum;
    ulong bad;
    ulong activations;
    StressResult* output;
}

private struct StressMessage
{
    ActorInboxNode node;
    ulong actorId;
    ulong producerId;
    ulong sequence;
    ulong value;
    ulong inverse;
}

private size_t stressIndex(size_t producer, size_t actor, size_t sequence)
    pure nothrow @nogc @safe
{
    return (producer * stressActorCount + actor)
        * stressMessagesPerActor + sequence;
}

private ulong stressValue(size_t round, size_t actor, size_t producer,
        size_t sequence) pure nothrow @nogc @safe
{
    ulong value = cast(ulong) round * 0x9e37_79b9_7f4a_7c15UL;
    value ^= cast(ulong) actor * 0xd1b5_4a32_d192_ed03UL;
    value ^= cast(ulong) producer * 0x94d0_49bb_1331_11ebUL;
    value ^= cast(ulong) sequence * 0xbf58_476d_1ce4_e5b9UL;
    return value;
}

private void stressActor(scope ref ActorBorrow!StressState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    ++actor.value.activations;
    immutable limit = 1 + (actor.value.actorId * 5) % 23;
    foreach (_; 0 .. limit)
    {
        auto node = context.popInbox();
        if (node is null) break;
        auto message = cast(StressMessage*) node.payload;
        bool good = message !is null
            && message.actorId == actor.value.actorId
            && message.producerId < stressProducerCount
            && message.inverse == ~message.value
            && node.tag == message.value;
        if (good)
        {
            immutable producer = cast(size_t) message.producerId;
            if (message.sequence != actor.value.nextSequence[producer])
                good = false;
            else
                ++actor.value.nextSequence[producer];
        }
        if (!good) ++actor.value.bad;
        ++actor.value.consumed;
        actor.value.sum += message.value;
        node.complete();
    }
    actor.value.output.consumed = actor.value.consumed;
    actor.value.output.sum = actor.value.sum;
    actor.value.output.bad = actor.value.bad;
    actor.value.output.activations = actor.value.activations;
}

private __gshared shared(size_t) g_stressCommand;
private __gshared shared(size_t) g_stressDone;
private __gshared shared(long) g_stressUnexpected;

private class StressProducer
{
    size_t id;
    ActorHandle!StressState* handles;
    StressMessage* messages;

    this(size_t producerId, ActorHandle!StressState* actorHandles,
            StressMessage* storage)
    {
        id = producerId;
        handles = actorHandles;
        messages = storage;
    }

    void run()
    {
        foreach (round; 1 .. stressRounds + 1)
        {
            while (atomicLoad!(MemoryOrder.acq)(g_stressCommand) < round) {}
            immutable step = 1 + 2 * ((id + round) % 4);
            immutable offset = (id * 3 + round) % stressActorCount;
            foreach (sequence; 0 .. stressMessagesPerActor)
            {
                foreach (j; 0 .. stressActorCount)
                {
                    immutable actor = (offset + step * j)
                        % stressActorCount;
                    auto message = &messages[stressIndex(
                        id, actor, sequence)];
                    if (!accepted(handles[actor].send(&message.node)))
                        atomicFetchAdd!(MemoryOrder.rel)(
                            g_stressUnexpected, 1L);
                }
            }
            atomicFetchAdd!(MemoryOrder.rel)(g_stressDone, 1UL);
        }
    }
}

void testSustainedContention()
{
    enum consumerCount = 6;
    auto farm = AntFarm.create(4, 8, consumerCount, 0, 0, 1, 8192);
    check(farm !is null, "stress Farm allocation");
    scope (exit) farm.destroy();
    CountedAllocator counts;
    auto runtime = ActorRuntime.create(farm, stressActorCount,
        countedPolicy(counts));
    check(runtime !is null, "stress actor runtime allocation");

    auto messages = cast(StressMessage*) malloc(
        stressMessageCount * StressMessage.sizeof);
    check(messages !is null, "stress message allocation");
    scope (exit) free(messages);
    memset(messages, 0, stressMessageCount * StressMessage.sizeof);

    ActorOwner!StressState[stressActorCount] owners;
    ActorHandle!StressState[stressActorCount] handles;
    StressResult[stressActorCount] results;
    ulong[stressActorCount] expectedSums;

    shared int stopConsumers;
    BackgroundConsumer[consumerCount] consumerJobs;
    Thread[consumerCount] consumerThreads;
    foreach (i; 0 .. consumerCount)
    {
        consumerJobs[i] = new BackgroundConsumer(farm, &stopConsumers);
        consumerThreads[i] = new Thread(&consumerJobs[i].run);
        consumerThreads[i].start();
    }

    StressProducer[stressProducerCount] producerJobs;
    Thread[stressProducerCount] producerThreads;
    foreach (i; 0 .. stressProducerCount)
    {
        producerJobs[i] = new StressProducer(i, handles.ptr, messages);
        producerThreads[i] = new Thread(&producerJobs[i].run);
        producerThreads[i].start();
    }

    auto token = farm.registerProducer(Tier.small);
    check(token.valid, "stress producer registration");
    atomicStore!(MemoryOrder.raw)(g_stressCommand, 0UL);
    atomicStore!(MemoryOrder.raw)(g_stressDone, 0UL);
    atomicStore!(MemoryOrder.raw)(g_stressUnexpected, 0L);

    GC.disable();
    foreach (round; 1 .. stressRounds + 1)
    {
        results[] = StressResult.init;
        expectedSums[] = 0;
        foreach (actor; 0 .. stressActorCount)
        {
            StressState initial;
            initial.actorId = actor;
            initial.output = &results[actor];
            owners[actor] = runtime.createActor!(StressState, stressActor)(
                initial);
            check(owners[actor].valid, "stress actor creation");
            handles[actor] = owners[actor].handle;
        }
        immutable warmAllocations = counts.allocations;

        foreach (producer; 0 .. stressProducerCount)
        {
            foreach (actor; 0 .. stressActorCount)
            {
                foreach (sequence; 0 .. stressMessagesPerActor)
                {
                    auto message = &messages[stressIndex(
                        producer, actor, sequence)];
                    message.actorId = actor;
                    message.producerId = producer;
                    message.sequence = sequence;
                    message.value = stressValue(
                        round, actor, producer, sequence);
                    message.inverse = ~message.value;
                    message.node.initialize(message, message.value);
                    expectedSums[actor] += message.value;
                }
            }
        }

        atomicStore!(MemoryOrder.rel)(g_stressCommand, round);
        auto deadline = testDeadline(30);
        immutable targetDone = round * stressProducerCount;
        while (atomicLoad!(MemoryOrder.acq)(g_stressDone) != targetDone)
        {
            runtime.flush(token, 64, avgCostForChunk(8));
            if (MonoTime.currTime >= deadline)
                check(false, "stress producer timeout");
            Thread.yield();
        }
        foreach (actor; 0 .. stressActorCount)
            check(owners[actor].requestRetire()
                    == ActorRetireResult.requested,
                "stress actor retirement request");

        bool allRetired;
        while (!allRetired)
        {
            runtime.flush(token, 64, avgCostForChunk(8));
            allRetired = true;
            foreach (actor; 0 .. stressActorCount)
                allRetired = allRetired && owners[actor].retired;
            if (MonoTime.currTime >= deadline)
                check(false, "stress retirement timeout");
            Thread.yield();
        }

        foreach (actor; 0 .. stressActorCount)
        {
            check(results[actor].consumed
                    == stressProducerCount * stressMessagesPerActor,
                "stress actor exact consumption");
            check(results[actor].sum == expectedSums[actor],
                "stress actor payload publication checksum");
            check(results[actor].bad == 0,
                "stress actor FIFO and payload integrity");
            check(results[actor].activations != 0,
                "stress actor activated");
        }
        check(atomicLoad!(MemoryOrder.acq)(g_stressUnexpected) == 0,
            "stress sends accepted while admission open");
        check(counts.allocations == warmAllocations,
            "stress warm path has no actor allocations");
        foreach (i; 0 .. stressMessageCount)
            check(messages[i].node.available,
                "stress node returned before generation reuse");
        foreach (actor; 0 .. stressActorCount)
            check(owners[actor].reclaim() == ActorReclaimResult.reclaimed,
                "stress actor reclaim");
        check(runtime.live == 0, "stress generation fully reclaimed");
    }
    GC.enable();

    foreach (thread; producerThreads) thread.join();
    atomicStore!(MemoryOrder.rel)(stopConsumers, 1);
    foreach (thread; consumerThreads) thread.join();
    farm.unregisterProducer(token);
    check(runtime.ready == 0 && runtime.live == 0,
        "stress runtime drained");
    runtime.destroy();
    check(counts.allocations == counts.deallocations,
        "stress actor allocator balance");
    printf("actor sustained contention: %llu rounds, %llu messages OK\n",
        cast(ulong) stressRounds,
        cast(ulong) stressRounds * stressMessageCount);
    fflush(stdout);
}

// -------------------------------------------------------------------------
// Bounded ready snapshots, concurrent drainers, and Farm backpressure
// -------------------------------------------------------------------------

private struct ReadyState
{
    ulong remaining;
    ulong* calls;
}

private void readyActor(scope ref ActorBorrow!ReadyState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    ++*actor.value.calls;
    if (--actor.value.remaining == 0)
        context.retire();
    else
        context.republish();
}

private class ReadyFlusher
{
    AntFarm* farm;
    ActorRuntime* runtime;
    shared int* stop;
    size_t batch;
    size_t published;

    void run()
    {
        auto token = farm.registerProducer(Tier.small);
        check(token.valid, "ready flusher producer registration");
        scope (exit) farm.unregisterProducer(token);
        do
        {
            published += runtime.flush(token, batch, avgCostForChunk(32));
            if (stop is null) break;
            Thread.yield();
        }
        while (atomicLoad!(MemoryOrder.acq)(*stop) == 0);
    }
}

private extern (C) void readyPadding(const(ulong)* bodyPtr, size_t bodyWords)
    nothrow @nogc @system
{
    return;
}

void testReadyDrainHandoff()
{
    auto rig = new ActorRig(3, 1, 2);
    scope (exit) rig.close();
    ActorOwner!ReadyState[3] owners;
    ulong[3] calls;
    foreach (i; 0 .. owners.length)
        owners[i] = rig.createActor!(ReadyState, readyActor)(
            ReadyState(1, &calls[i]), "ready handoff actor creation");

    foreach (i; 0 .. 2)
        check(owners[i].handle.wake() == ActorWakeResult.queued,
            "ready handoff wake");
    armBlockingHook(ActorTestPoint.readyDetached);
    auto flusher = new ReadyFlusher;
    flusher.farm = rig.farm;
    flusher.runtime = rig.runtime;
    flusher.batch = 1;
    auto thread = new Thread(&flusher.run);
    thread.start();
    waitFlag(g_hookArrived, testDeadline(),
        "ready flusher did not pause after detach");
    check(rig.runtime.ready == 2, "detached backlog remains counted");
    check(rig.runtime.flush(rig.token, 1, avgCostForChunk(32)) == 0,
        "contended ready drain does not wait");
    check(owners[2].handle.wake() == ActorWakeResult.queued,
        "producer publishes while ready drain is held");
    check(rig.runtime.ready == 3, "concurrent wake counted with detached backlog");
    releaseHook();
    thread.join();
    disarmHook();
    check(flusher.published == 1 && rig.runtime.ready == 2,
        "bounded snapshot leaves carry");
    check(rig.runtime.flush(rig.token, 0, avgCostForChunk(32)) == 0
            && rig.runtime.ready == 2,
        "zero maximum preserves carry");
    // The next holder must see both the prior thread's carry and the newer
    // head, and fill one snapshot across that boundary.
    check(rig.runtime.flush(rig.token, 2, avgCostForChunk(32)) == 2
            && rig.runtime.ready == 0,
        "ready carry transfers between threads and joins new head");
    auto deadline = testDeadline();
    foreach (ref owner; owners)
    {
        rig.waitUntil(() => owner.retired, deadline,
            "ready handoff consumption timeout", 1, DEFAULT_AVG_COST, false, true);
        check(owner.reclaim() == ActorReclaimResult.reclaimed,
            "ready handoff reclaim");
    }
    foreach (n; calls) check(n == 1, "ready handoff exact callback count");
}

void testReadyBacklog()
{
    enum actorCount = 1024;
    enum flusherCount = 4;
    enum repetitions = 7;
    auto farm = AntFarm.create(2, 4, 2, 0, 0, flusherCount + 1, 512);
    check(farm !is null, "ready backlog Farm allocation");
    scope (exit) farm.destroy();
    CountedAllocator counts;
    auto runtime = ActorRuntime.create(farm, actorCount, countedPolicy(counts));
    check(runtime !is null, "ready backlog runtime allocation");
    ActorOwner!ReadyState[actorCount] owners;
    ulong[actorCount] calls;
    foreach (i; 0 .. actorCount)
    {
        owners[i] = runtime.createActor!(ReadyState, readyActor)(
            ReadyState(repetitions, &calls[i]));
        check(owners[i].valid, "ready backlog actor creation");
        check(owners[i].handle.wake() == ActorWakeResult.queued,
            "ready backlog wake");
    }
    immutable warmAllocations = counts.allocations;
    auto token = farm.registerProducer(Tier.small);
    check(token.valid, "ready backlog producer registration");
    ConsumerView view;
    check(view.subscribe(farm) >= 0, "ready backlog subscribe");
    check(runtime.flush(token, 0, avgCostForChunk(32)) == 0
            && runtime.ready == actorCount,
        "zero maximum preserves head");

    // Withhold consumers until the Farm is full. A deliberately oversized
    // request exercises snapshot clamping and partial table acceptance.
    size_t published = runtime.flush(token, size_t.max, avgCostForChunk(32));
    check(published > 0 && published < 256
            && runtime.ready == actorCount - published,
        "partial table acceptance returns unwritten actors");
    auto deadline = testDeadline(30);
    Callback paddingHeader = &readyPadding;
    ulong[400] paddingBody;
    PayloadEntry[1] padding = [PayloadEntry(paddingHeader, paddingBody[])];
    while (farm.write(padding[], token, avgCostForChunk(32)) != 0)
        check(MonoTime.currTime < deadline, "ready backlog padding timeout");
    while (true)
    {
        immutable before = runtime.ready;
        immutable n = runtime.flush(token, size_t.max, avgCostForChunk(32));
        check(n <= 256 && runtime.ready == before - n,
            "partial flush preserves exact ready count");
        published += n;
        if (n == 0) break;
        check(MonoTime.currTime < deadline, "ready backlog fill timeout");
    }
    check(published > 0 && published < actorCount,
        "ready backlog reaches backpressure");
    foreach (_; 0 .. 3)
    {
        immutable before = runtime.ready;
        check(runtime.flush(token, 1, avgCostForChunk(32)) == 0
                && runtime.ready == before,
            "backpressured snapshot is requeued without loss");
    }

    shared int stop;
    ReadyFlusher[flusherCount] jobs;
    Thread[flusherCount] threads;
    foreach (i; 0 .. flusherCount)
    {
        jobs[i] = new ReadyFlusher;
        jobs[i].farm = farm;
        jobs[i].runtime = runtime;
        jobs[i].stop = &stop;
        jobs[i].batch = i == 0 ? 1 : 256 / i;
        threads[i] = new Thread(&jobs[i].run);
    }
    auto consumer = new BackgroundConsumer(farm, &stop);
    auto consumerThread = new Thread(&consumer.run);
    GC.disable();
    foreach (thread; threads) thread.start();
    consumerThread.start();
    foreach (ref owner; owners)
    {
        while (!owner.retired)
        {
            if (!view.consumeNext()) Thread.yield();
            check(MonoTime.currTime < deadline,
                "concurrent ready backlog drain timeout");
        }
    }
    atomicStore!(MemoryOrder.rel)(stop, 1);
    foreach (thread; threads) thread.join();
    consumerThread.join();
    GC.enable();
    foreach (job; jobs) published += job.published;
    check(published == actorCount * repetitions,
        "concurrent flush exact publication count");
    foreach (n; calls)
        check(n == repetitions, "concurrent ready exact callback count");
    check(runtime.ready == 0 && runtime.staleActivations == 0,
        "concurrent ready backlog drained without duplicate activations");
    check(counts.allocations == warmAllocations,
        "bounded ready path allocates nothing");
    foreach (ref owner; owners)
        check(owner.reclaim() == ActorReclaimResult.reclaimed,
            "ready backlog reclaim");
    view.unsubscribe();
    farm.unregisterProducer(token);
    runtime.destroy();
    check(counts.allocations == counts.deallocations,
        "ready backlog allocator balance");
    printf("actor ready handoff, backlog, and concurrent flushers OK\n");
    fflush(stdout);
}

// -------------------------------------------------------------------------
// Free-slot allocation failure and concurrent cross-thread reuse
// -------------------------------------------------------------------------

private struct SlotState { ulong marker; }

private void slotActor(scope ref ActorBorrow!SlotState,
        scope ref ActorContext) nothrow @nogc @system {}

private struct FailingSlotAllocator
{
    CountedAllocator counts;
    bool failNext;
}

private void* failingSlotAllocate(void* context, size_t bytes, size_t alignment)
    nothrow @nogc @system
{
    auto state = cast(FailingSlotAllocator*) context;
    if (state.failNext)
    {
        state.failNext = false;
        return null;
    }
    return countedAllocate(&state.counts, bytes, alignment);
}

private void failingSlotDeallocate(void* context, void* memory,
        size_t bytes, size_t alignment) nothrow @nogc @system
{
    auto state = cast(FailingSlotAllocator*) context;
    countedDeallocate(&state.counts, memory, bytes, alignment);
}

void testSlotAllocationFailure()
{
    FailingSlotAllocator state;
    auto rig = new ActorRig(4, 1, 1, false, false,
        ActorAllocator(&state, &failingSlotAllocate, &failingSlotDeallocate),
        "free-slot rig creation");
    ActorOwner!SlotState[4] owners;
    ActorHandle!SlotState[4] stale;
    foreach (_; 0 .. 8)
    {
        foreach (i; 0 .. owners.length)
        {
            // Repeated failure must return its reserved slot every time.
            foreach (attempt; 0 .. 3)
            {
                state.failNext = true;
                auto failed = rig.runtime.createActor!(SlotState, slotActor)(
                    SlotState.init);
                check(!failed.valid && rig.runtime.live == i,
                    "failed state allocation returns slot without a live actor");
            }
            owners[i] = rig.createActor!(SlotState, slotActor)(
                SlotState(i), "free-slot allocation recovers after failure");
        }
        auto extra = rig.runtime.createActor!(SlotState, slotActor)(
            SlotState.init);
        check(!extra.valid, "free-slot exhaustion is exact");
        foreach (handle; stale)
            check(handle.wake() == ActorWakeResult.staleHandle,
                "failed allocations and reuse preserve stale generations");
        foreach (i, ref owner; owners)
        {
            stale[i] = owner.handle;
            check(owner.requestRetire() == ActorRetireResult.requested,
                "free-slot actor retires");
            check(owner.reclaim() == ActorReclaimResult.reclaimed,
                "free-slot actor reclaimed");
        }
        check(rig.runtime.live == 0, "free-slot generation drained");
    }
    rig.close();
    check(state.counts.allocations == state.counts.deallocations,
        "free-slot failure allocator balance");
}

private class SlotReuseJob
{
    enum batch = 16;
    ActorRuntime* runtime;
    Barrier barrier;
    SlotReuseJob next;
    ActorOwner!SlotState[batch] owners;
    ActorHandle!SlotState[batch] stale;

    void run()
    {
        foreach (round; 0 .. 64)
        {
            foreach (ref owner; owners)
            {
                owner = runtime.createActor!(SlotState, slotActor)(
                    SlotState(round));
                check(owner.valid, "concurrent free-slot allocation");
            }
            barrier.wait();
            auto extra = runtime.createActor!(SlotState, slotActor)(
                SlotState.init);
            check(!extra.valid, "concurrent free-slot capacity exhaustion");
            foreach (handle; stale)
                check(handle.wake() == ActorWakeResult.staleHandle,
                    "concurrent free-slot stale handle after reuse");
            // Every owner moves to the next thread through the barrier.
            barrier.wait();
            foreach (i, ref owner; next.owners)
            {
                stale[i] = owner.handle;
                check(owner.requestRetire() == ActorRetireResult.requested,
                    "foreign-thread slot retirement");
                check(owner.reclaim() == ActorReclaimResult.reclaimed,
                    "foreign-thread slot reclaim");
            }
            barrier.wait();
            check(runtime.live == 0, "all concurrent slots returned");
            barrier.wait();
        }
    }
}

void testConcurrentSlotReuse()
{
    enum workers = 8;
    auto rig = new ActorRig(workers * SlotReuseJob.batch, 1, 1, false, false);
    auto barrier = new Barrier(workers);
    SlotReuseJob[workers] jobs;
    Thread[workers] threads;
    foreach (ref job; jobs)
    {
        job = new SlotReuseJob;
        job.runtime = rig.runtime;
        job.barrier = barrier;
    }
    foreach (i, job; jobs)
    {
        job.next = jobs[(i + 1) % workers];
        threads[i] = new Thread(&job.run);
    }
    foreach (thread; threads) thread.start();
    foreach (thread; threads) thread.join();
    rig.close(true, "concurrent free-slot runtime drained");
    printf("actor free-slot failure and concurrent cross-thread reuse OK\n");
    fflush(stdout);
}

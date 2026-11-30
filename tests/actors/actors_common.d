/++
 + Shared test harness, allocators, synchronization hooks, and reusable actor
 + probes for the Ant Farm actor torture suite.
 +/
module actors_common;

import antfarm;
import antfarm.actors;
public import antfarm.actors : accepted;
import antfarm.allocation : allocateAligned64, freeAligned64;
import core.atomic;
import core.stdc.stdio : fflush, fprintf, stderr;
import core.stdc.stdlib : abort;
import core.stdc.string : memset;
import core.thread : Thread;
import core.time : MonoTime, seconds;

version (AntfarmActorTestHooks) {}
else static assert(false,
    "actors_torture requires AntfarmActorTestHooks");

void check(bool condition, const(char)* message)
{
    if (condition) return;
    fprintf(stderr, "FAIL: %s\n", message);
    fflush(stderr);
    abort();
}

MonoTime testDeadline(long secs = 15) { return MonoTime.currTime + secs.seconds; }

void waitFlag(ref shared int flag, MonoTime deadline, const(char)* failure)
{
    while (atomicLoad!(MemoryOrder.acq)(flag) == 0)
    {
        if (MonoTime.currTime >= deadline) check(false, failure);
        Thread.yield();
    }
}

// -------------------------------------------------------------------------
// Counted and quarantined allocators
// -------------------------------------------------------------------------

struct CountedAllocator { size_t allocations; size_t deallocations; }

void* countedAllocate(void* context, size_t bytes, size_t alignment)
    nothrow @nogc @system
{
    if (alignment > 64) return null;
    auto counts = cast(CountedAllocator*) context;
    ++counts.allocations;
    return allocateAligned64(bytes);
}

void countedDeallocate(void* context, void* memory, size_t, size_t)
    nothrow @nogc @system
{
    auto counts = cast(CountedAllocator*) context;
    ++counts.deallocations;
    freeAligned64(memory);
}

ActorAllocator countedPolicy(ref CountedAllocator counts) nothrow @nogc @system
{
    return ActorAllocator(&counts, &countedAllocate, &countedDeallocate);
}

// Keep released storage mapped and poisoned until the paused wave returns.
// A trailing access after dropping membership is then deterministic, without
// relying on the system allocator to reuse or unmap the freed slot array.
struct Quarantine
{
    void*[8] pointers;
    size_t[8] sizes;
    size_t count;

    ActorAllocator policy() nothrow @nogc @system
    {
        return ActorAllocator(&this, &quarantineAllocate, &quarantineFree);
    }
}

void* quarantineAllocate(void*, size_t bytes, size_t alignment)
    nothrow @nogc @system
{
    return alignment <= 64 ? allocateAligned64(bytes) : null;
}

void quarantineFree(void* context, void* memory, size_t bytes, size_t)
    nothrow @nogc @system
{
    auto q = cast(Quarantine*) context;
    if (q.count >= q.pointers.length) abort();
    q.pointers[q.count] = memory;
    q.sizes[q.count++] = bytes;
    memset(memory, 0xDD, bytes);
}

// -------------------------------------------------------------------------
// Shared deterministic test-hook state and helpers
// -------------------------------------------------------------------------

__gshared shared(int) g_hookTarget;
__gshared shared(int) g_hookArrived;
__gshared shared(int) g_hookRelease;
__gshared ActorInboxNode* g_hookNode;
__gshared shared(int) g_waveReserveArrived;
__gshared shared(int) g_waveReserveRelease;
__gshared shared(int) g_retirementIdleArrived;
__gshared shared(int) g_retirementIdleRelease;

void blockingActorHook(ActorTestPoint point, ActorInboxNode* node)
    nothrow @nogc @system
{
    if (node != g_hookNode
            || cast(int) point != atomicLoad!(MemoryOrder.acq)(g_hookTarget))
        return;
    atomicStore!(MemoryOrder.rel)(g_hookArrived, 1);
    while (atomicLoad!(MemoryOrder.acq)(g_hookRelease) == 0) {}
}

void waveReserveHook(ActorTestPoint point, ActorInboxNode*)
    nothrow @nogc @system
{
    if (point != ActorTestPoint.waveLifecycleReserved) return;
    atomicStore!(MemoryOrder.rel)(g_waveReserveArrived, 1);
    while (atomicLoad!(MemoryOrder.acq)(g_waveReserveRelease) == 0) {}
}

void retirementJoinHook(ActorTestPoint point, ActorInboxNode* node)
    nothrow @nogc @system
{
    if (point == ActorTestPoint.retirementIdleObserved)
    {
        atomicStore!(MemoryOrder.rel)(g_retirementIdleArrived, 1);
        while (atomicLoad!(MemoryOrder.acq)(g_retirementIdleRelease) == 0) {}
    }
    else blockingActorHook(point, node);
}

void armBlockingHook(ActorTestPoint point, ActorInboxNode* node = null,
        ActorTestHook hook = &blockingActorHook)
{
    g_hookNode = node;
    atomicStore!(MemoryOrder.rel)(g_hookTarget, cast(int) point);
    atomicStore!(MemoryOrder.rel)(g_hookArrived, 0);
    atomicStore!(MemoryOrder.rel)(g_hookRelease, 0);
    setActorTestHook(hook);
}

void armRetirementJoinHook(ActorTestPoint point, ActorInboxNode* node)
{
    atomicStore!(MemoryOrder.rel)(g_retirementIdleArrived, 0);
    atomicStore!(MemoryOrder.rel)(g_retirementIdleRelease, 0);
    armBlockingHook(point, node, &retirementJoinHook);
}

void armWaveReserveOnly()
{
    atomicStore!(MemoryOrder.rel)(g_waveReserveArrived, 0);
    atomicStore!(MemoryOrder.rel)(g_waveReserveRelease, 0);
    setActorTestHook(&waveReserveHook);
}

void releaseHook() { atomicStore!(MemoryOrder.rel)(g_hookRelease, 1); }

void disarmHook()
{
    setActorTestHook(null);
    g_hookNode = null;
}

// -------------------------------------------------------------------------
// Generalized single-Farm actor rig, sender, consumer, and wave publisher
// -------------------------------------------------------------------------

final class ActorRig
{
    AntFarm* farm;
    ActorRuntime* runtime;
    Token token;
    ConsumerView view;
    bool hasToken;
    bool hasView;

    this(size_t capacity = 1, uint consumers = 1, uint producers = 1,
            bool withToken = true, bool withView = true,
            ActorAllocator allocator = ActorAllocator.init,
            const(char)* label = "actor rig allocation")
    {
        farm = AntFarm.create(2, 4, consumers, 0, 0, producers, 256);
        check(farm !is null, label);
        runtime = allocator.valid
            ? ActorRuntime.create(farm, capacity, allocator)
            : ActorRuntime.create(farm, capacity);
        check(runtime !is null, label);
        if (withToken)
        {
            token = farm.registerProducer(Tier.small);
            check(token.valid, label);
            hasToken = true;
        }
        if (withView)
        {
            check(view.subscribe(farm) >= 0, label);
            hasView = true;
        }
    }

    ActorOwner!State createActor(State, alias handler)(State initial,
            const(char)* label = "actor allocation")
    {
        auto owner = runtime.createActor!(State, handler)(initial);
        check(owner.valid, label);
        return owner;
    }

    void flushAndConsume(size_t batch = 8, uint avgCost = DEFAULT_AVG_COST)
    {
        if (hasToken) runtime.flush(token, batch, avgCost);
        if (hasView) while (view.consumeNext()) {}
    }

    void waitUntil(scope bool delegate() ready, MonoTime deadline,
            const(char)* failure, size_t batch = 8,
            uint avgCost = DEFAULT_AVG_COST, bool doFlush = true,
            bool doConsume = true)
    {
        while (!ready())
        {
            if (doFlush && hasToken) runtime.flush(token, batch, avgCost);
            if (doConsume && hasView) while (view.consumeNext()) {}
            if (MonoTime.currTime >= deadline) check(false, failure);
            Thread.yield();
        }
    }

    void drainRetired(Owner)(ref Owner owner, MonoTime deadline,
            const(char)* failure = "actor retirement drain timeout",
            size_t batch = 8, uint avgCost = DEFAULT_AVG_COST)
    {
        waitUntil(() => owner.retired, deadline, failure, batch, avgCost);
    }

    void destroyRuntime(bool assertDrained = false,
            const(char)* drainedMsg = "actor rig runtime drained")
    {
        if (runtime is null) return;
        if (assertDrained)
            check(runtime.live == 0 && runtime.ready == 0, drainedMsg);
        runtime.destroy();
        runtime = null;
    }

    void close(bool assertDrained = false,
            const(char)* drainedMsg = "actor rig runtime drained")
    {
        if (hasView) { view.unsubscribe(); hasView = false; }
        if (hasToken) { farm.unregisterProducer(token); hasToken = false; }
        destroyRuntime(assertDrained, drainedMsg);
        if (farm !is null) { farm.destroy(); farm = null; }
    }
}

final class NodeSender(State)
{
    ActorHandle!State handle;
    ActorInboxNode* node;
    shared int done;
    ActorSendResult result;

    this(ActorHandle!State initialHandle, ActorInboxNode* initialNode)
    {
        handle = initialHandle;
        node = initialNode;
    }

    void run()
    {
        result = handle.send(node);
        atomicStore!(MemoryOrder.rel)(done, 1);
    }
}

struct PausedSender(State)
{
    NodeSender!State sender;
    Thread thread;

    void start(ActorHandle!State handle, ActorInboxNode* node,
            MonoTime deadline, const(char)* failure)
    {
        sender = new NodeSender!State(handle, node);
        thread = new Thread(&sender.run);
        thread.start();
        waitFlag(g_hookArrived, deadline, failure);
    }

    ActorSendResult resume(bool clearHook = true)
    {
        releaseHook();
        thread.join();
        if (clearHook) disarmHook();
        return sender.result;
    }
}

final class BackgroundConsumer
{
    AntFarm* farm;
    shared int* stop;

    this(AntFarm* actorFarm, shared int* stopFlag)
    {
        farm = actorFarm;
        stop = stopFlag;
    }

    void run()
    {
        ConsumerView view;
        if (view.subscribe(farm) < 0)
            check(false, "background consumer subscribe");
        while (atomicLoad!(MemoryOrder.acq)(*stop) == 0)
            if (!view.consumeNext()) Thread.yield();
        while (view.consumeNext()) {}
        view.unsubscribe();
    }
}

final class WavePublisher(State, alias op)
{
    AntFarm* farm;
    ActorHandle!State[2] members;
    size_t memberCount;
    ActorWave wave;
    size_t written;
    ActorWaveHandle completion;
    shared int published;
    shared int sealRequested;
    shared int done;
    Thread thread;

    this(AntFarm* initialFarm, ActorHandle!State first)
    {
        farm = initialFarm;
        members[0] = first;
        memberCount = 1;
    }

    this(AntFarm* initialFarm, ActorHandle!State first,
            ActorHandle!State second)
    {
        farm = initialFarm;
        members[0] = first;
        members[1] = second;
        memberCount = 2;
    }

    void start()
    {
        thread = new Thread(&run);
        thread.start();
    }

    void sealAndJoin(MonoTime deadline, const(char)* failure = null)
    {
        atomicStore!(MemoryOrder.rel)(sealRequested, 1);
        if (failure !is null) waitFlag(done, deadline, failure);
        thread.join();
    }

    void run()
    {
        auto token = farm.registerProducer(Tier.small);
        check(token.valid, "wave publisher token");
        wave.begin(farm);
        written = cast(size_t) wave.publish!op(
            members[0 .. memberCount], token, avgCostForChunk(32));
        atomicStore!(MemoryOrder.rel)(published, 1);
        while (atomicLoad!(MemoryOrder.acq)(sealRequested) == 0)
            Thread.yield();
        completion = wave.seal();
        farm.unregisterProducer(token);
        atomicStore!(MemoryOrder.rel)(done, 1);
    }
}

// -------------------------------------------------------------------------
// Shared boundary actor and payload (interleavings + unload fence)
// -------------------------------------------------------------------------

struct BoundaryResult
{
    ulong activations;
    ulong consumed;
    ulong sum;
    ulong bad;
}

struct BoundaryState { BoundaryResult* output; }

struct BoundaryMessage
{
    ActorInboxNode node;
    ulong a;
    ulong b;
    ulong c;
    ulong d;
}

void boundaryActor(scope ref ActorBorrow!BoundaryState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    auto output = actor.value.output;
    ++output.activations;
    while (auto node = context.popInbox())
    {
        auto message = cast(BoundaryMessage*) node.payload;
        if (message is null
                || message.a != 0x0123_4567_89ab_cdefUL
                || message.b != ~message.a
                || message.c != 0xfedc_ba98_7654_3210UL
                || message.d != message.a + message.c
                || node.tag != 0xa55a_a55a_a55a_a55aUL)
            ++output.bad;
        ++output.consumed;
        output.sum += message.a ^ message.c;
        node.complete();
    }
}

void initializeBoundaryMessage(ref BoundaryMessage message) nothrow @nogc @system
{
    message.a = 0x0123_4567_89ab_cdefUL;
    message.b = ~message.a;
    message.c = 0xfedc_ba98_7654_3210UL;
    message.d = message.a + message.c;
    message.node.initialize(&message, 0xa55a_a55a_a55a_a55aUL);
}

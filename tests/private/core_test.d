module core_test;

import private_common;
import antfarm.actors;
import antfarm;
import antfarm.allocation : allocateAligned64, freeAligned64;
import core.atomic;
import core.thread : Thread;
import core.time : MonoTime, seconds;
import std.exception : enforce;
import std.stdio : writeln;

struct State { ulong* output; ulong iterations, n; }

PrivateRootDisposition repeat(scope ref PrivateBorrow!State b, scope ref PrivateContext)
    nothrow @nogc @system
{
    check(*b.value.output == b.value.n);
    ++b.value.n;
    *b.value.output = b.value.n;
    return b.value.n == b.value.iterations ? PrivateRootDisposition.finish : PrivateRootDisposition.again;
}

alias Park = PrivateRootPark!(State, repeat);
static assert(!__traits(compiles, PrivateDisposition));
static assert(__traits(compiles, (Park* p) pure nothrow @nogc @safe { return p.live + p.capacity; }));
static assert(!__traits(compiles, (Park p) { auto copy = p; }));
static assert(!__traits(compiles, (PrivateBorrow!State b) { return b.state_; }));
static assert(!__traits(compiles, (Park* p) { return p.entries_; }));
static assert(!__traits(compiles, (PrivateContext c) { auto copy = c; }));
static assert(!__traits(compiles, (PrivateBorrow!State b) { auto copy = b; }));

// Reject copying immutable pointees into mutable state through const(T).
struct ConstInitState { int* data; }
PrivateRootDisposition constInitStep(scope ref PrivateBorrow!ConstInitState b, scope ref PrivateContext)
    nothrow @nogc @system
{
    ++*b.value.data;
    return PrivateRootDisposition.finish;
}
alias ConstInitPark = PrivateRootPark!(ConstInitState, constInitStep);
immutable int constInitNumber = 7;
immutable(ConstInitState) constInitImmutable = {data: &constInitNumber};
ConstInitState constInitMutable;
static assert(!__traits(compiles, (ConstInitPark* p) { p.spawn(constInitImmutable); }));
static assert(__traits(compiles, (ConstInitPark* p) { p.spawn(constInitMutable); }));
static assert(!__traits(compiles,
    (PrivateChildPark!ConstInitState* p, ref PrivateContext c) { p.spawn(c, constInitImmutable); }));
static assert(__traits(compiles,
    (PrivateChildPark!ConstInitState* p, ref PrivateContext c) { p.spawn(c, constInitMutable); }));

void fifoProgress()
{
    auto rig = InlineRig.open();
    scope(exit) rig.close();
    auto park = Park.create(rig.farm, 2);
    ulong[2] output;
    foreach (i; 0 .. 2) check((park.spawn(State(&output[i], 2, 0))) == PrivateSpawnResult.spawned);
    foreach (_; 0 .. 2)
    {
        park.pump(rig.token, 1);
        rig.consumeAll();
    }
    check(output[0] == 1 && output[1] == 1);
    rig.drain(park, 1, "fifoProgress drain");
    park.destroy();
}

void roots(PrivateRootReclamation reclamation = PrivateRootReclamation.emitter)
    (uint consumers, size_t count, size_t iterations, size_t batch)
{
    Counts counts;
    auto rig = WorkerRig.open(consumers, 2, 8, 0, 0, 1, 8192);
    scope(exit) rig.close();
    auto park = PrivateRootPark!(State, repeat, reclamation).create(rig.farm, count, batch, policy(counts));
    check(park !is null);
    auto output = new ulong[count];
    version (TSan) enum rounds = 2;
    else enum rounds = 8;
    foreach (round; 0 .. rounds)
    {
        output[] = 0;
        foreach (i; 0 .. count) check((park.spawn(State(&output[i], iterations, 0))) == PrivateSpawnResult.spawned);
        check(park.spawn(State.init) == PrivateSpawnResult.capacityFull);
        rig.drain(park, batch, "root progress timeout");
        foreach (x; output) check(x == iterations);
    }
    park.destroy();
    check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
}

struct Leaf { ulong* output; ulong generation; shared uint* gate; }
void leafStep(scope ref PrivateBorrow!Leaf b, scope ref PrivateContext)
    nothrow @nogc @system
{
    while (atomicLoad!(MemoryOrder.raw)(*b.value.gate) == 0) pause();
    // Unshared data: wave completion must supply the happens-before edge.
    check(*b.value.output == b.value.generation);
    foreach (_; 0 .. 100) pause();
    *b.value.output = ++b.value.generation;
}

struct Node { PrivateChildPark!Leaf* leaves; ulong* results; ulong generation; shared uint* gate; }
void nodeStep(scope ref PrivateBorrow!Node b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    if (b.value.leaves is null)
    {
        b.value.leaves = ctx.createChildren!Leaf(4);
        check(b.value.leaves !is null);
        check(b.value.leaves.finished(ctx));
        check(b.value.leaves.start!leafStep(ctx) == PrivateStartResult.empty);
        foreach (i; 0 .. 4) check((b.value.leaves.spawn(ctx, Leaf(&b.value.results[i], 0, b.value.gate))) == PrivateSpawnResult.spawned);
        check(b.value.leaves.spawn(ctx, Leaf.init) == PrivateSpawnResult.capacityFull);
    }
    foreach (i; 0 .. 4) check(b.value.results[i] == b.value.generation);
    ++b.value.generation;
    atomicStore!(MemoryOrder.raw)(*b.value.gate, 0u);
    check((b.value.leaves.start!leafStep(ctx)) == PrivateStartResult.started);
    check(b.value.leaves.start!leafStep(ctx) == PrivateStartResult.waveActive); // no overlapping lease
    check(b.value.leaves.spawn(ctx, Leaf.init) == PrivateSpawnResult.waveActive);
    atomicStore!(MemoryOrder.raw)(*b.value.gate, 1u);
}

void nodeRetire(scope ref PrivateBorrow!Node b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    check(b.value.generation == 3);
    foreach (i; 0 .. 4) check(b.value.results[i] == 3);
    check(ctx.createChildren!Leaf(1) is null);
    check(b.value.leaves.start!leafStep(ctx) == PrivateStartResult.retiring);
    check(b.value.leaves.spawn(ctx, Leaf.init) == PrivateSpawnResult.retiring);
}

struct Parent { PrivateChildPark!Node* nodes; ulong* results; uint phase; shared uint* gates; }
PrivateRootDisposition parentStep(scope ref PrivateBorrow!Parent b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    if (b.value.nodes is null)
    {
        b.value.nodes = ctx.createChildren!Node(17);
        check(b.value.nodes !is null);
        foreach (i; 0 .. 17)
            check((b.value.nodes.spawn(ctx, Node(null, b.value.results + i * 4, 0, b.value.gates + i))) == PrivateSpawnResult.spawned);
    }
    if (!b.value.nodes.finished(ctx)) return PrivateRootDisposition.again;
    foreach (i; 0 .. 68) check(b.value.results[i] == (b.value.phase < 3 ? b.value.phase : 3));
    if (b.value.phase == 4) return PrivateRootDisposition.finish;
    check((b.value.phase == 3 ? b.value.nodes.startFinal!nodeRetire(ctx)
        : b.value.nodes.start!nodeStep(ctx)) == PrivateStartResult.started);
    ++b.value.phase;
    return PrivateRootDisposition.again;
}

void trees(uint consumers = 6)
{
    Counts counts;
    auto farm = AntFarm.create(2, 8, 6, 0, 0, 1, 8192);
    scope(exit) farm.destroy();
    auto park = PrivateRootPark!(Parent, parentStep).create(farm, 48, defaultPrivateBatchLimit, policy(counts));
    check(park !is null);
    auto token = farm.registerProducer(Tier.small);
    scope(exit) farm.unregisterProducer(token);
    auto workers = new Workers(farm, consumers);
    ConsumerView view;
    if (!consumers) check(view.subscribe(farm) >= 0);
    scope(exit) { workers.join(); if (!consumers) view.unsubscribe(); }
    version (AntfarmWriteAuditHooks)
    {
        if (!consumers) { fastView = &view; writeAuditHook = &consumeBeforeReturn; }
    }
    scope(exit) { version (AntfarmWriteAuditHooks) { writeAuditHook = null; fastView = null; } }
    auto output = new ulong[48 * 68];
    auto gates = new shared(uint)[48 * 17];
    version (TSan) enum rounds = 3;
    else enum rounds = 12;
    foreach (round; 0 .. rounds)
    {
        output[] = 0;
        foreach (i; 0 .. 48) check((park.spawn(Parent(null, output.ptr + i * 68, 0, gates.ptr + i * 17))) == PrivateSpawnResult.spawned);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            park.pump(token, 13);
            if (!consumers) while (view.consumeNext()) {}
            enforce(MonoTime.currTime < deadline, "nested tree progress timeout");
        }
        foreach (x; output) check(x == 3);
    }
    park.destroy();
    check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
}

version (AntfarmWriteAuditHooks)
{
    void earlyCompletion()
    {
        auto rig = InlineRig.open();
        scope(exit) rig.close();
        auto park = PrivateRootPark!(State, repeat, PrivateRootReclamation.consumer).create(rig.farm, 300);
        fastView = &rig.view;
        writeAuditHook = &consumeBeforeReturn;
        scope(exit) { writeAuditHook = null; fastView = null; }
        ulong[300] results;
        foreach (i; 0 .. 300) check((park.spawn(State(&results[i], 1, 0))) == PrivateSpawnResult.spawned);
        while (park.live) park.pump(rig.token);
        foreach (n; results) check(n == 1);
        park.destroy();
        check(earlyTables > 0);
    }
}

void failures()
{
    auto farm = AntFarm.create();
    scope(exit) farm.destroy();
    foreach (budget; 0 .. 4)
    {
        Counts counts;
        atomicStore(counts.budget, cast(long) budget);
        check(Park.create(farm, 4, defaultPrivateBatchLimit, policy(counts)) is null);
        check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
    }
    Counts counts;
    auto park = Park.create(farm, 4, defaultPrivateBatchLimit, policy(counts));
    check(park !is null);
    check(park.capacity == 4);
    park.collectCompleted();
    park.poll();
    atomicStore(counts.budget, 0L);
    check(park.spawn(State.init) == PrivateSpawnResult.allocationFailed);
    check(park.live == 0);
    park.destroy();
    check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
}

void backpressure()
{
    enum count = 20000;
    // At most ceil(count / 256) root tables can be in flight. A 256-root
    // uniform table costs 296 words (SPEC 2g), so a 1024-word quota splits
    // every fourth table and the bound stops admission short of `count`.
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 1024);
    scope(exit) rig.close();
    auto park = Park.create(rig.farm, count, 256);
    auto output = new ulong[count];
    foreach (i; 0 .. count) check((park.spawn(State(&output[i], 1, 0))) == PrivateSpawnResult.spawned);
    size_t submitted;
    bool partial;
    // Keep the subscriber parked until admission returns zero.
    while (submitted < count)
    {
        auto n = park.pump(rig.token);
        if (n == 0) break;
        partial |= n < 256;
        submitted += n;
    }
    check(submitted > 0 && submitted < count && partial);
    auto deadline = MonoTime.currTime + hangTimeout;
    while (park.live)
    {
        rig.consumeAll();
        park.pump(rig.token);
        enforce(MonoTime.currTime < deadline, "backpressure recovery timeout");
    }
    foreach (x; output) check(x == 1);
    park.destroy();
}

struct AdmissionOrderRoot { size_t* next; size_t index; }
PrivateRootDisposition admissionOrderStep(scope ref PrivateBorrow!AdmissionOrderRoot b,
    scope ref PrivateContext) nothrow @nogc @system
{
    check(*b.value.next == b.value.index);
    ++*b.value.next;
    return PrivateRootDisposition.finish;
}
extern(C) void admissionOrderFiller(const(ulong)*, size_t) nothrow @nogc @system {}

void rootAdmissionOrder(PrivateRootReclamation reclamation)(bool stalled, bool early)
{
    // One consumer makes callback order observable. Quota truncates full
    // batches; 21 roots also leave a suffix with no later ready entries.
    enum count = 21, limit = 8;
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 42);
    scope(exit) rig.close();
    auto park = PrivateRootPark!(AdmissionOrderRoot, admissionOrderStep, reclamation)
        .create(rig.farm, count, limit);
    check(park !is null);
    scope(exit) park.destroy();
    auto deadline = MonoTime.currTime + hangTimeout;
    size_t next;
    foreach (generation; 0 .. 3)
    {
        next = 0;
        foreach (i; 0 .. count)
            check(park.spawn(AdmissionOrderRoot(&next, i)) == PrivateSpawnResult.spawned);
        if (stalled)
        {
            // Hold the view at the frontier until the Farm refuses a write.
            // Repeated zero admissions must also leave the root FIFO intact.
            PayloadBody[8] emptyBodies;
            while (rig.farm.write(&admissionOrderFiller, emptyBodies[], 0UL, rig.token))
                enforce(MonoTime.currTime < deadline, "root FIFO prefill timeout");
            check(park.pump(rig.token) == 0);
            check(park.pump(rig.token) == 0);
            check(next == 0);
            rig.consumeAll();
        }
        version (AntfarmWriteAuditHooks)
        {
            if (early)
            {
                fastView = &rig.view;
                writeAuditHook = &consumeBeforeReturn;
            }
        }
        scope(exit)
        {
            version (AntfarmWriteAuditHooks)
            { writeAuditHook = null; fastView = null; }
        }
        auto first = park.pump(rig.token);
        check(first > 0 && first < limit);
        version (AntfarmWriteAuditHooks)
            if (early) check(next == first);
        while (park.live)
        {
            rig.consumeAll();
            park.pump(rig.token);
            enforce(MonoTime.currTime < deadline, "root FIFO recovery timeout");
        }
        check(next == count);
    }
}

void rootAdmissionOrderAll()
{
    foreach (stalled; [false, true])
        foreach (early; [false, true])
        {
            rootAdmissionOrder!(PrivateRootReclamation.emitter)(stalled, early);
            rootAdmissionOrder!(PrivateRootReclamation.consumer)(stalled, early);
        }
    writeln("PASS root FIFO across partial/zero admission, immediate completion and reuse");
}

void shardedCreators()
{
    Counts counts;
    auto farm = AntFarm.create(8, 8, 6, 0, 0, 4, 8192);
    scope(exit) farm.destroy();
    auto workers = new Workers(farm, 6);
    scope(exit) workers.join();
    Thread[] emitters;
    foreach (_; 0 .. 4)
    {
        auto thread = new Thread({
            auto park = Park.create(farm, 1024, defaultPrivateBatchLimit, policy(counts));
            check(park !is null);
            auto token = farm.registerProducer(Tier.small);
            check(token.valid);
            scope(exit) farm.unregisterProducer(token);
            auto output = new ulong[1024];
            version (TSan) enum rounds = 4;
            else enum rounds = 20;
            foreach (round; 0 .. rounds)
            {
                output[] = 0;
                foreach (i; 0 .. 1024) check((park.spawn(State(&output[i], 3, 0))) == PrivateSpawnResult.spawned);
                auto deadline = MonoTime.currTime + hangTimeout;
                while (park.live)
                {
                    park.pump(token);
                    enforce(MonoTime.currTime < deadline, "sharded creation timeout");
                }
                foreach (x; output) check(x == 3);
            }
            park.destroy();
        });
        emitters ~= thread;
        thread.start();
    }
    foreach (thread; emitters) thread.join();
    check(atomicLoad(counts.allocated) == atomicLoad(counts.freed));
}

struct JoinProbe { shared uint entered, done; ulong[2] values; }
struct JoinBodies
{
    JoinProbe* probe; size_t index; ulong[2] scratch;
    @property bool empty() const nothrow @nogc { return index == 2; }
    @property size_t length() const nothrow @nogc { return 2 - index; }
    @property JoinBodies save() nothrow @nogc { return this; }
    @property PayloadBody front() nothrow @nogc @system
    { scratch[0] = cast(ulong) probe; scratch[1] = index; return scratch[]; }
    void popFront() nothrow @nogc { ++index; }
}
extern(C) void joinWork(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    auto probe = cast(JoinProbe*) atomicLoad!(MemoryOrder.raw)(*cast(shared ulong*) body.ptr);
    auto index = atomicLoad!(MemoryOrder.raw)(*cast(shared ulong*) (body.ptr + 1));
    atomicFetchAdd!(MemoryOrder.raw)(probe.entered, 1u);
    while (atomicLoad!(MemoryOrder.raw)(probe.entered) != 2) pause();
    probe.values[index] = index + 1; // no test release after this write
    return;
}
extern(C) void joined(void* p) nothrow @nogc @system
{
    auto probe = cast(JoinProbe*) p;
    check(probe.values[0] == 1 && probe.values[1] == 2);
    atomicStore!(MemoryOrder.rel)(probe.done, 1u);
}
void sameShardJoin()
{
    // Both consumers must claim different 1-payload runs of the SAME shard.
    auto farm = AntFarm.create(2, 8, 2, 0, 0, 1, 8192, uint.max);
    scope(exit) farm.destroy();
    auto token = farm.registerProducer(Tier.small);
    scope(exit) farm.unregisterProducer(token);
    auto workers = new Workers(farm, 2);
    scope(exit) workers.join();
    foreach (_; 0 .. 30)
    {
        JoinProbe probe;
        TableCompletionHook hook = TableCompletionHook(&probe, &joined);
        Callback header = &joinWork;
        auto n = farm.write(header, JoinBodies(&probe), 2, token, MAX_AVG_COST, &hook);
        check(n == 2);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (atomicLoad!(MemoryOrder.acq)(probe.done) == 0)
            enforce(MonoTime.currTime < deadline, "join timeout");
    }
}

struct BatchChild { ulong* output; }
void batchChildOperation(scope ref PrivateBorrow!BatchChild b, scope ref PrivateContext)
    nothrow @nogc @system { ++*b.value.output; }
struct BatchParent
{
    PrivateChildPark!BatchChild* children;
    ulong* output;
    size_t count, limit;
    uint phase;
}
PrivateRootDisposition batchParentStep(scope ref PrivateBorrow!BatchParent b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    if (b.value.children is null)
    {
        b.value.children = ctx.createChildren!BatchChild(b.value.count, b.value.limit);
        check(b.value.children !is null);
        foreach (i; 0 .. b.value.count)
            check(b.value.children.spawn(ctx, BatchChild(b.value.output + i)) == PrivateSpawnResult.spawned);
    }
    if (!b.value.children.finished(ctx)) return PrivateRootDisposition.again;
    foreach (i; 0 .. b.value.count) check(b.value.output[i] == b.value.phase);
    if (b.value.phase == 3) return PrivateRootDisposition.finish;
    auto result = b.value.phase == 2 ? b.value.children.startFinal!batchChildOperation(ctx)
        : b.value.children.start!batchChildOperation(ctx);
    check(result == PrivateStartResult.started);
    ++b.value.phase;
    return PrivateRootDisposition.again;
}

// Private Batch is module-private, so Batch.sizeof is unreachable here.
// Authorized layout in antfarm/actors/private_actor.d (locked there by
// static assert(Batch.sizeof == 6 * size_t.sizeof)):
//   TableCompletionHook hook; // context + call, two pointers
//   Batch* next;
//   shared(Batch*)* returns;
//   size_t accepted;
//   Entry** entries;
enum privateBatchWords = 6;
static assert(TableCompletionHook.sizeof == 2 * size_t.sizeof);
static assert((void*).sizeof == size_t.sizeof);
enum descriptorOverflowCapacity = size_t.max / (privateBatchWords * size_t.sizeof) + 1;
static assert(descriptorOverflowCapacity > 1);
static assert(size_t.sizeof == 8); // 1UL<<32 must survive conversion to size_t

// One request above 1MiB fails closed, so a mutated full-limit allocation
// returns null instead of OOMing. bytesAllocated/bytesFreed balance sizes.
struct BoundedCounts
{
    shared long requests, bytesAllocated, bytesFreed;
    size_t maxRequest = 1 << 20;
}
void* boundedAllocate(void* ctx, size_t bytes, size_t alignment) nothrow @nogc @system
{
    auto c = cast(BoundedCounts*) ctx;
    atomicFetchAdd(c.requests, 1L);
    if (bytes > c.maxRequest || alignment > 64) return null;
    auto p = allocateAligned64(bytes);
    if (p is null) return null;
    atomicFetchAdd(c.bytesAllocated, cast(long) bytes);
    return p;
}
void boundedDeallocate(void* ctx, void* ptr, size_t bytes, size_t) nothrow @nogc @system
{
    if (ptr is null) return;
    atomicFetchAdd((cast(BoundedCounts*) ctx).bytesFreed, cast(long) bytes);
    freeAligned64(ptr);
}
ActorAllocator boundedPolicy(ref BoundedCounts c) nothrow @nogc @system
{ return ActorAllocator(&c, &boundedAllocate, &boundedDeallocate); }
void checkBoundedBalance(ref BoundedCounts counts, string label) nothrow @nogc @system
{
    check(atomicLoad(counts.bytesAllocated) == atomicLoad(counts.bytesFreed), label, 0);
}

void hugeConfiguredLimits()
{
    BoundedCounts counts;
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
    scope(exit) rig.close();

    // Smallest capacity whose limit-1 descriptor array overflows Batch.sizeof.
    auto overflowStarted = MonoTime.currTime;
    check(Park.create(rig.farm, descriptorOverflowCapacity, 1, boundedPolicy(counts)) is null,
        "descriptor array overflow", 0);
    check(MonoTime.currTime - overflowStarted < 2.seconds, "descriptor overflow prompt", 0);
    check(atomicLoad(counts.requests) == 0, "descriptor overflow before allocation", 0);
    checkBoundedBalance(counts, "descriptor overflow balance");

    static void exercise(size_t capacity, size_t configured, ref BoundedCounts counts,
        ref InlineRig rig, string label)
    {
        auto started = MonoTime.currTime;
        auto park = Park.create(rig.farm, capacity, configured, boundedPolicy(counts));
        check(park !is null, label, 0);
        check(MonoTime.currTime - started < 2.seconds, "huge configured limit prompt", 0);
        check(park.capacity == capacity);
        ulong[3] outputs;
        foreach (i; 0 .. capacity)
            check(park.spawn(State(&outputs[i], 1, 0)) == PrivateSpawnResult.spawned);
        // Configured limit may exceed capacity; validation accepts it and copies clamp.
        check(park.pump(rig.token, configured) == capacity, label, 0);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            rig.consumeAll();
            park.collectCompleted();
            if (park.live) park.pump(rig.token, configured);
            check(MonoTime.currTime < deadline, label, 0);
        }
        foreach (i; 0 .. capacity) check(outputs[i] == 1, label, 0);
        // Per-call limit 1 remains valid at the low end of 1..configured.
        foreach (i; 0 .. capacity)
        {
            outputs[i] = 0;
            check(park.spawn(State(&outputs[i], 1, 0)) == PrivateSpawnResult.spawned);
        }
        foreach (i; 0 .. capacity)
        {
            check(park.pump(rig.token, 1) == 1, label, 0);
            rig.consumeAll();
            park.collectCompleted();
        }
        check(park.live == 0, label, 0);
        foreach (i; 0 .. capacity) check(outputs[i] == 1, label, 0);
        park.destroy();
        checkBoundedBalance(counts, label);
    }
    exercise(1, size_t.max, counts, rig, "size_t.max root limit");
    exercise(3, 1UL << 32, counts, rig, "1<<32 root limit");
    writeln("PASS huge configured root limits and descriptor overflow");
}

// Same-thread publication hook. Zero-count root and intermediate tables are
// ignored so only target callbacks contribute to the limit and table count.
// Controls stay in the test scope; callbacks do not save PrivateContext.
version (AntfarmWriteAuditHooks)
{
    struct TargetTableCount
    {
        ulong* slots;
        size_t count, limit, tables;
    }
    __gshared TargetTableCount* targetTableCount;
    void countTargetPublished(AntFarm*, WriteAuditPhase phase, ulong, ulong)
        nothrow @nogc @system
    {
        if (phase != WriteAuditPhase.tablePublished) return;
        auto c = targetTableCount;
        size_t before;
        foreach (i; 0 .. c.count) before += c.slots[i];
        while (fastView.consumeNext()) {}
        size_t after;
        foreach (i; 0 .. c.count) after += c.slots[i];
        immutable n = after - before;
        if (n == 0) return;
        // Mutations caught on the first oversized table (quota 4096 admits it):
        //   * `park.batchLimit_ = batchLimit` -> `= 256` in PrivateChildPark.create
        //     emits 50 explicit-limit callbacks in one table, not ceil(50/7)=8.
        //   * no-argument createChildren passes actor_.service.batchLimit
        //     instead of PrivateContext.batchLimit_ (old root-only inheritance).
        //     Root limit 31 then emits 31 grandchild callbacks, not 10 tables of <=5.
        check(n <= c.limit, c.limit == 7
            ? "explicit child table exceeds limit 7"
            : "grandchild table exceeds immediate parent limit 5", 0);
        ++c.tables;
    }

    void drainCounted(Root, alias step)(size_t rootLimit, ulong[] slots, size_t childLimit,
        size_t expectTables, string label)
    {
        Counts counts;
        // One subscriber, no worker: the hook consumes each table before
        // write returns. One fresh 4096 grant covers every table, so
        // quota cannot split a 5-, 7-, or 256-wide cohort into extra tables.
        auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
        scope(exit) rig.close();
        TargetTableCount tally;
        tally.slots = slots.ptr;
        tally.count = slots.length;
        tally.limit = childLimit;
        targetTableCount = &tally;
        scope(exit) targetTableCount = null;
        fastView = &rig.view;
        writeAuditHook = &countTargetPublished;
        scope(exit) { writeAuditHook = null; fastView = null; }
        auto park = PrivateRootPark!(Root, step).create(rig.farm, 1, rootLimit, policy(counts));
        check(park !is null, label, 0);
        check(park.spawn(Root(null, slots.ptr)) == PrivateSpawnResult.spawned, label, 0);
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            park.pump(rig.token);
            check(MonoTime.currTime < deadline, label, 0);
        }
        check(tally.tables == expectTables, label, 0);
        foreach (slot; slots) check(slot == 1, label, 0);
        park.destroy();
        check(atomicLoad(counts.allocated) == atomicLoad(counts.freed), label, 0);
    }

    struct ExplicitRoot
    {
        PrivateChildPark!BatchChild* children;
        ulong* slots;
    }
    PrivateRootDisposition explicitRootStep(scope ref PrivateBorrow!ExplicitRoot b,
        scope ref PrivateContext ctx) nothrow @nogc @system
    {
        enum children = 50;
        enum limit = 7;
        if (b.value.children is null)
        {
            // Root configured limit is 256; the explicit child limit must win.
            b.value.children = ctx.createChildren!BatchChild(children, limit);
            check(b.value.children !is null, "explicit child create", 0);
            foreach (i; 0 .. children)
                check(b.value.children.spawn(ctx, BatchChild(b.value.slots + i))
                    == PrivateSpawnResult.spawned, "explicit child spawn", 0);
            check(b.value.children.start!batchChildOperation(ctx) == PrivateStartResult.started,
                "explicit child start", 0);
            return PrivateRootDisposition.again;
        }
        if (!b.value.children.finished(ctx)) return PrivateRootDisposition.again;
        foreach (i; 0 .. children) check(b.value.slots[i] == 1, "explicit child joined", 0);
        return PrivateRootDisposition.finish;
    }
    void explicitChildLimit()
    {
        enum children = 50;
        enum limit = 7;
        enum tables = (children + limit - 1) / limit;
        static assert(tables == 8);
        ulong[children] slots;
        drainCounted!(ExplicitRoot, explicitRootStep)(256, slots[], limit, tables,
            "explicit child table count");
        writeln("PASS explicit child limit 7 emits 8 tables");
    }

    struct MiddleActor
    {
        PrivateChildPark!BatchChild* children;
        ulong* slots;
    }
    void middleStep(scope ref PrivateBorrow!MiddleActor b, scope ref PrivateContext ctx)
        nothrow @nogc @system
    {
        enum grandchildren = 50;
        // No explicit limit and no saved context: inherit this cohort's 5,
        // not the root configuration (31).
        b.value.children = ctx.createChildren!BatchChild(grandchildren);
        check(b.value.children !is null, "inherited grandchild create", 0);
        foreach (i; 0 .. grandchildren)
            check(b.value.children.spawn(ctx, BatchChild(b.value.slots + i))
                == PrivateSpawnResult.spawned, "grandchild spawn", 0);
        check(b.value.children.start!batchChildOperation(ctx) == PrivateStartResult.started,
            "grandchild start", 0);
    }
    struct InheritRoot
    {
        PrivateChildPark!MiddleActor* middle;
        ulong* slots;
    }
    PrivateRootDisposition inheritRootStep(scope ref PrivateBorrow!InheritRoot b,
        scope ref PrivateContext ctx) nothrow @nogc @system
    {
        enum grandchildren = 50;
        if (b.value.middle is null)
        {
            b.value.middle = ctx.createChildren!MiddleActor(1, 5);
            check(b.value.middle !is null, "middle create", 0);
            check(b.value.middle.spawn(ctx, MiddleActor(null, b.value.slots))
                == PrivateSpawnResult.spawned, "middle spawn", 0);
            check(b.value.middle.start!middleStep(ctx) == PrivateStartResult.started,
                "middle start", 0);
            return PrivateRootDisposition.again;
        }
        if (!b.value.middle.finished(ctx)) return PrivateRootDisposition.again;
        foreach (i; 0 .. grandchildren)
            check(b.value.slots[i] == 1, "grandchild joined", 0);
        return PrivateRootDisposition.finish;
    }
    void inheritedChildLimit()
    {
        enum grandchildren = 50;
        enum parentLimit = 5;
        enum tables = (grandchildren + parentLimit - 1) / parentLimit;
        static assert(tables == 10);
        ulong[grandchildren] slots;
        // Root limit 31 is what old root-only inheritance would emit.
        drainCounted!(InheritRoot, inheritRootStep)(31, slots[], parentLimit, tables,
            "inherited grandchild table count");
        writeln("PASS inherited child limit 5 emits 10 grandchild tables");
    }
}

struct CountedLeaf { ulong* output; }
void countedLeafStep(scope ref PrivateBorrow!CountedLeaf b, scope ref PrivateContext)
    nothrow @nogc @system
{
    ++*b.value.output;
}
struct CountedRoot { PrivateChildPark!CountedLeaf* leaves; ulong* outputs; }
PrivateRootDisposition countedRootStep(scope ref PrivateBorrow!CountedRoot b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    if (b.value.leaves is null)
    {
        b.value.leaves = ctx.createChildren!CountedLeaf(4);
        check(b.value.leaves !is null);
        foreach (i; 0 .. 4)
            check(b.value.leaves.spawn(ctx, CountedLeaf(b.value.outputs + i)) == PrivateSpawnResult.spawned);
        check(b.value.leaves.start!countedLeafStep(ctx) == PrivateStartResult.started);
        return PrivateRootDisposition.waitChildren;
    }
    return PrivateRootDisposition.finish;
}

// pumpCounted reports child-wave tables that pump's root count omits.
void pumpCountedTables()
{
    auto rig = InlineRig.open(2, 8, 1, 0, 0, 1, 4096);
    scope(exit) rig.close();
    auto park = PrivateRootPark!(CountedRoot, countedRootStep).create(rig.farm, 1);
    check(park !is null);
    ulong[4] outputs;
    check(park.spawn(CountedRoot(null, outputs.ptr)) == PrivateSpawnResult.spawned);
    size_t roots, tables, childOnly;
    auto deadline = MonoTime.currTime + hangTimeout;
    while (park.live)
    {
        immutable count = park.pumpCounted(rig.token);
        check(count.tables >= (count.roots != 0 ? 1 : 0));
        roots += count.roots;
        tables += count.tables;
        if (count.roots == 0 && count.tables != 0) ++childOnly;
        rig.consumeAll();
        enforce(MonoTime.currTime < deadline, "pumpCounted progress timeout");
    }
    park.destroy();
    foreach (x; outputs) check(x == 1);
    check(roots == 2); // the initial activation and the resume after children
    check(tables > roots);
    check(childOnly >= 1);
}

void configuredBatches()
{
    foreach (limit; [1UL, 255, 256, 257, 1024, 4096])
    {
        // There is no positive capacity below one; capacity zero is rejected below.
        roots(0, limit == 1 ? 1 : limit - 1, 2, limit);
        roots(2, limit + 3, 2, limit);
    }
    auto rig = InlineRig.open(2, 8, 2, 0, 0, 1, 265);
    scope(exit) rig.close();
    check(Park.create(rig.farm, 0, 1) is null);
    check(Park.create(rig.farm, size_t.max, 1) is null);
    // Root storage is min(configured limit, capacity). A huge configured limit
    // must create, pump, collect, drain and destroy; see hugeConfiguredLimits.
    hugeConfiguredLimits();
    enum count = 1025;
    ulong[count] outputs;
    auto park = Park.create(rig.farm, count, 4096);
    check(park !is null);
    foreach (i; 0 .. count)
        check(park.spawn(State(&outputs[i], 1, 0)) == PrivateSpawnResult.spawned);
    // Uniform ST geometry (SPEC 2g, one-word bodies: 40 + n words): the
    // 265-word quota admits 225 of a 1025-member batch, so a single pump
    // cannot take the whole batch.
    auto admitted = park.pump(rig.token);
    check(admitted > 0 && admitted < count); // Farm quota splits the configured batch.
    auto deadline = MonoTime.currTime + hangTimeout;
    while (park.live)
    {
        rig.consumeAll();
        park.pump(rig.token);
        enforce(MonoTime.currTime < deadline, "configured batch drain timeout");
    }
    foreach (value; outputs) check(value == 1);
    park.destroy();

    // A non-default child limit spans multiple Farm tables, including partial prefixes.
    enum childCount = 1537;
    ulong[childCount] childOutputs;
    auto parent = PrivateRootPark!(BatchParent, batchParentStep).create(rig.farm, 1, 257);
    check(parent !is null);
    check(parent.spawn(BatchParent(null, childOutputs.ptr, childCount, 1024, 0)) == PrivateSpawnResult.spawned);
    auto workers = new Workers(rig.farm, 1);
    deadline = MonoTime.currTime + hangTimeout;
    while (parent.live)
    {
        parent.pump(rig.token);
        enforce(MonoTime.currTime < deadline, "large child cohort timeout");
    }
    workers.join();
    foreach (value; childOutputs) check(value == 3);
    parent.destroy();
}

// Derived root cost hint: cheapest class, never above chunk rootCostHintMaxChunk,
// whose claims reach min(count, clamp(consumers, 1, rootCostHintMaxSplits)).
void rootCostHintRule()
{
    static size_t claimCount(size_t count, ulong consumers, uint threshold, uint hint)
        pure nothrow @nogc @safe
    {
        immutable chunk = cast(size_t) (MAX_CHUNK >> hint);
        immutable effThresh = threshold != 0 ? threshold : DEFAULT_SMALL_TABLE_THRESHOLD;
        immutable size_t shards = count >= effThresh ? sqcsOf(consumers) : 1;
        size_t claims;
        foreach (shard; 0 .. shards)
        {
            immutable len = count / shards + (shard < count % shards ? 1 : 0);
            claims += (len + chunk - 1) / chunk;
        }
        return claims;
    }
    enum uint cheapest = avgCostForChunk(rootCostHintMaxChunk);
    check((MAX_CHUNK >> cheapest) == rootCostHintMaxChunk);
    check(rootCostHintFor(0, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == cheapest);
    check(rootCostHintFor(1, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == cheapest);  // one claim already
    check(rootCostHintFor(8, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == avgCostForChunk(1));   // eight claims
    check(rootCostHintFor(15, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == avgCostForChunk(2));  // eight claims
    check(rootCostHintFor(16, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == avgCostForChunk(2));  // eight claims
    check(rootCostHintFor(31, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == avgCostForChunk(4));  // eight claims
    check(rootCostHintFor(63, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == avgCostForChunk(8));  // eight claims
    // Sharded over sqcsOf(6) = 3 shards of 22/21/21: chunk 32 gives three
    // claims, chunk 16 six.
    check(rootCostHintFor(64, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == avgCostForChunk(16));
    check(rootCostHintFor(128, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == cheapest);  // 3 x 2 claims
    check(rootCostHintFor(256, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == cheapest);
    check(rootCostHintFor(1024, 6, DEFAULT_SMALL_TABLE_THRESHOLD) == cheapest);
    check(rootCostHintFor(63, 6, 0) == avgCostForChunk(8));          // auto rule falls back to 64
    check(rootCostHintFor(64, 6, 0) == avgCostForChunk(16));
    check(rootCostHintFor(64, 6, 128) == avgCostForChunk(8));        // wider threshold: 64 is wholesale
    check(rootCostHintFor(100, 6, 128) == avgCostForChunk(16));      // seven claims
    // Pins rootCostHintMaxSplits = 8: a 46-entry table needs chunk 4
    // (12 claims) to span eight target claims; with a bound of 6 chunk 8
    // (six claims) would already reach the target.
    check(rootCostHintFor(46, 64, 128) == avgCostForChunk(4));
    foreach (immutable consumers; [0UL, 1, 2, 3, 6, 8, 12, 64])
        foreach (immutable threshold; [0U, 16U, DEFAULT_SMALL_TABLE_THRESHOLD, 128U, 256U])
            foreach (immutable count; [
                1U, 2U, 7U, 8U, 9U, 15U, 16U, 17U, 31U, 32U, 33U, 63U, 64U, 65U,
                96U, 100U, 127U, 128U, 129U, 192U, 255U, 256U, 257U, 1023U, 1024U])
            {
                immutable hint = rootCostHintFor(count, consumers, threshold);
                check(hint >= cheapest && hint <= MAX_AVG_COST);
                immutable splits = consumers < 1 ? cast(ulong) 1
                    : consumers > rootCostHintMaxSplits ? cast(ulong) rootCostHintMaxSplits
                    : consumers;
                immutable target = count < splits ? count : cast(size_t) splits;
                // The rule's guarantee: at least min(count, splits) claims,
                // wholesale or sharded, via the cheapest such class.
                check(claimCount(count, consumers, threshold, hint) >= target);
                if (hint != cheapest)
                    check(claimCount(count, consumers, threshold, hint - 1) < target);
                // One consumer never needs more than the cheapest class.
                if (consumers <= 1) check(hint == cheapest);
            }
}

// A child wave table publishes claims of exactly 32 entries (childAvgCost).
enum childChunkMembers = 256;
shared ulong[childChunkMembers] childChunkOwner;
shared ulong childChunkNextId;
ulong childChunkId; // thread-local
struct ChunkChild { size_t index; }
void childChunkOperation(scope ref PrivateBorrow!ChunkChild b, scope ref PrivateContext)
    nothrow @nogc @system
{
    if (childChunkId == 0) childChunkId = atomicFetchAdd(childChunkNextId, 1UL) + 1;
    immutable me = childChunkId;
    immutable i = b.value.index;
    atomicStore!(MemoryOrder.rel)(childChunkOwner[i], me);
    if (i != 0) return;
    // Wait for another thread's member. On timeout fall through: the split
    // check in the caller fails instead of the process hanging.
    immutable deadline = MonoTime.currTime + hangTimeout;
    for (;;)
    {
        foreach (j; 1 .. childChunkMembers)
        {
            immutable owner = atomicLoad!(MemoryOrder.acq)(childChunkOwner[j]);
            if (owner != 0 && owner != me) return;
        }
        if (MonoTime.currTime > deadline) return;
        pause();
    }
}
struct ChunkParent { PrivateChildPark!ChunkChild* children; uint avgCost; }
PrivateRootDisposition chunkParentStep(scope ref PrivateBorrow!ChunkParent b, scope ref PrivateContext ctx)
    nothrow @nogc @system
{
    if (b.value.children is null)
    {
        b.value.children = ctx.createChildren!ChunkChild(childChunkMembers, childChunkMembers);
        check(b.value.children !is null);
        foreach (i; 0 .. childChunkMembers)
            check(b.value.children.spawn(ctx, ChunkChild(i)) == PrivateSpawnResult.spawned);
        check(b.value.children.startFinal!childChunkOperation(ctx, b.value.avgCost)
            == PrivateStartResult.started);
        return PrivateRootDisposition.again;
    }
    return b.value.children.finished(ctx) ? PrivateRootDisposition.finish : PrivateRootDisposition.again;
}
void childChunkSplitRun(uint avgCost, size_t chunk)
{
    foreach (ref owner; childChunkOwner) atomicStore!(MemoryOrder.raw)(owner, 0UL);
    atomicStore!(MemoryOrder.raw)(childChunkNextId, 0UL);
    auto farm = AntFarm.create(2, 8, 2, 0, 0, 1, 8192, uint.max);
    scope(exit) farm.destroy();
    auto token = farm.registerProducer(Tier.small);
    scope(exit) farm.unregisterProducer(token);
    auto parent = PrivateRootPark!(ChunkParent, chunkParentStep).create(farm, 1);
    check(parent !is null);
    check(parent.spawn(ChunkParent(null, avgCost)) == PrivateSpawnResult.spawned);
    auto workers = new Workers(farm, 2);
    auto deadline = MonoTime.currTime + hangTimeout;
    while (parent.live)
    {
        parent.pump(token);
        enforce(MonoTime.currTime < deadline, "child chunk split timeout");
    }
    workers.join();
    immutable first = atomicLoad!(MemoryOrder.raw)(childChunkOwner[0]);
    immutable second = atomicLoad!(MemoryOrder.raw)(childChunkOwner[chunk]);
    check(first != 0 && second != 0 && first != second);
    foreach (i; 0 .. chunk) check(atomicLoad!(MemoryOrder.raw)(childChunkOwner[i]) == first);
    foreach (i; chunk .. 2 * chunk) check(atomicLoad!(MemoryOrder.raw)(childChunkOwner[i]) == second);
    parent.destroy();
}
void childChunkSplit()
{
    childChunkSplitRun(avgCostForChunk(32), 32);
}
// The per-wave override folds the two default 32-entry claims into one
// 128-entry run, so members [0, 128) share a thread and [128, 256) another.
void childChunkSplitOverride()
{
    childChunkSplitRun(avgCostForChunk(128), 128);
}

// Hardcoded pins for the derived root hint.
void rootCostHintPins()
{
    check(rootCostHintFor(0, 6, 64) == 2);
    check(rootCostHintFor(1, 6, 64) == 2);
    check(rootCostHintFor(64, 6, 64) == 3);
    check(rootCostHintFor(64, 3, 64) == 3);
    check(rootCostHintFor(64, 2, 64) == 2);
    check(rootCostHintFor(64, 12, 64) == 4);
    check(rootCostHintFor(96, 7, 64) == 4);
    check(rootCostHintFor(128, 6, 64) == 2);
    check(rootCostHintFor(192, 12, 64) == 2);
    check(rootCostHintFor(256, 6, 64) == 2);
    check(rootCostHintFor(1024, 8, 64) == 2);
    check(rootCostHintFor(63, 6, 64) == 4);
    check(rootCostHintFor(31, 6, 64) == 5);
    check(rootCostHintFor(16, 6, 64) == 6);
    check(rootCostHintFor(8, 6, 64) == 7);
    check(rootCostHintFor(100, 6, 128) == 3);
    check(rootCostHintFor(46, 64, 128) == 5);
    check(rootCostHintFor(60, 1, 64) == 2);
}

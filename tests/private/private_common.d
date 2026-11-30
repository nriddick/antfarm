module private_common;

import antfarm.actors;
import antfarm;
import antfarm.allocation : allocateAligned64, freeAligned64;
import core.atomic;
import core.thread : Thread;
import core.time : MonoTime, seconds;
import core.stdc.stdlib : abort, calloc, free;
import core.stdc.stdio : fprintf, stderr;
import std.algorithm.searching : canFind;
import std.process : Redirect, pipeProcess, wait;
import std.stdio : writeln;

// Progress deadlines are hang detectors, not timing assertions; this is
// generous so a loaded two-core runner does not trip them.
enum hangTimeout = 60.seconds;

void check(bool ok, string file = __FILE__, size_t line = __LINE__) nothrow @nogc @system
{
    if (!ok) { fprintf(stderr, "FAIL %.*s:%zu\n", cast(int) file.length, file.ptr, line); abort(); }
}

void namedCheck(bool ok, string name) nothrow @nogc @system
{
    check(ok, name, 0);
}

void awaitRaw(ref shared uint flag, uint value, string name) nothrow @nogc @system
{
    auto deadline = MonoTime.currTime + hangTimeout;
    while (atomicLoad!(MemoryOrder.raw)(flag) != value)
    {
        namedCheck(MonoTime.currTime < deadline, name);
        pause();
    }
}

// Thread-local marker: its address uniquely identifies the running thread.
ubyte threadMarker_;
ulong portsThreadId() nothrow @nogc @system { return cast(ulong) &threadMarker_; }
size_t cancelTid() nothrow @nogc @system { return cast(size_t) &threadMarker_; }

ulong portsValue(uint wave, size_t index) pure nothrow @nogc @safe
{
    return (cast(ulong) wave << 32) | index;
}

/// Ring-filler result slots outside the GC heap. Filling the ring with
/// one-word uniform entries (SPEC 2g) takes 300000 roots; a GC array that
/// large can start a collection whose thread-suspend signal ThreadSanitizer
/// reports ("signal handler spoils errno") while a worker thread runs.
ulong[] fillerSlots(size_t n) nothrow @nogc @system
{
    auto p = cast(ulong*) calloc(n, ulong.sizeof);
    check(p !is null);
    return p[0 .. n];
}

// ---- Counting allocators --------------------------------------------------

struct Counts { shared long allocated, freed, budget = long.max; }

void* allocate(void* ctx, size_t bytes, size_t alignment) nothrow @nogc @system
{
    auto c = cast(Counts*) ctx;
    if (atomicFetchSub(c.budget, 1L) <= 0 || alignment > 64) return null;
    auto p = allocateAligned64(bytes);
    if (p !is null) atomicFetchAdd(c.allocated, 1L);
    return p;
}

void deallocate(void* ctx, void* ptr, size_t, size_t) nothrow @nogc @system
{
    atomicFetchAdd((cast(Counts*) ctx).freed, 1L);
    freeAligned64(ptr);
}

ActorAllocator policy(ref Counts c) nothrow @nogc @system
{
    return ActorAllocator(&c, &allocate, &deallocate);
}

struct SizeLog
{
    Counts counts;
    shared size_t requests;
    size_t[6] bytes;
}

void* sizeLogAllocate(void* ctx, size_t bytes, size_t alignment) nothrow @nogc @system
{
    auto log = cast(SizeLog*) ctx;
    auto i = atomicFetchAdd(log.requests, cast(size_t) 1);
    if (i < log.bytes.length) log.bytes[i] = bytes;
    return allocate(&log.counts, bytes, alignment);
}

void sizeLogDeallocate(void* ctx, void* ptr, size_t bytes, size_t alignment) nothrow @nogc @system
{
    deallocate(&(cast(SizeLog*) ctx).counts, ptr, bytes, alignment);
}

ActorAllocator sizeLogPolicy(ref SizeLog log) nothrow @nogc @system
{
    return ActorAllocator(&log, &sizeLogAllocate, &sizeLogDeallocate);
}

// ---- Consumer worker pool and test rigs -----------------------------------

class Workers
{
    shared uint stop, started;
    Thread[] threads;

    this(AntFarm* farm, uint count)
    {
        foreach (_; 0 .. count)
        {
            auto t = new Thread({
                ConsumerView view;
                check(view.subscribe(farm) >= 0);
                scope(exit) view.unsubscribe();
                atomicFetchAdd(started, 1u);
                while (atomicLoad(stop) == 0)
                    if (!view.consumeNext()) pause();
                while (view.consumeNext()) {}
            });
            threads ~= t;
            t.start();
        }
        while (atomicLoad(started) < count) Thread.yield();
    }

    void join()
    {
        atomicStore(stop, 1u);
        foreach (t; threads) t.join();
    }
}

struct InlineRig
{
    AntFarm* farm;
    Token token;
    ConsumerView view;

    static InlineRig open(uint capacityMb = 0, uint maxProducers = 8, uint maxConsumers = 1,
        uint smallBytes = 0, uint largeBytes = 0, uint shards = 1, uint smallEntries = 0)
    {
        InlineRig r;
        r.farm = capacityMb == 0
            ? AntFarm.create()
            : AntFarm.create(capacityMb, maxProducers, maxConsumers, smallBytes, largeBytes, shards, smallEntries);
        check(r.farm !is null);
        r.token = r.farm.registerProducer(Tier.small);
        check(r.token.valid);
        check(r.view.subscribe(r.farm) >= 0);
        return r;
    }

    void close() nothrow @nogc @system
    {
        view.unsubscribe();
        farm.unregisterProducer(token);
        farm.destroy();
    }

    void consumeAll() nothrow @nogc @system
    {
        while (view.consumeNext()) {}
    }

    void drain(P)(P* park, string name = "drain timeout") nothrow @nogc @system
    {
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            park.pump(token);
            while (view.consumeNext()) {}
            namedCheck(MonoTime.currTime < deadline, name);
        }
    }

    void drain(P)(P* park, size_t batch, string name = "drain timeout") nothrow @nogc @system
    {
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            park.pump(token, batch);
            while (view.consumeNext()) {}
            namedCheck(MonoTime.currTime < deadline, name);
        }
    }

    void pumpUntil(P)(P* park, shared uint* flag, string name) nothrow @nogc @system
    {
        auto deadline = MonoTime.currTime + hangTimeout;
        while (atomicLoad(*flag) == 0)
        {
            namedCheck(park.live != 0, name);
            park.pump(token);
            while (view.consumeNext()) {}
            namedCheck(MonoTime.currTime < deadline, name);
        }
    }
}

struct WorkerRig
{
    AntFarm* farm;
    Token token;
    Workers workers;
    ConsumerView view;
    bool inlineConsumer;

    static WorkerRig open(uint consumers, uint capacityMb = 0, uint maxProducers = 8,
        uint smallBytes = 0, uint largeBytes = 0, uint shards = 1, uint smallEntries = 0)
    {
        WorkerRig r;
        r.farm = capacityMb == 0
            ? AntFarm.create()
            : AntFarm.create(capacityMb, maxProducers, consumers ? consumers : 1,
                smallBytes, largeBytes, shards, smallEntries);
        check(r.farm !is null);
        r.token = r.farm.registerProducer(Tier.small);
        check(r.token.valid);
        if (consumers > 0)
            r.workers = new Workers(r.farm, consumers);
        else
        {
            r.inlineConsumer = true;
            check(r.view.subscribe(r.farm) >= 0);
        }
        return r;
    }

    void close()
    {
        if (workers !is null) workers.join();
        if (inlineConsumer) view.unsubscribe();
        farm.unregisterProducer(token);
        farm.destroy();
    }

    void drain(P)(P* park, string name = "drain timeout")
    {
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            park.pump(token);
            if (inlineConsumer) while (view.consumeNext()) {}
            namedCheck(MonoTime.currTime < deadline, name);
        }
    }

    void drain(P)(P* park, size_t batch, string name = "drain timeout")
    {
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            park.pump(token, batch);
            if (inlineConsumer) while (view.consumeNext()) {}
            namedCheck(MonoTime.currTime < deadline, name);
        }
    }
}

// ---- Lockstep consumer & tracked helpers ----------------------------------

struct Lockstep { shared uint requested, served, stop; }

void lockstepDrain(Lockstep* l) nothrow @nogc @system
{
    immutable target = atomicFetchAdd!(MemoryOrder.acq_rel)(l.requested, 1u) + 1;
    auto deadline = MonoTime.currTime + hangTimeout;
    while (atomicLoad!(MemoryOrder.acq)(l.served) < target)
    {
        namedCheck(MonoTime.currTime < deadline, "lockstep drain timeout");
        pause();
    }
}

Thread startLockstep(AntFarm* farm, Lockstep* l)
{
    shared uint ready;
    auto t = new Thread({
        ConsumerView view;
        check(view.subscribe(farm) >= 0);
        scope(exit) view.unsubscribe();
        atomicStore!(MemoryOrder.rel)(ready, 1u);
        uint served;
        while (atomicLoad!(MemoryOrder.acq)(l.stop) == 0)
        {
            immutable want = atomicLoad!(MemoryOrder.acq)(l.requested);
            if (want == served) { pause(); continue; }
            while (view.consumeNext()) {}
            served = want;
            atomicStore!(MemoryOrder.rel)(l.served, served);
        }
    });
    t.start();
    while (atomicLoad!(MemoryOrder.acq)(ready) == 0) Thread.yield();
    return t;
}

void stopLockstep(Lockstep* l, Thread t)
{
    atomicStore!(MemoryOrder.rel)(l.stop, 1u);
    t.join();
}

// One pump, then every published callback, until no root is live.
void lockstepRun(P)(P* park, ref Token token, Lockstep* l, string name)
{
    auto deadline = MonoTime.currTime + hangTimeout;
    while (park.live)
    {
        park.pump(token);
        lockstepDrain(l);
        namedCheck(MonoTime.currTime < deadline, name);
    }
    park.destroy();
}

PrivateRootOptions trackedOptions(size_t batchLimit = defaultPrivateBatchLimit)
{
    PrivateRootOptions options;
    options.batchLimit = batchLimit;
    options.tracking = true;
    return options;
}

// Pump, run published callbacks inline, and take every outcome until no
// root is live. Outcomes are appended to `taken` in take order.
void drainTracked(P)(P* park, ref Token token, ref ConsumerView view,
    ref PrivateRootOutcome[] taken, string name)
{
    auto deadline = MonoTime.currTime + hangTimeout;
    while (park.live)
    {
        park.pump(token);
        while (view.consumeNext()) {}
        PrivateRootOutcome o;
        while (park.takeOutcome(o)) taken ~= o;
        namedCheck(MonoTime.currTime < deadline, name);
    }
}

// The same with the lockstep consumer, so no callback runs on the emitter.
void lockstepRunTracked(P)(P* park, ref Token token, Lockstep* l,
    ref PrivateRootOutcome[] taken, string name)
{
    auto deadline = MonoTime.currTime + hangTimeout;
    while (park.live)
    {
        park.pump(token);
        lockstepDrain(l);
        PrivateRootOutcome o;
        while (park.takeOutcome(o)) taken ~= o;
        namedCheck(MonoTime.currTime < deadline, name);
    }
    park.destroy();
}

struct LockstepRig
{
    AntFarm* farm;
    Token token;
    Lockstep* lockstep;
    Thread thread;

    static LockstepRig open()
    {
        LockstepRig r;
        r.farm = AntFarm.create();
        check(r.farm !is null);
        r.token = r.farm.registerProducer(Tier.small);
        check(r.token.valid);
        r.lockstep = new Lockstep();
        r.thread = startLockstep(r.farm, r.lockstep);
        return r;
    }

    void drain() nothrow @nogc @system { lockstepDrain(lockstep); }
    void run(P)(P* park, string name) { lockstepRun(park, token, lockstep, name); }
    void runTracked(P)(P* park, ref PrivateRootOutcome[] taken, string name)
    { lockstepRunTracked(park, token, lockstep, taken, name); }

    void close()
    {
        stopLockstep(lockstep, thread);
        farm.unregisterProducer(token);
        farm.destroy();
    }
}

// ---- Destructor event log and harness (shared by dtor, subset, slab) ------

enum dtOp = 1u << 20; // op-ran marker: id + dtOp
struct DtEvent { shared uint id; shared ulong tid; }
enum dtUnwritten = uint.max;
struct DtLog { shared size_t n; DtEvent[512] events; }
__gshared DtLog dtLog;
__gshared ulong dtEmitter; // the test's emitter thread
__gshared ulong dtCaller;  // the thread running the current parent callback

void dtReset() nothrow @nogc @system
{
    foreach (ref e; dtLog.events) atomicStore!(MemoryOrder.raw)(e.id, dtUnwritten);
    atomicStore(dtLog.n, cast(size_t) 0);
}

void dtRecord(uint id) nothrow @nogc @system
{
    auto i = atomicFetchAdd(dtLog.n, cast(size_t) 1);
    namedCheck(i < dtLog.events.length, "dtor log capacity");
    atomicStore!(MemoryOrder.raw)(dtLog.events[i].tid, portsThreadId());
    atomicStore!(MemoryOrder.rel)(dtLog.events[i].id, id);
}

// Published events only; a slot reserved by a concurrent destructor is skipped.
uint dtId(size_t i) nothrow @nogc @system { return atomicLoad!(MemoryOrder.acq)(dtLog.events[i].id); }

size_t dtCount(uint id) nothrow @nogc @system
{
    size_t c;
    foreach (i; 0 .. atomicLoad(dtLog.n)) if (dtId(i) == id) ++c;
    return c;
}

// Index/thread of the first event with this id; size_t.max / 0 if absent.
size_t dtPos(uint id) nothrow @nogc @system
{
    foreach (i; 0 .. atomicLoad(dtLog.n)) if (dtId(i) == id) return i;
    return size_t.max;
}

ulong dtTid(uint id) nothrow @nogc @system
{
    auto p = dtPos(id);
    return p == size_t.max ? 0 : atomicLoad!(MemoryOrder.raw)(dtLog.events[p].tid);
}

// Thread of the nth (0-based) event with this id.
ulong dtTidAt(uint id, size_t nth) nothrow @nogc @system
{
    foreach (i; 0 .. atomicLoad(dtLog.n))
        if (dtId(i) == id && nth-- == 0) return atomicLoad!(MemoryOrder.raw)(dtLog.events[i].tid);
    return 0;
}

// Stored instance: exactly one destructor, on a consumer (never the emitter).
void dtStoredOnConsumer(uint id, string what) nothrow @nogc @system
{
    namedCheck(dtCount(id) == 1, what);
    namedCheck(dtTid(id) != dtEmitter, what);
}

// Caller-side: exactly one destructor, on the thread that made the call.
void dtOnCaller(uint id, ulong caller, string what) nothrow @nogc @system
{
    namedCheck(dtCount(id) == 1, what);
    namedCheck(dtTid(id) == caller, what);
}

struct DtObj { uint id; ~this() nothrow @nogc @system { dtRecord(id); } }
struct DtKid { uint id; ~this() nothrow @nogc @system { dtRecord(id); } }
struct DtUnique
{
    uint id;
    @disable this(this);
    ~this() nothrow @nogc @system { dtRecord(id); }
}

void dtKidOp(scope ref PrivateBorrow!DtKid b, scope ref PrivateContext) nothrow @nogc @system
{ dtRecord(b.value.id + dtOp); }

ulong dtKidTag(scope ref PrivateBorrow!DtKid b, scope ref PrivateContext) nothrow @nogc @system
{ dtRecord(b.value.id + dtOp); return portsValue(1, b.value.id); }

void dtKidNop(scope ref PrivateBorrow!DtKid, scope ref PrivateContext) nothrow @nogc @system {}

PrivateRootDisposition dtFinish(T)(scope ref PrivateBorrow!T, scope ref PrivateContext)
    nothrow @nogc @system { return PrivateRootDisposition.finish; }

struct DtHarness
{
    AntFarm* farm;
    Token token;
    Workers workers;
    Counts counts;

    this(uint consumers)
    {
        farm = AntFarm.create(2, 8, consumers, 0, 0, 1, 4096);
        token = farm.registerProducer(Tier.small);
        workers = new Workers(farm, consumers);
        dtReset();
        dtEmitter = portsThreadId();
    }

    void drain(P)(P* park, string name)
    {
        auto deadline = MonoTime.currTime + hangTimeout;
        while (park.live)
        {
            park.pump(token);
            namedCheck(MonoTime.currTime < deadline, name);
        }
    }

    void close()
    {
        workers.join();
        farm.unregisterProducer(token);
        farm.destroy();
    }
}

// ---- Test hook control ----------------------------------------------------

version (AntfarmWriteAuditHooks)
{
    __gshared ConsumerView* fastView;
    __gshared size_t earlyTables;

    void consumeBeforeReturn(AntFarm*, WriteAuditPhase phase, ulong, ulong)
        nothrow @nogc @system
    {
        if (phase != WriteAuditPhase.tablePublished) return;
        ++earlyTables;
        while (fastView.consumeNext()) {}
    }
}

version (AntfarmActorTestHooks)
{
    // Raw flags deliberately do not join callback result writes. The library
    // return queue / wave idle acquire must provide those happens-before edges.
    struct PrivateHookControl
    {
        shared uint armed, arrived, release, calls, creditCalls;
        ActorTestPoint point;
    }

    __gshared PrivateHookControl* privateControl;

    void privateHook(ActorTestPoint point, ActorInboxNode*) nothrow @nogc @system
    {
        auto c = privateControl;
        if (point == ActorTestPoint.privateWaveCreditReleased)
            atomicFetchAdd!(MemoryOrder.raw)(c.creditCalls, 1u);
        if (point != c.point) return;
        atomicFetchAdd!(MemoryOrder.raw)(c.calls, 1u);
        if (!cas!(MemoryOrder.raw, MemoryOrder.raw)(&c.armed, 1u, 0u)) return;
        atomicStore!(MemoryOrder.raw)(c.arrived, 1u);
        awaitRaw(c.release, 1u, "private hook release timeout");
    }
}

// ---- Fatal death harness helpers ------------------------------------------

enum fatalSamplePrefix = "fatal-sample:";
enum deathSampleText = "private death harness sample";

struct DeathCase
{
    string mode;
    string expected;
}

version (linux)
{
    struct DeathProbe
    {
        int status;       // exit code, or -signal when the child was killed
        string stderrText;
    }

    // Keep stderr separate: stdout cannot satisfy the fatal-message check.
    DeathProbe probeDeath(string mode)
    {
        auto pipes = pipeProcess(["/proc/self/exe", mode], Redirect.stderr);
        string text;
        foreach (line; pipes.stderr.byLine)
            text ~= line ~ "\n";
        auto status = wait(pipes.pid);
        return DeathProbe(status, text);
    }

    bool diedWithMessage(string mode, string expected)
    {
        auto probe = probeDeath(mode);
        return probe.status != 0 && probe.stderrText.canFind(expected);
    }

    void runDeathTable(scope const DeathCase[] cases)
    {
        foreach (c; cases)
            namedCheck(diedWithMessage(c.mode, c.expected), c.mode);
    }
}

void runDeathGroup(string groupName, scope void delegate() linuxBody)
{
    version (linux)
        linuxBody();
    else
        writeln("SKIP ", groupName, ": /proc/self/exe re-exec requires Linux");
}

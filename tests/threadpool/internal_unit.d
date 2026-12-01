module threadpool.tests.internal_unit;

// Unit tests moved out of library sources (`topology.d`, `hybrid.d`, `bins.d`,
// `pool.d`). Inside `package(threadpool)` so package-only test hooks and fields
// remain accessible without expanding the public API.

import core.atomic;
import core.lifetime : move;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;

import threadpool.bins;
import threadpool.failure : WorkerFailure;
import threadpool.hybrid;
import threadpool.pool;
import threadpool.resolution;
import threadpool.timing : WorkerTiming, gTiming, microsToTicks;
import threadpool.topology;

// ---- topology.d tests -------------------------------------------------------

unittest
{
    // C1: syntax, order, duplicates and errors.
    alias P = ProcessorId;
    assert(parseCpuList("0-3,8") == [P(0, 0), P(0, 1), P(0, 2), P(0, 3), P(0, 8)]);
    assert(parseCpuList("1:0-1, 0:5") == [P(1, 0), P(1, 1), P(0, 5)]);
    assert(parseCpuList("3,1,3") == [P(0, 3), P(0, 1), P(0, 3)]);
    assert(parseCpuList("").length == 0);
    assert(parseCpuList(" ").length == 0);
    assert(parseCpuList("65535") == [P(0, 65535)]);

    size_t offsetOf(string spec)
    {
        try
            cast(void) parseCpuList(spec);
        catch (CpuListException e)
            return e.offset;
        assert(0, "expected CpuListException for '" ~ spec ~ "'");
    }

    assert(offsetOf("3-1") == 0);
    assert(offsetOf("a") == 0);
    assert(offsetOf("1:") == 0);
    assert(offsetOf("0-") == 0);
    assert(offsetOf("65536") == 0);
    assert(offsetOf("1:2:3") == 0);
    assert(offsetOf("0, 3-1") == 3);
    assert(offsetOf("0,1,,2") == 4);
    assert(offsetOf("0-7,16-23, 1:x") == 11);
}

unittest
{
    // C2: format/parse round trip for sorted, duplicate-free sets.
    alias P = ProcessorId;
    auto g0 = parseCpuList("0-7,16-23");
    assert(formatCpuList(g0) == "0-7,16-23");
    assert(parseCpuList(formatCpuList(g0)) == g0);

    auto mixed = [P(0, 0), P(0, 2), P(0, 3), P(1, 0), P(1, 1), P(1, 5), P(2, 7)];
    assert(formatCpuList(mixed) == "0,2-3,1:0-1,1:5,2:7");
    assert(parseCpuList(formatCpuList(mixed)) == mixed);
    assert(formatCpuList(null) == "");

    import std.format : format;
    assert(format("%s", P(1, 12)) == "1:12");
    assert(P(0, 9) < P(1, 0) && P(1, 0) < P(1, 1));
}

unittest
{
    // C3: cores are sorted by their first processor, whatever the input order.
    alias P = ProcessorId;
    LogicalProcessor[] procs;
    foreach_reverse (i; 0 .. 32)
    {
        LogicalProcessor p;
        p.lpIndex = cast(ushort) i;
        p.coreIndex = cast(ushort)(i % 16);
        p.llcIndex = cast(ushort)(i % 16 / 8);
        p.smtSibling = i >= 16;
        procs ~= p;
    }
    auto snap = assembleSnapshot("synthetic", procs, null, null, 2, 64,
        [GroupingSource.l3, GroupingSource.l3]);
    assert(snap.cores.length == 16);
    foreach (i, ref c; snap.cores)
    {
        assert(c.coreIndex == i);
        assert(c.processors == [P(0, cast(ushort) i), P(0, cast(ushort)(i + 16))]);
    }
}

// ---- hybrid.d tests ---------------------------------------------------------

unittest
{
    // Mixed groups in one word: waking group 1 clears only group 1's bit.
    auto savedWorkers = gWorkers;
    auto savedBits = gArmedBits;
    scope (exit) { gWorkers = savedWorkers; gArmedBits = savedBits; }
    gWorkers = new WorkerRec[3];
    gWorkers[0].llcIndex = 0;
    gWorkers[1].llcIndex = 1;
    gWorkers[2].llcIndex = 0;
    gArmedBits = new shared(ulong)[1];
    atomicStore(gArmedBits[0], 0b111UL);
    assert(wakeOneArmedIn(1));
    assert(atomicLoad(gArmedBits[0]) == 0b101UL);
    assert(!wakeOneArmedIn(1), "no armed worker of group 1 left");
    assert(wakeOneArmedIn(0));
    assert(wakeOneArmedIn(0));
    assert(!wakeOneArmedIn(0));
    assert(atomicLoad(gArmedBits[0]) == 0);
    assert(!anyArmed());
    atomicStore(gArmedBits[0], 0b100UL);
    assert(anyArmed() && wakeOneArmed() && !anyArmed());
}

unittest
{
    // scaleClock is exact wherever the naive product fits...
    enum ns = 1_000_000_000L;
    foreach (n; [0L, 1, 999, 123_456_789, 9_000_000_000])
        foreach (tps; [10_000_000L, ns, 3_579_545])
            assert(scaleClock(n, ns, tps) == n * tps / ns);
    assert(scaleClock(-1_500_000, ns, 10_000_000) == -15_000);
    // ...and correct where it wrapped: POSIX ticks are nanoseconds, so any
    // span past long.max / 1e9 (~9.2 s) overflowed `n * 1e9`.
    foreach (secs; [10L, 30, 3600])
    {
        assert(scaleClock(secs * ns, ns, ns) == secs * ns);
        assert(scaleClock(secs * 10_000_000, 10_000_000, ns) == secs * ns);
        assert(scaleClock(secs * ns, ns, 10_000_000) == secs * 10_000_000);
    }
    assert(scaleClock(long.max, 10_000_000, ns) == long.max);
    assert(scaleClock(long.min, 10_000_000, ns) == -long.max);
    assert(saturatingAdd(long.max - 1, 5) == long.max);
    assert(saturatingAdd(long.min + 1, -5) == long.min);
}

unittest
{
    // A growing pause: short after work, doubling to the cap.
    uint p, cap = 128;
    uint[] seen;
    foreach (i; 0 .. 8) { p = nextSpinPause(p, cap, i == 0); seen ~= p; }
    assert(seen == [4, 8, 16, 32, 64, 128, 128, 128]);
    assert(nextSpinPause(128, cap, true) == 4, "work starts it again");
    assert(nextSpinPause(0, cap, false) == 4, "the first round ever is short");
    assert(nextSpinPause(100, 128, false) == 128 && nextSpinPause(512, 128, false) == 128,
        "never past the cap, even one the Director lowered");
    assert(nextSpinPause(0, 1, false) == 1 && nextSpinPause(1, 1, false) == 1 && nextSpinPause(1, 1, true) == 1);
    assert(nextSpinPause(0, 0, true) == 0 && nextSpinPause(0, 0, false) == 0);
    assert(nextSpinPause(3, 7, false) == 7 && nextSpinPause(2, 7, false) == 4);
    assert(nextSpinPause(uint.max / 2 + 1, uint.max, false) == uint.max, "no overflow at the top");
}

unittest
{
    long beat, next;
    cadenceGrid(5, 0, 10, beat, next);
    assert(beat == 0 && next == 10);
    cadenceGrid(10, 0, 10, beat, next);
    assert(beat == 10 && next == 20);
    cadenceGrid(25, 0, 10, beat, next);
    assert(beat == 20 && next == 30);
    cadenceGrid(3, 10, 10, beat, next);
    assert(beat == 10 && next == 10);
    cadenceGrid(7, 0, 0, beat, next);
    assert(beat == 7 && next == 7, "no period: now, twice");
}

unittest
{
    // The window is [at - lead, at + hold).
    assert(readinessAt(0, expectNone, 15, 3) == Readiness.none);
    assert(readinessAt(84, 100, 15, 3) == Readiness.park);
    assert(readinessAt(85, 100, 15, 3) == Readiness.poll);
    assert(readinessAt(100, 100, 15, 3) == Readiness.poll);
    assert(readinessAt(102, 100, 15, 3) == Readiness.poll);
    assert(readinessAt(103, 100, 15, 3) == Readiness.none, "the hold has run out");
    assert(readinessAt(100, 100, 0, 0) == Readiness.none, "no lead and no hold: no window");
    assert(readinessAt(50, 100, 0, 0) == Readiness.none, "and no park to the instant either");
    assert(readinessAt(50, 100, 0, 3) == Readiness.park && readinessAt(100, 100, 0, 3) == Readiness.poll,
        "a hold alone: wake at the instant, then poll");
    // Instants near the ends of the clock do not wrap.
    assert(readinessAt(0, long.max, 15, 3) == Readiness.park);
    assert(readinessAt(long.max - 1, long.max, 15, long.max) == Readiness.poll);
    assert(readinessAt(0, long.min + 1, long.max, 3) == Readiness.none);

    immutable a = monoNanos();
    immutable b = monoNanos();
    assert(b >= a && a > 0);
}

// ---- bins.d tests -----------------------------------------------------------

/// Two physical groups of two CPUs each; `excludeGroup1` puts group 1
/// outside the OS scope. `hybrid` makes CPU 1 of each group an E-core.
private const(PoolResolution) twoGroupPlan(bool excludeGroup1 = false, bool hybrid = false)
{
    LogicalProcessor[] procs;
    foreach (i; 0 .. 4)
    {
        LogicalProcessor p;
        p.lpIndex = cast(ushort) i;
        p.coreIndex = cast(ushort) i;
        p.llcIndex = cast(ushort)(i / 2);
        p.efficiencyClass = hybrid && i % 2 == 1 ? 0 : 1;
        p.affinityExcluded = excludeGroup1 && i >= 2;
        procs ~= p;
    }
    auto snap = assembleSnapshot("synthetic", procs, null, null, 2, 64,
        [GroupingSource.l3, GroupingSource.l3]);
    return resolvePool(snap, PoolOptions.init);
}

unittest
{
    struct C1 { int a; }
    struct C2 { int b; }

    auto plan = twoGroupPlan();
    auto n1 = new C1[](2);
    auto n2 = new C2[](2);
    n1[0].a = 10;
    n1[1].a = 11;
    n2[0].b = 20;
    n2[1].b = 21;
    install(n1, plan);
    install(n2, plan);
    scope (exit)
    {
        uninstall!C1();
        uninstall!C2();
    }

    assert(home!C1() is null);
    assert(home!C2() is null);

    WorkerSelf w0;
    w0.llcIndex = 0;
    w0.numaIndex = 0;
    w0.numaLlcCount = 2;
    w0.numaLlcs[0] = 0;
    w0.numaLlcs[1] = 1;

    WorkerSelf w1 = w0;
    w1.llcIndex = 1;
    w1.numaLlcs[0] = 1;
    w1.numaLlcs[1] = 0;
    w1.numaLlcCount = 2;

    setCurrentWorker(&w0);
    assert(home!C1() !is null && home!C1().a == 10);
    assert(home!C2() !is null && home!C2().b == 20);
    setCurrentWorker(&w1);
    assert(home!C1().a == 11);
    assert(home!C2().b == 21);
    setCurrentWorker(null);
    assert(home!C1() is null);

    assert(setLabel!C1(at!C1(0), "alpha"));
    assert(setLabel!C1(cast(ushort) 1, 7));
    assert(setLabel!C2(at!C2(0), "beta"));

    setCurrentWorker(&w0);
    assert(search!(C1, string)("alpha") is at!C1(0));
    assert(search!(C1, int)(7) is at!C1(1));
    assert(search!(C2, string)("beta") is at!C2(0));
    assert(search!(C1, string)("nope") is null);

    WorkerSelf only0 = w0;
    only0.numaLlcCount = 1;
    only0.numaLlcs[0] = 0;
    setCurrentWorker(&only0);
    assert(search!(C1, string)("alpha") is at!C1(0));
    assert(search!(C1, int)(7) is null, "label on LLC 1 is outside this worker's NUMA view");

    setCurrentWorker(null);
    assert(search!(C1, int)(7) is at!C1(1), "no worker: search scans the whole set");
}

unittest
{
    // B1: a compacted table (accepted groups only) is rejected.
    static final class Bin { int g; this(int g) { this.g = g; } }
    auto plan = twoGroupPlan(true);
    assert(plan.physicalGroupCount == 2 && plan.acceptedGroupCount == 1);
    bool threw;
    try
        install([new Bin(0)], plan);
    catch (Exception e)
        threw = true;
    assert(threw, "a compacted table must not install");
    assert(at!Bin(0) is null);

    // B2: null is fine for a rejected group, not for an accepted one.
    install([new Bin(0), null], plan);
    scope (exit) uninstall!Bin();
    assert(binStaffed!Bin(0) && !binStaffed!Bin(1));
    assert(!binStaffed!Bin(7));
    threw = false;
    try
        install([null, new Bin(1)], plan);
    catch (Exception e)
    {
        threw = true;
        import std.algorithm.searching : canFind;
        assert(e.msg.canFind("accepted groups: 0"));
    }
    assert(threw, "a null slot for an accepted group must not install");
}

unittest
{
    // B3: makeBins calls `make` once per physical group with its disposition.
    auto plan = twoGroupPlan(true);
    ushort[] seen;
    auto bins = makeBins!int(plan, (ref const GroupDisposition g) {
        seen ~= g.llcIndex;
        if (g.llcIndex == 1)
            assert(!g.isAccepted && g.common == Reject.osExcluded && g.physical == 2);
        else
            assert(g.isAccepted && g.accepted == 2);
        return g.isAccepted ? 100 + g.llcIndex : -1;
    });
    assert(seen == [ushort(0), 1]);
    assert(bins == [100, -1]);
}

unittest
{
    // B4: the table is keyed by physical group, so a worker in group 1 finds
    // slot 1 even when group 0 has no workers.
    static final class Bin { int g; this(int g) { this.g = g; } }
    LogicalProcessor[] procs;
    foreach (i; 0 .. 4)
    {
        LogicalProcessor p;
        p.lpIndex = cast(ushort) i;
        p.coreIndex = cast(ushort) i;
        p.llcIndex = cast(ushort)(i / 2);
        p.affinityExcluded = i < 2;
        procs ~= p;
    }
    auto snap = assembleSnapshot("synthetic", procs, null, null, 2, 64,
        [GroupingSource.l3, GroupingSource.l3]);
    auto plan = resolvePool(snap, PoolOptions.init);
    install(makeBins!Bin(plan, (ref const GroupDisposition g) =>
        g.isAccepted ? new Bin(g.llcIndex) : null), plan);
    scope (exit) uninstall!Bin();

    WorkerSelf w;
    w.llcIndex = 1;
    setCurrentWorker(&w);
    scope (exit) setCurrentWorker(null);
    assert(home!Bin() !is null && (*home!Bin()).g == 1);
}

// ---- pool.d tests -----------------------------------------------------------

private PoolResolution resolveTest(ref const TopologySnapshot snap, PoolOptions opt)
{
    return resolvePool(snap, opt);
}

unittest
{
    TopologySnapshot snap;
    snap.classCount = 1;
    snap.maxEfficiencyClass = 0;
    LogicalProcessor a, b, c;
    a.group = 0; a.lpIndex = 0;
    b.group = 1; b.lpIndex = 0;
    c.group = 1; c.lpIndex = 1;
    snap.processors = [a, b, c];

    PoolOptions all;
    auto got = resolveTest(snap, all);
    assert(got.processorsIn(0) == [ProcessorId(0, 0), ProcessorId(1, 0), ProcessorId(1, 1)]);
    assert(got.workerCount == 2, "three CPUs: one is left unstaffed");

    PoolOptions byId;
    byId.processors = [ProcessorId(1, 0)];
    got = resolveTest(snap, byId);
    assert(got.processorsIn(0) == [ProcessorId(1, 0)] && got.workerCount == 1);
    assert(got[ProcessorId(0, 0)].reasons == Reject.notRequested);
    assert(got[ProcessorId(1, 1)].reasons == Reject.notRequested);
    assert(got.requests.length == 1 && got.requests[0].accepted);

    // An explicit count is taken exactly, and may staff every CPU.
    PoolOptions exact;
    exact.workers = 3;
    got = resolveTest(snap, exact);
    assert(got.workerCount == 3 && got.sets[0].unstaffed == 0);
    exact.workers = 1;
    got = resolveTest(snap, exact);
    assert(got.workerCount == 1 && got.processorsIn(0).length == 3, "fewer workers, the same set");
    // More than the accepted CPUs: the preview shows what fits, start refuses.
    exact.workers = 4;
    got = resolveTest(snap, exact);
    assert(got.workerCount == 3);
}

unittest
{
    TopologySnapshot snap;
    snap.classCount = 1;
    LogicalProcessor live, parked, offline;
    live.lpIndex = 0;
    parked.lpIndex = 1;
    parked.parkedAtDiscovery = true;
    offline.lpIndex = 2;
    offline.offlineAtDiscovery = true;
    snap.processors = [live, parked, offline];

    PoolOptions opt;
    auto got = resolveTest(snap, opt);
    assert(got.processorsIn(0) == [ProcessorId(0, 0), ProcessorId(0, 1)] && got.workerCount == 2,
        "parking is informational; offline is skipped");
    assert(got[ProcessorId(0, 1)].osParked && got[ProcessorId(0, 1)].accepted);
    assert(got[ProcessorId(0, 2)].reasons == Reject.offline);
}

unittest
{
    TopologySnapshot snap;
    snap.classCount = 1;
    LogicalProcessor allowed, excluded;
    allowed.lpIndex = 0;
    excluded.lpIndex = 1;
    excluded.affinityExcluded = true;
    snap.processors = [allowed, excluded];

    PoolOptions opt;
    auto res = resolveTest(snap, opt);
    assert(res.processorsIn(0) == [ProcessorId(0, 0)] && res.workerCount == 1);
    assert(res[ProcessorId(0, 1)].reasons == Reject.osExcluded);
    opt.processors = [ProcessorId(0, 1)];
    res = resolveTest(snap, opt);
    assert(res.workers.length == 0 && res.sets.length == 0);
    assert(res[ProcessorId(0, 0)].reasons == Reject.notRequested);
    assert(res[ProcessorId(0, 1)].reasons == Reject.osExcluded,
        "an explicitly listed CPU outside the OS scope stays excluded");
    opt.processors = [ProcessorId(0, 0), ProcessorId(0, 1)];
    res = resolveTest(snap, opt);
    assert(res.processorsIn(0) == [ProcessorId(0, 0)] && res.workerCount == 1);
    assert(res.requests[0].accepted && res.requests[1].known && !res.requests[1].accepted);
}

shared int gDirTicks;

unittest
{
    // An Error after workers are spawned still stops and joins them; the
    // pool is not left started and a new pool can start.
    PoolOptions opt;
    opt.processors = [ProcessorId(0, 0)];
    auto pool = new CacheAwarePool(opt);
    gInjectStartError = true;
    // Disarm even if start fails before the injection point.
    scope (exit) gInjectStartError = false;
    bool caught;
    try
        pool.start();
    catch (Error e)
        caught = e.msg == "threadpool: injected start Error";
    assert(caught);
    assert(atomicLoad(gRunning) == 0 && gLivePool is null && !pool.stopRequested);
    auto again = new CacheAwarePool(opt);
    again.start();
    again.shutdown();
}

extern (D) bool directorTestBody(WorkerSelf*) @nogc nothrow
{
    atomicFetchAdd(gDirTicks, 1);
    return false;
}

unittest
{
    atomicStore(gDirTicks, 0);
    PoolOptions opt;
    opt.workerBody = &directorTestBody;
    opt.processors = [ProcessorId(0, 0)];
    auto pool = new CacheAwarePool(opt);
    assert(pool.resolution is null);
    auto preview = pool.resolve();
    pool.start();
    scope (exit) pool.shutdown();
    assert(pool.workerCount >= 1);
    assert(pool.resolution.started);
    assert(pool.resolution.sameSelection(preview));
    assert(pool.resolution.workers[0].start == StartState.placed);

    auto d = pool.director();
    // The single-owner handle is move-only: a copy (explicit, by-value
    // parameter, or through a range algorithm) must not compile; an
    // explicit move transfers and empties the source.
    static assert(!__traits(compiles, { auto copy = d; }));
    static assert(!__traits(compiles,
    {
        void takesByValue(Director taken) {}
        takesByValue(d);
    }));
    static assert(__traits(compiles, { auto moved = move(d); }));
    d.spin(8);
    bool second;
    try
        cast(void) pool.director();
    catch (Exception)
        second = true;
    assert(second, "second director() must fail while one is held");

    auto d2 = move(d);
    d2.wait();
    bool dead;
    try
        d.spin();
    catch (Exception)
        dead = true;
    assert(dead, "moved-from director must not apply policy");

    d2.all.label("drain");
    d2.all.number(3);
    assert(d2.labeled("drain").count == 1 && d2.numbered(4).count == 0);
    assert(d2.take(0).count == 0 && d2.skip(1).count == 0 && d2.skip(0).take(5).count == 1);
    d2.labeled("drain").spin(4);
    d2.numbered(3).wait();
    d2.llc(0).signal();
    pool.wakeAll();

    foreach (_; 0 .. 200)
    {
        if (atomicLoad(gDirTicks) > 0)
            break;
        Thread.sleep(msecs(5));
    }
    assert(atomicLoad(gDirTicks) > 0, "worker body never ran");
}

shared int gLlcWakeTicks;
shared int gLlcWakeGroup = -1;

extern (D) bool llcWakeTestBody(WorkerSelf* w) @nogc nothrow
{
    atomicStore(gLlcWakeGroup, cast(int) w.llcIndex);
    atomicFetchAdd(gLlcWakeTicks, 1);
    return false;
}

unittest
{
    atomicStore(gLlcWakeTicks, 0);
    PoolOptions opt;
    opt.workerBody = &llcWakeTestBody;
    opt.processors = [ProcessorId(0, 0)];
    auto pool = new CacheAwarePool(opt);
    pool.start();
    scope (exit) pool.shutdown();

    // Parked: the body ran and its final pre-park check, then nothing moved.
    int parked()
    {
        foreach (_; 0 .. 200)
        {
            immutable seen = atomicLoad(gLlcWakeTicks);
            Thread.sleep(msecs(20));
            if (seen >= 2 && atomicLoad(gLlcWakeTicks) == seen)
                return seen;
        }
        return -1;
    }

    immutable before = parked();
    if (before < 0)
    {
        pool.shutdown();
        assert(false, "worker never parked");
    }
    immutable group = cast(ushort) atomicLoad(gLlcWakeGroup);
    pool.wakeLlc(cast(ushort)(group + 1));
    Thread.sleep(msecs(20));
    immutable stayedParked = atomicLoad(gLlcWakeTicks) == before;
    pool.wakeLlc(group);
    foreach (_; 0 .. 200)
    {
        if (atomicLoad(gLlcWakeTicks) > before)
            break;
        Thread.sleep(msecs(5));
    }
    immutable woke = atomicLoad(gLlcWakeTicks) > before;
    // AssertError need not unwind the stack; stop the worker before asserting.
    pool.shutdown();
    assert(stayedParked, "wakeLlc woke a worker assigned to another group");
    assert(woke, "wakeLlc missed its group's worker");
}

shared int gManagedStarts;
shared int gManagedPumps;
shared int gManagedStops;
shared int gManagedPoolStopped;

void managedTestPoolStopped() nothrow
{
    assert(atomicLoad(gManagedStops) == atomicLoad(gManagedStarts));
    atomicFetchAdd(gManagedPoolStopped, 1);
}

void managedTestStart(WorkerSelf* w)
{
    auto state = new uint;
    *state = w.workerIndex;
    w.context = cast(void*) state;
    atomicFetchAdd(gManagedStarts, 1);
}

ManagedPumpResult managedTestPump(WorkerSelf* w)
{
    assert(w.context !is null);
    atomicFetchAdd(gManagedPumps, 1);
    throw new Exception("managed pump failure");
}

void managedTestStop(WorkerSelf* w)
{
    assert(w.context !is null);
    assert(*cast(uint*) w.context == w.workerIndex);
    atomicFetchAdd(gManagedStops, 1);
}

ManagedPumpResult managedTlsFailure(WorkerSelf*)
{
    import core.exception : onAssertErrorMsg;
    onAssertErrorMsg("pump.d", 31, "managed TLS failure");
    return ManagedPumpResult.idle();
}

void managedTlsStop(WorkerSelf*)
{
    import core.exception : onAssertErrorMsg;
    // Overwrites the same TLS Error before this worker even exits.
    onAssertErrorMsg("stop.d", 47, "later stop failure");
}

unittest
{
    PoolOptions opt;
    opt.processors = [ProcessorId(0, 0)];
    opt.managedWorker = ManagedWorkerHooks(null, &managedTlsFailure, &managedTlsStop, null);
    auto pool = new CacheAwarePool(opt);
    pool.start();
    foreach (_; 0 .. 200)
    {
        if (pool.stopRequested) break;
        Thread.sleep(msecs(5));
    }
    pool.shutdown();
    auto failures = pool.workerFailures();
    assert(failures.length == 1);
    auto failure = cast(WorkerFailure!Error) failures[0];
    assert(failure !is null && failure.msg == "managed TLS failure");
    assert(failure.file == "pump.d" && failure.line == 31);
    assert(failure.sourceType == "core.exception.AssertError");
}

unittest
{
    atomicStore(gManagedStarts, 0);
    atomicStore(gManagedPumps, 0);
    atomicStore(gManagedStops, 0);
    atomicStore(gManagedPoolStopped, 0);
    PoolOptions opt;
    opt.processors = [ProcessorId(0, 0)];
    opt.managedWorker = ManagedWorkerHooks(
        &managedTestStart, &managedTestPump, &managedTestStop,
        &managedTestPoolStopped);
    auto pool = new CacheAwarePool(opt);
    pool.start();
    foreach (_; 0 .. 200)
    {
        if (atomicLoad(gManagedStops) != 0)
            break;
        Thread.sleep(msecs(5));
    }
    pool.shutdown();

    assert(atomicLoad(gManagedPoolStopped) == 1,
        "poolStopped runs once, after every worker has joined");
    assert(atomicLoad(gManagedStarts) == 1);
    assert(atomicLoad(gManagedPumps) == 1);
    assert(atomicLoad(gManagedStops) == 1,
        "managed stop must follow a successful start exactly once");
    auto failures = pool.workerFailures();
    assert(failures.length == 1);
    assert(failures[0].msg == "managed pump failure");
}

unittest
{
    auto saved = gWorkers;
    scope (exit) gWorkers = saved;
    gWorkers = new WorkerRec[6];
    foreach (ref rec; gWorkers)
    {
        rec.label = "selected";
        rec.hasNumber = true;
        rec.number = 7;
    }
    gWorkers[1].llcIndex = 2;
    gWorkers[2].llcIndex = 1;
    gWorkers[3].label = "other";
    gWorkers[4].number = 8;
    gWorkers[5].hasNumber = false;
    auto pool = new CacheAwarePool(PoolOptions.init);
    pool.directorHeld = true;
    Selection all;
    all.pool = pool;
    auto selected = all.llc(0).labeled("selected").numbered(7);
    auto rec = &gWorkers[0];
    selected.spin(11);
    assert(atomicLoad(rec.spinIters) == 11 && atomicLoad(rec.kind) == IdleKind.spin);
    selected.sleep(msecs(-1));
    assert(atomicLoad(rec.sleepNs) == 0);
    selected.sleep(msecs(2));
    assert(atomicLoad(rec.sleepNs) == 2_000_000 && atomicLoad(rec.kind) == IdleKind.sleep);
    selected.wait();
    assert(atomicLoad(rec.kind) == IdleKind.wait);
    // spin, sleep, sleep and wait each bump the epoch.
    enum expectedEpoch = 4;

    // expect stores the instant in ticks; readiness, the lead and the hold.
    assert(atomicLoad(rec.expectTicks) == expectNone);
    immutable soon = monoNanos() + 5_000_000_000;
    selected.expect(soon);
    assert(atomicLoad(rec.expectTicks) == scaleClock(soon, 1_000_000_000L, MonoTime.ticksPerSecond));
    assert(atomicLoad(gWorkers[1].expectTicks) == expectNone, "only the selected workers");
    selected.readiness(700, 90);
    assert(atomicLoad(rec.leadTicks) == microsToTicks(700) && atomicLoad(rec.holdTicks) == microsToTicks(90));
    selected.expectNothing();
    assert(atomicLoad(rec.expectTicks) == expectNone);
    // timing sums the selection's records, and reset asks each worker to clear.
    auto savedTiming = gTiming;
    scope (exit) gTiming = savedTiming;
    gTiming = new WorkerTiming[](gWorkers.length);
    atomicStore(gTiming[0].windows, 3UL);
    atomicStore(gTiming[1].windows, 5UL);
    assert(selected.timing().windows == 3 && selected.timing().workers == 1);
    assert(all.timing().windows == 8 && all.timing().workers == 6);
    selected.resetTiming();
    assert(atomicLoad(rec.timingEpoch) == 1 && atomicLoad(gWorkers[1].timingEpoch) == 0);
    assert(atomicLoad(rec.epoch) == expectedEpoch);
    selected.signal();
    assert(atomicLoad(rec.epoch) == expectedEpoch);
    foreach (ref excluded; gWorkers[1 .. $])
        assert(atomicLoad(excluded.epoch) == 0 && atomicLoad(excluded.kind) == IdleKind.wait);
    all.llc(2).spin();
    assert(atomicLoad(gWorkers[1].spinIters) == pool.options.spinIters);
    assert(atomicLoad(gWorkers[1].epoch) == 1);
    assert(!all.llc(1).llc(0).labeled("other").matches(*rec));

    // Spans past long.max / ticksPerSecond nanoseconds (~9.2 s on POSIX) wrapped.
    selected.sleep(seconds(30));
    assert(atomicLoad(rec.sleepNs) == 30_000_000_000UL);
}

// ---- groups.d cross-group stealing lapping stress test ----------------------

private shared ulong gStealLapRan;
private shared ulong gStealLapStolen0;
private shared ulong gStealLapStolen1;

private extern (C) void stealLapCb(const(ulong)* body, size_t len) @nogc nothrow @system
{
    assert(len == 64);
    immutable ownerGroup = body[0];
    atomicOp!"+="(gStealLapRan, 1UL);
    if (auto w = currentWorker())
    {
        if (ownerGroup == 0 && w.llcIndex != 0)
            atomicOp!"+="(gStealLapStolen0, 1UL);
        else if (ownerGroup == 1 && w.llcIndex != 1)
            atomicOp!"+="(gStealLapStolen1, 1UL);
    }
}

unittest
{
    // Two 2 MiB Farms with concurrent producers actively lapping both rings
    // (3+ laps each) while two group workers drain their home Farm and steal
    // across groups via `stealRemoteFarm`. Runs on every host, including 1-LLC.
    import antfarm;
    import threadpool.groups : GroupSlot, gAllowCrossGroupSteal, gFarms, gStealEpoch,
        stealRemoteFarm;
    import threadpool.worker : gRunFlag;

    auto f0 = AntFarm.create(2, 8, 4, 0, 0, 4, 4096);
    auto f1 = AntFarm.create(2, 8, 4, 0, 0, 4, 4096);
    scope (exit) { f0.destroy(); f1.destroy(); }

    // Build a 2-LLC synthetic snapshot so the GroupSlot bin registry has 2 slots.
    LogicalProcessor[] procs;
    foreach (ushort i; 0 .. 4)
    {
        LogicalProcessor p;
        p.lpIndex = i;
        p.coreIndex = i;
        p.llcIndex = i < 2 ? 0 : 1;
        procs ~= p;
    }
    auto snap = assembleSnapshot("synthetic", procs, null, null, 2, 64,
        [GroupingSource.l3, GroupingSource.l3]);
    auto res = resolvePool(snap, PoolOptions.init);

    auto slots = [GroupSlot(f0, 0, 0), GroupSlot(f1, 1, 1)];
    install(slots, res);
    scope (exit) uninstall!GroupSlot();

    auto savedFarms = gFarms;
    auto savedSteal = gAllowCrossGroupSteal;
    auto savedRun = atomicLoad(gRunFlag);
    gFarms = [f0, f1];
    gAllowCrossGroupSteal = true;
    atomicOp!"+="(gStealEpoch, 1UL);
    atomicStore(gRunFlag, 1);
    scope (exit)
    {
        atomicStore(gRunFlag, savedRun);
        gAllowCrossGroupSteal = savedSteal;
        gFarms = savedFarms;
    }

    atomicStore(gStealLapRan, 0UL);
    atomicStore(gStealLapStolen0, 0UL);
    atomicStore(gStealLapStolen1, 0UL);

    // 14,000 payloads x 64 ulongs = 896,000 ulongs (~7 MiB) > 3.5 laps of a 2 MiB ring.
    enum ulong perFarm = 14_000;
    enum size_t batch = 16;
    shared bool done;

    // Two worker threads (group 0 pauses intermittently to force heavy remote stealing).
    auto w0 = new Thread({
        WorkerSelf self;
        self.workerIndex = 0;
        self.llcIndex = 0;
        setCurrentWorker(&self);
        scope (exit) setCurrentWorker(null);
        ConsumerView view;
        assert(view.subscribe(f0) >= 0);
        scope (exit) view.unsubscribe();
        uint tick;
        while (!atomicLoad!(MemoryOrder.acq)(done))
        {
            if ((++tick & 7) == 0)
            {
                // Yield briefly so group 1 steals from farm 0 while producer laps it.
                Thread.yield();
                continue;
            }
            if (!view.consumeNext() && !stealRemoteFarm(&self))
                Thread.yield();
        }
        while (view.consumeNext() || stealRemoteFarm(&self)) {}
    });

    auto w1 = new Thread({
        WorkerSelf self;
        self.workerIndex = 1;
        self.llcIndex = 1;
        setCurrentWorker(&self);
        scope (exit) setCurrentWorker(null);
        ConsumerView view;
        assert(view.subscribe(f1) >= 0);
        scope (exit) view.unsubscribe();
        while (!atomicLoad!(MemoryOrder.acq)(done))
        {
            if (!view.consumeNext() && !stealRemoteFarm(&self))
                Thread.yield();
        }
        while (view.consumeNext() || stealRemoteFarm(&self)) {}
    });

    w0.start();
    w1.start();

    void produceAll(AntFarm* farm, ulong groupTag)
    {
        auto tok = farm.registerProducer(Tier.small);
        assert(tok.valid);
        scope (exit) farm.unregisterProducer(tok);
        ulong[64][batch] storage;
        PayloadBody[batch] slices;
        foreach (i; 0 .. batch)
        {
            storage[i][] = groupTag;
            slices[i] = storage[i][];
        }
        ulong sent;
        while (sent < perFarm)
        {
            immutable todo = cast(size_t)(perFarm - sent < batch ? perFarm - sent : batch);
            auto range = broadcastPayloads(&stealLapCb, slices[0 .. todo], 64);
            immutable w = farm.write(range, tok);
            if (w == 0) { Thread.yield(); continue; }
            sent += w;
        }
    }

    auto p0 = new Thread({ produceAll(f0, 0); });
    auto p1 = new Thread({ produceAll(f1, 1); });
    p0.start();
    p1.start();
    p0.join();
    p1.join();

    auto deadline = MonoTime.currTime + 15.seconds;
    while (atomicLoad!(MemoryOrder.acq)(gStealLapRan) < perFarm * 2 && MonoTime.currTime < deadline)
        Thread.sleep(msecs(1));
    assert(atomicLoad(gStealLapRan) == perFarm * 2,
        "all lapping payloads across both Farms completed");
    assert(atomicLoad(gStealLapStolen0) > 0, "group 1 stole payloads from farm 0");

    // Once idle, every temporary stolen view must have unsubscribed (Cf == 1 local worker).
    Thread.sleep(msecs(5));
    assert(atomicLoad(f0.Cf) == 1 && atomicLoad(f1.Cf) == 1,
        "temporary stolen views unsubscribed on leave");

    atomicStore!(MemoryOrder.rel)(done, true);
    w0.join();
    w1.join();
    assert(atomicLoad(f0.Cf) == 0 && atomicLoad(f1.Cf) == 0);
}

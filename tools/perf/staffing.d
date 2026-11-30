module staffing;

// Staffing instrument: one cell of a matrix over which processors a pool's
// workers may use and how many workers there are. tools/perf/staffing_matrix.py
// runs the cells and collects the RESULT lines.
//
//   staffing tick <set> <workers> <units> <seconds> [key=value ...]
//   staffing sat  <set> <workers> <seconds> [key=value ...]
//   staffing calib [key=value ...]
//
// <set> is the processors the workers are held to with one affinity mask:
//   free    no mask               p      the first processor of each P-core
//   p+smt   every P processor     p+e    the first of each P-core and the E-cores
//   e       the E-cores           all    every processor, masked
// Keys: via=self|group  lead=<us>  hold=<us>  iters=<n>  streams=<n>  wake=0|1
//       warm=<s>  cool=<us>  cooltol=<ratio>  coolmax=<s>  hz=<n>
//       qos=high|eco|unchanged
//
// `via=self` (the default) starts the pool unconfined with no filter and has
// each worker set the mask on itself, so a cell may have more workers than
// its set has processors, which the pool refuses. `via=group` uses the
// pool's own `WorkerPlacement.group` with the filters that give the set, as
// a check that the two are the same thing to the OS.
//
// `tick`: a publisher thread, unconfined, publishes <units> units of work at
// each instant of a 240 Hz grid, having told every worker to expect it
// (`Selection.expect`), wakes the pool as a host does on publication, and
// spins until the burst is done. `sat`: every worker runs units without
// pause and nothing else runs. `calib`: one unit's time on pinned threads,
// alone and in company.
//
// Windows and Linux, one processor group, at most 64 processors.

import core.atomic;
import core.thread : Thread;
import core.time : msecs;
import std.algorithm : sort;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.stdio : stdout, writefln, writeln;
import std.string : indexOf;

import threadpool;

enum Kind : ubyte { pPrimary, pSibling, eCore }
static immutable string[3] kindNames = ["P", "S", "E"];

// ---- OS ----

version (Windows)
{
    extern (Windows) nothrow @nogc
    {
        void* GetCurrentThread();
        void* GetCurrentProcess();
        size_t SetThreadAffinityMask(void* thread, size_t mask);
        int GetProcessAffinityMask(void* process, size_t* processMask, size_t* systemMask);
        uint GetCurrentProcessorNumber();
        int GetProcessTimes(void* process, ulong* creation, ulong* exit, ulong* kernel, ulong* user);
        int NtQueryTimerResolution(uint* minimum, uint* maximum, uint* current);
    }
    pragma(lib, "ntdll");

    uint currentCpu() nothrow @nogc { return GetCurrentProcessorNumber(); }

    ulong processMask() nothrow @nogc
    {
        size_t proc, sys;
        return GetProcessAffinityMask(GetCurrentProcess(), &proc, &sys) ? proc : 0;
    }

    /// Set the calling thread's affinity. Returns what the OS then reports, 0 on failure.
    ulong setAffinity(ulong mask) nothrow @nogc
    {
        if (SetThreadAffinityMask(GetCurrentThread(), cast(size_t) mask) == 0) return 0;
        return SetThreadAffinityMask(GetCurrentThread(), cast(size_t) mask);
    }

    /// The calling thread's affinity, left as it was. 0 on failure.
    ulong getAffinity() nothrow @nogc
    {
        immutable all = processMask();
        if (all == 0) return 0;
        immutable prev = SetThreadAffinityMask(GetCurrentThread(), cast(size_t) all);
        if (prev == 0) return 0;
        SetThreadAffinityMask(GetCurrentThread(), prev);
        return prev;
    }

    /// CPU time of the whole process, user and kernel, in seconds.
    double processCpuSeconds() nothrow @nogc
    {
        ulong c, e, k, u;
        if (!GetProcessTimes(GetCurrentProcess(), &c, &e, &k, &u)) return 0;
        return (k + u) * 1e-7;
    }

    /// The system timer period in units of 100 ns, as the kernel reports it now.
    uint timerPeriod100ns() nothrow @nogc
    {
        uint mn, mx, cur;
        NtQueryTimerResolution(&mn, &mx, &cur);
        return cur;
    }
}
else version (linux)
{
    import core.sys.linux.sched : CPU_ISSET, CPU_SET, cpu_set_t, sched_getaffinity, sched_getcpu,
        sched_setaffinity;
    import core.sys.posix.time : clock_gettime, timespec;

    uint currentCpu() nothrow @nogc { return cast(uint) sched_getcpu(); }

    ulong getAffinity() nothrow @nogc
    {
        cpu_set_t set;
        if (sched_getaffinity(0, set.sizeof, &set) != 0) return 0;
        ulong mask;
        foreach (i; 0 .. 64)
            if (CPU_ISSET(i, &set)) mask |= 1UL << i;
        return mask;
    }

    __gshared ulong gProcessMask;
    ulong processMask() nothrow @nogc { return gProcessMask; }

    ulong setAffinity(ulong mask) nothrow @nogc
    {
        cpu_set_t set;
        foreach (i; 0 .. 64)
            if ((mask >> i) & 1) CPU_SET(i, &set);
        if (sched_setaffinity(0, set.sizeof, &set) != 0) return 0;
        return getAffinity();
    }

    double processCpuSeconds() nothrow @nogc
    {
        import core.sys.linux.time : CLOCK_PROCESS_CPUTIME_ID;
        timespec ts;
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts);
        return ts.tv_sec + ts.tv_nsec * 1e-9;
    }

    uint timerPeriod100ns() nothrow @nogc { return 0; }
}
else
    static assert(0, "staffing: Windows or Linux");

// ---- the unit of work ----

enum bufWords = 2048; // 16 KiB: inside the L1 data cache of a P-core and of an E-core

/// One unit: `iters` rounds of `N` independent xorshift streams, each with a
/// load from and a store to a buffer the thread owns. Fixed work, so its
/// duration is the speed of the processor it ran on. More streams fill more
/// of a core's width, which leaves less for a sibling processor to use.
pragma(inline, false)
ulong unitOf(uint N)(ref ulong[bufWords] a, ulong seed, uint iters) nothrow @nogc
{
    ulong[N] x;
    ulong[N] acc;
    foreach (j; 0 .. N) x[j] = (seed + j) * 0x9E37_79B9_7F4A_7C15UL | 1;
    foreach (i; 0 .. iters)
    {
        static foreach (j; 0 .. N)
        {
            x[j] ^= x[j] << 13; x[j] ^= x[j] >> 7; x[j] ^= x[j] << 17;
            acc[j] += a[cast(size_t)(x[j] >> 53)];
            a[cast(size_t)((x[j] >> 21) & (bufWords - 1))] = acc[j] ^ x[j];
        }
    }
    ulong r;
    foreach (j; 0 .. N) r += acc[j];
    return r;
}

__gshared uint gStreams = 3;
__gshared bool gQuick;

ulong unit(ref ulong[bufWords] a, ulong seed, uint iters) nothrow @nogc
{
    switch (gStreams)
    {
        case 1: return unitOf!1(a, seed, iters);
        case 2: return unitOf!2(a, seed, iters);
        case 3: return unitOf!3(a, seed, iters);
        case 5: return unitOf!5(a, seed, iters);
        case 6: return unitOf!6(a, seed, iters);
        case 4: return unitOf!4(a, seed, iters);
        case 8: return unitOf!8(a, seed, iters);
        default: assert(0);
    }
}

enum histMax = 4096; // unit durations in 1 us buckets; the last holds everything over

/// Upper bounds, in microseconds, of the first nine buckets of a worker's
/// first look at a burst after it was published; the tenth holds the rest.
static immutable uint[9] lookBoundsMicros = [5, 10, 25, 50, 100, 250, 500, 1_000, 2_000];

/// One worker's record of the units it ran. Its worker is the only writer.
struct WorkerStat
{
    ubyte[64] padBefore;
    ulong[3] units;      // by the kind of processor the unit started on
    ulong[3] nanos;
    ulong outside;       // units that started on a processor outside the set
    ulong[10] look;      // first look at each burst, by how long after its publication
    ulong worstLook;     // nanoseconds
    ulong missedBursts;  // bursts that came and went without a look
    ulong epoch;
    ulong affinity;      // what the OS reported after setup
    uint[histMax + 1][3] hist;
    ubyte[64] padAfter;
}

__gshared ubyte[64] gKindOfCpu;
__gshared ulong[3] gMaskOfKind;
__gshared ulong gSetMask;     // the cell's set; 0 = unconfined
__gshared bool gSelfConfine;  // each worker sets gSetMask on itself
__gshared uint gIters = 48_000; // about 100 us on a P-core alone with three streams
__gshared WorkerStat[] gStats;

shared long gPending;
shared ulong gDone, gTarget;
shared long gDoneAt;
shared bool gSat;
shared uint gSetup;
shared ulong gStatEpoch;
shared ulong gBurst;        // the number of the burst last published
shared long gPublishedAt;   // when, written before gBurst

WorkerStat* tlsStat;
ulong tlsBurst;
ulong[bufWords] tlsBuf;
ulong tlsSink;

/// The owning worker: start the record again if the publisher asked.
void freshen(WorkerStat* st) nothrow @nogc
{
    immutable epoch = atomicLoad!(MemoryOrder.raw)(gStatEpoch);
    if (st.epoch == epoch) return;
    st.units[] = 0;
    st.nanos[] = 0;
    st.outside = 0;
    st.look[] = 0;
    st.worstLook = 0;
    st.missedBursts = 0;
    foreach (ref h; st.hist) h[] = 0;
    st.epoch = epoch;
}

/// The worker's first look at burst `burst`: how long after its publication.
/// The pool's own record cannot say this once a unit of work takes more than
/// its 100 us threshold: it reads the clock after the body returns.
void noteLook(WorkerStat* st, ulong burst) nothrow @nogc
{
    freshen(st);
    immutable late = monoNanos() - atomicLoad(gPublishedAt);
    if (tlsBurst != 0 && burst > tlsBurst + 1) st.missedBursts += burst - tlsBurst - 1;
    tlsBurst = burst;
    immutable us = late / 1000;
    size_t b = lookBoundsMicros.length;
    foreach (i, bound; lookBoundsMicros)
        if (us < bound) { b = i; break; }
    st.look[b]++;
    if (late > 0 && cast(ulong) late > st.worstLook) st.worstLook = late;
}

void runUnit(WorkerStat* st) nothrow @nogc
{
    freshen(st);
    immutable cpu = currentCpu() & 63;
    immutable t0 = monoNanos();
    tlsSink += unit(tlsBuf, tlsSink + cast(ulong) t0, gIters);
    immutable dt = monoNanos() - t0;
    immutable kind = gKindOfCpu[cpu];
    st.units[kind]++;
    st.nanos[kind] += dt;
    auto us = dt / 1000;
    if (us > histMax) us = histMax;
    st.hist[kind][cast(size_t) us]++;
    if (gSetMask != 0 && ((gSetMask >> cpu) & 1) == 0) st.outside++;
}

/// The raw worker body: set up once, then take one unit of the burst if any is left.
bool workerBody(WorkerSelf* self) nothrow @nogc
{
    if (tlsStat is null)
    {
        tlsStat = &gStats[self.workerIndex];
        tlsStat.affinity = gSelfConfine && gSetMask != 0 ? setAffinity(gSetMask) : getAffinity();
        atomicFetchAdd(gSetup, 1);
    }
    if (atomicLoad!(MemoryOrder.raw)(gSat))
    {
        runUnit(tlsStat);
        return true;
    }
    immutable burst = atomicLoad!(MemoryOrder.raw)(gBurst);
    if (burst != tlsBurst) noteLook(tlsStat, burst);
    if (atomicLoad!(MemoryOrder.raw)(gPending) <= 0) return false;
    if (atomicFetchSub(gPending, 1) > 0)
    {
        // A unit taken is a burst published: look at it before running it.
        immutable now = atomicLoad(gBurst);
        if (now != tlsBurst) noteLook(tlsStat, now);
        runUnit(tlsStat);
        immutable done = atomicFetchAdd(gDone, 1) + 1;
        if (done == atomicLoad(gTarget)) atomicStore(gDoneAt, monoNanos());
        return true;
    }
    atomicFetchAdd(gPending, 1);
    return false;
}

void spinUntil(long atNanos) nothrow @nogc
{
    while (monoNanos() < atNanos) pause();
}

// ---- arguments, sets ----

struct Args
{
    string mode, set = "free", via = "self", qos = "high";
    uint workers, units;
    double seconds = 10, warm = 0.5, cool = 0, coolTol = 1.05, coolMax = 90;
    uint lead = defaultLeadMicros, hold = defaultHoldMicros, hz = 240;
    bool wake = true;
}

void keys(ref Args a, string[] rest)
{
    foreach (kv; rest)
    {
        immutable eq = kv.indexOf('=');
        enforce(eq > 0, "staffing: expected key=value, got " ~ kv);
        immutable k = kv[0 .. eq], v = kv[eq + 1 .. $];
        switch (k)
        {
            case "via": a.via = v; break;
            case "qos": a.qos = v; break;
            case "lead": a.lead = v.to!uint; break;
            case "hold": a.hold = v.to!uint; break;
            case "iters": gIters = v.to!uint; break;
            case "streams": gStreams = v.to!uint; break;
            case "quick": gQuick = v != "0"; break;
            case "wake": a.wake = v != "0"; break;
            case "warm": a.warm = v.to!double; break;
            case "cool": a.cool = v.to!double; break;
            case "cooltol": a.coolTol = v.to!double; break;
            case "coolmax": a.coolMax = v.to!double; break;
            case "hz": a.hz = v.to!uint; break;
            default: enforce(false, "staffing: unknown key " ~ k);
        }
    }
    enforce(a.via == "self" || a.via == "group", "staffing: via=self|group");
    enforce(a.qos == "high" || a.qos == "eco" || a.qos == "unchanged", "staffing: qos=high|eco|unchanged");
    enforce(gStreams >= 1 && gStreams <= 8 && gStreams != 7, "staffing: streams=1..6|8");
}

struct Machine
{
    ulong[3] maskOfKind;
    uint[3] countOfKind;
    ulong all;
    uint cores;
}

Machine machine()
{
    auto snap = CacheAwarePool.topology();
    enforce(snap.groupCount <= 1, "staffing: one processor group only");
    version (linux) gProcessMask = getAffinity();
    Machine m;
    foreach (ref p; snap.processors)
    {
        if (!snap.isEligible(p)) continue;
        enforce(p.lpIndex < 64, "staffing: at most 64 processors");
        immutable isE = snap.classCount > 1
            && tableClassIndex(p.efficiencyClass, snap.maxEfficiencyClass, snap.classCount) == classE;
        immutable kind = isE ? Kind.eCore : p.smtSibling ? Kind.pSibling : Kind.pPrimary;
        gKindOfCpu[p.lpIndex] = kind;
        m.maskOfKind[kind] |= 1UL << p.lpIndex;
        m.countOfKind[kind]++;
        m.all |= 1UL << p.lpIndex;
        if (kind != Kind.pSibling) m.cores++;
    }
    gMaskOfKind = m.maskOfKind;
    return m;
}

ulong setMask(ref const Machine m, string set)
{
    switch (set)
    {
        case "free": return 0;
        case "p": return m.maskOfKind[Kind.pPrimary];
        case "p+smt": return m.maskOfKind[Kind.pPrimary] | m.maskOfKind[Kind.pSibling];
        case "p+e": return m.maskOfKind[Kind.pPrimary] | m.maskOfKind[Kind.eCore];
        case "e": return m.maskOfKind[Kind.eCore];
        case "all": return m.all;
        default: enforce(false, "staffing: unknown set " ~ set); assert(0);
    }
}

uint bits(ulong v) { uint n; for (; v; v &= v - 1) n++; return n; }

// ---- statistics ----

long pct(const(long)[] sorted, double p)
{
    if (sorted.length == 0) return 0;
    auto i = cast(size_t)(p * (sorted.length - 1) + 0.5);
    return sorted[i >= sorted.length ? sorted.length - 1 : i];
}

string micros(long nanos) { return format("%.1f", nanos / 1000.0); }

/// Percentiles of the unit durations of one kind, summed over the workers, in microseconds.
string unitPcts(uint kind)
{
    auto h = new ulong[](histMax + 1);
    ulong n;
    foreach (ref st; gStats)
        foreach (i, c; st.hist[kind]) { h[i] += c; n += c; }
    if (n == 0) return "-";
    string s;
    foreach (p; [0.10, 0.50, 0.90])
    {
        immutable want = cast(ulong)(p * (n - 1));
        ulong seen;
        size_t at;
        foreach (i, c; h) { seen += c; if (seen > want) { at = i; break; } }
        s ~= (s.length ? "/" : "") ~ at.to!string;
    }
    return s;
}

string list(T)(const(T)[] v)
{
    string s;
    foreach (i, x; v) s ~= (i ? "," : "") ~ x.to!string;
    return s;
}

/// The median unit time, in microseconds, of the calling thread held to the
/// first processors of the P-cores: what the machine is doing for one thread
/// before a run. Leaves the thread's affinity as it found it.
double quietUnitMicros(ref const Machine m, uint samples = 60)
{
    immutable before = getAffinity();
    enforce(setAffinity(m.maskOfKind[Kind.pPrimary]) != 0, "staffing: could not hold the main thread to the P-cores");
    auto v = new long[](samples);
    foreach (ref d; v)
    {
        immutable t0 = monoNanos();
        tlsSink += unit(tlsBuf, tlsSink + cast(ulong) t0, gIters);
        d = monoNanos() - t0;
    }
    enforce(setAffinity(before) == before, "staffing: could not restore the main thread's affinity");
    sort(v);
    return v[$ / 2] / 1000.0;
}

/// Wait until one thread's unit time is back within `tol` of `cool`, or `maxSeconds` pass.
double coolDown(ref const Machine m, ref const Args a, out double waited)
{
    auto us = quietUnitMicros(m);
    immutable t0 = monoNanos();
    while (a.cool > 0 && us > a.cool * a.coolTol && (monoNanos() - t0) * 1e-9 < a.coolMax)
    {
        Thread.sleep(2000.msecs);
        us = quietUnitMicros(m);
    }
    waited = (monoNanos() - t0) * 1e-9;
    return us;
}

// ---- the pool of one cell ----

CacheAwarePool startPool(ref const Machine m, ref const Args a)
{
    gSetMask = setMask(m, a.set);
    gSelfConfine = a.via == "self";
    enforce(a.workers > 0, "staffing: workers");
    PoolOptions options;
    options.workerBody = &workerBody;
    options.workers = a.workers;
    options.qos = a.qos == "high" ? WorkerQos.high : a.qos == "eco" ? WorkerQos.eco : WorkerQos.unchanged;
    if (gSelfConfine)
        options.placement = WorkerPlacement.free;
    else
    {
        enforce(gSetMask != 0, "staffing: via=group needs a set");
        options.placement = WorkerPlacement.group;
        options.skipSmtSiblings = (gSetMask & m.maskOfKind[Kind.pSibling]) == 0;
        options.enableECores = (gSetMask & m.maskOfKind[Kind.eCore]) != 0;
        options.enablePCores = (gSetMask & m.maskOfKind[Kind.pPrimary]) != 0;
    }
    gStats = new WorkerStat[](a.workers);
    atomicStore(gSetup, 0u);
    atomicStore(gPending, 0L);
    atomicStore(gDone, 0UL);
    atomicStore(gTarget, 0UL);
    atomicStore(gDoneAt, 0L);
    atomicStore(gSat, false);
    atomicStore(gBurst, 0UL);
    auto pool = new CacheAwarePool(options);
    pool.start();
    enforce(pool.workerCount == a.workers, "staffing: the pool started another count");

    // Every worker has run its setup; the affinity each read back is the cell's.
    immutable deadline = monoNanos() + 10_000_000_000;
    while (atomicLoad(gSetup) < a.workers)
    {
        enforce(monoNanos() < deadline, "staffing: workers did not start");
        pool.wakeAll();
        Thread.sleep(1.msecs);
    }
    immutable want = gSetMask != 0 ? gSetMask : processMask();
    foreach (i, ref st; gStats)
        enforce(st.affinity == want, format("staffing: worker %s has affinity %x, the cell wants %x",
            i, st.affinity, want));
    if (!gSelfConfine)
    {
        ulong fromPool;
        foreach (ref set; pool.resolution.sets)
            foreach (id; set.processors) fromPool |= 1UL << id.lp;
        enforce(fromPool == gSetMask, "staffing: the pool's set is not the cell's");
    }
    return pool;
}

string lookFields()
{
    ulong[10] look;
    ulong worst, missed;
    foreach (ref st; gStats)
    {
        foreach (i, c; st.look) look[i] += c;
        if (st.worstLook > worst) worst = st.worstLook;
        missed += st.missedBursts;
    }
    return format("look=%s worstLookUs=%s missedBursts=%s", list(look[]), worst / 1000, missed);
}

string unitFields()
{
    ulong[3] units;
    ulong outside, wMin = ulong.max, wMax;
    foreach (ref st; gStats)
    {
        ulong mine;
        foreach (k; 0 .. 3) { units[k] += st.units[k]; mine += st.units[k]; }
        outside += st.outside;
        if (mine < wMin) wMin = mine;
        if (mine > wMax) wMax = mine;
    }
    enforce(outside == 0, format("staffing: %s units ran outside the set", outside));
    return format("unitsP=%s unitsS=%s unitsE=%s unitUsP=%s unitUsS=%s unitUsE=%s workerUnitsMin=%s workerUnitsMax=%s",
        units[0], units[1], units[2], unitPcts(0), unitPcts(1), unitPcts(2), wMin, wMax);
}

string cellFields(ref const Machine m, ref const Args a)
{
    return format("set=%s via=%s qos=%s setCpus=%s workers=%s iters=%s streams=%s", a.set, a.via, a.qos,
        gSetMask != 0 ? bits(gSetMask) : bits(m.all), a.workers, gIters, gStreams);
}

// ---- tick ----

void runTick(ref const Machine m, ref const Args a)
{
    double waited;
    immutable quiet = coolDown(m, a, waited);
    auto pool = startPool(m, a);
    scope (exit) pool.shutdown();
    auto director = pool.director();
    director.readiness(a.lead, a.hold);

    immutable long period = (1_000_000_000L + a.hz / 2) / a.hz;
    immutable long lead = a.lead * 1000L;
    immutable warmTicks = cast(size_t)(a.warm * a.hz);
    immutable ticks = cast(size_t)(a.seconds * a.hz);
    auto pubLate = new long[](ticks);
    auto span = new long[](ticks);
    auto work = new long[](ticks);
    ulong[3] pubKind;
    ulong overLead, overPeriod, skipped, cum;
    double cpu0 = 0, wall0 = 0;

    long at = monoNanos() + 20_000_000;
    director.expect(at);
    foreach (k; 0 .. warmTicks + ticks)
    {
        if (k == warmTicks)
        {
            director.resetTiming();
            atomicFetchAdd(gStatEpoch, 1);
            overLead = overPeriod = skipped = 0;
            cpu0 = processCpuSeconds();
            wall0 = monoNanos() * 1e-9;
        }
        spinUntil(at);
        immutable t0 = monoNanos();
        atomicStore(gDoneAt, 0L);
        cum += a.units;
        atomicStore(gTarget, cum);
        atomicStore(gPublishedAt, t0);
        atomicFetchAdd(gBurst, 1);
        atomicFetchAdd(gPending, cast(long) a.units); // the burst
        if (a.wake) pool.wakeAll();                   // as a host does on publication
        long next = at + period;
        director.expect(next);                        // when the next is due
        long done;
        immutable giveUp = t0 + 5_000_000_000;
        while ((done = atomicLoad!(MemoryOrder.raw)(gDoneAt)) == 0)
        {
            enforce(monoNanos() < giveUp, "staffing: a burst did not finish in 5 s");
            pause();
        }
        if (k >= warmTicks)
        {
            immutable i = k - warmTicks;
            pubLate[i] = t0 - at;
            span[i] = done - at;
            work[i] = done - t0;
            pubKind[gKindOfCpu[currentCpu() & 63]]++;
        }
        if (done > next - lead) overLead++;
        if (done >= next)
        {
            // The burst ran into the next instant. Take the first one still ahead.
            overPeriod++;
            immutable now = monoNanos();
            immutable n = (now - at) / period + 1;
            skipped += n - 1;
            next = at + n * period;
            director.expect(next);
        }
        at = next;
    }
    immutable cpu = processCpuSeconds() - cpu0;
    immutable wall = monoNanos() * 1e-9 - wall0;
    director.expectNothing();
    Thread.sleep(100.msecs); // each worker finishes its window and parks
    auto t = director.timing();

    sort(pubLate);
    sort(span);
    sort(work);
    writefln("RESULT mode=tick %s units=%s hz=%s lead=%s hold=%s wake=%s seconds=%.1f ticks=%s skipped=%s "
        ~ "timer100ns=%s quietUs=%.1f cooled=%.0f "
        ~ "pubLateUs=%s/%s/%s pubOnP=%s pubOnS=%s pubOnE=%s "
        ~ "spanUs=%s/%s/%s/%s/%s workUs=%s/%s/%s overLead=%s overPeriod=%s "
        ~ "windows=%s expected=%s ready=%s busy=%s parkedLate=%s missed=%s parkedLate1ms=%s worstParkedLateUs=%s "
        ~ "spinningLate=%s spinningLate1ms=%s worstSpinningLateUs=%s empty=%s "
        ~ "timedParks=%s parks=%s overshoot=%s worstOvershootUs=%s arrival=%s "
        ~ "%s %s cpuCores=%.2f",
        cellFields(m, a), a.units, a.hz, a.lead, a.hold, a.wake ? 1 : 0, wall, ticks, skipped,
        timerPeriod100ns(), quiet, waited,
        micros(pct(pubLate, 0.5)), micros(pct(pubLate, 0.99)), micros(pubLate[$ - 1]),
        pubKind[0], pubKind[1], pubKind[2],
        micros(pct(span, 0.5)), micros(pct(span, 0.9)), micros(pct(span, 0.99)), micros(pct(span, 0.999)),
        micros(span[$ - 1]),
        micros(pct(work, 0.5)), micros(pct(work, 0.99)), micros(work[$ - 1]), overLead, overPeriod,
        t.windows, ticks * a.workers, t.ready, t.busy, t.parkedLate, t.missedWindows, t.parkedLate1ms,
        t.worstParkedLateMicros, t.spinningLate, t.spinningLate1ms, t.worstSpinningLateMicros, t.emptyWindows,
        t.timedParks, t.parks, list(t.parkOvershoot[]), t.worstParkOvershootMicros, list(t.burstArrival[]),
        lookFields(), unitFields(), cpu / wall);
    stdout.flush();
}

// ---- saturated ----

void runSat(ref const Machine m, ref const Args a)
{
    double waited;
    immutable quiet = coolDown(m, a, waited);
    auto pool = startPool(m, a);
    scope (exit) pool.shutdown();

    static ulong total()
    {
        ulong n;
        foreach (ref st; gStats)
            foreach (k; 0 .. 3) n += st.units[k];
        return n;
    }

    atomicStore(gSat, true);
    pool.wakeAll();
    Thread.sleep((cast(long)(a.warm * 1000)).msecs);
    atomicFetchAdd(gStatEpoch, 1);
    Thread.sleep(30.msecs); // every worker has started a unit under the new epoch
    immutable c0 = total();
    immutable cpu0 = processCpuSeconds();
    immutable t0 = monoNanos();
    Thread.sleep((cast(long)(a.seconds * 1000)).msecs);
    immutable c1 = total();
    immutable cpu1 = processCpuSeconds();
    immutable t1 = monoNanos();
    atomicStore(gSat, false);
    Thread.sleep(50.msecs);

    immutable wall = (t1 - t0) * 1e-9;
    writefln("RESULT mode=sat %s seconds=%.1f timer100ns=%s quietUs=%.1f cooled=%.0f unitsPerSec=%.0f %s cpuCores=%.2f",
        cellFields(m, a), wall, timerPeriod100ns(), quiet, waited, (c1 - c0) / wall, unitFields(),
        (cpu1 - cpu0) / wall);
    stdout.flush();
}

// ---- calibration ----

shared int gCalPhase; // 0 warm, 1 record, 2 stop

final class CalThread : Thread
{
    ulong mask;
    uint cpu;
    long[] samples;
    size_t count;
    bool held;

    this(uint cpu)
    {
        this.cpu = cpu;
        this.mask = 1UL << cpu;
        samples = new long[](50_000);
        super(&run);
    }

    void run()
    {
        held = setAffinity(mask) == mask;
        while (atomicLoad(gCalPhase) < 2)
        {
            immutable t0 = monoNanos();
            tlsSink += unit(tlsBuf, tlsSink + cast(ulong) t0, gIters);
            immutable dt = monoNanos() - t0;
            if (atomicLoad(gCalPhase) == 1 && count < samples.length) samples[count++] = dt;
        }
    }
}

/// One scenario: a thread pinned to each processor of `mask`, all running units.
void calScenario(string name, ulong mask)
{
    CalThread[] threads;
    foreach (cpu; 0 .. 64)
        if ((mask >> cpu) & 1) threads ~= new CalThread(cpu);
    atomicStore(gCalPhase, 0);
    foreach (t; threads) t.start();
    Thread.sleep(150.msecs);
    atomicStore(gCalPhase, 1);
    immutable t0 = monoNanos();
    Thread.sleep(500.msecs);
    atomicStore(gCalPhase, 2);
    immutable wall = (monoNanos() - t0) * 1e-9;
    foreach (t; threads) t.join();

    long[][3] byKind;
    ulong total;
    foreach (t; threads)
    {
        enforce(t.held, "staffing: a calibration thread was not pinned");
        byKind[gKindOfCpu[t.cpu]] ~= t.samples[0 .. t.count];
        total += t.count;
    }
    string s;
    foreach (k; 0 .. 3)
    {
        if (byKind[k].length == 0) continue;
        sort(byKind[k]);
        long sum;
        foreach (d; byKind[k]) sum += d;
        s ~= format(" unitUs%s=%s/%s/%s/%s mean%s=%s", kindNames[k], micros(pct(byKind[k], 0.10)),
            micros(pct(byKind[k], 0.50)), micros(pct(byKind[k], 0.90)), micros(pct(byKind[k], 0.99)),
            kindNames[k], micros(sum / cast(long) byKind[k].length));
    }
    writefln("CALIB scen=%s threads=%s iters=%s streams=%s unitsPerSec=%.0f%s", name, threads.length, gIters,
        gStreams, total / wall, s);
    stdout.flush();
    Thread.sleep(1500.msecs);
}

void runCalib(ref const Machine m)
{
    static ulong lowest(ulong v, uint n = 1)
    {
        ulong r;
        for (; v && n; n--) { r |= v & -v; v &= v - 1; }
        return r;
    }
    immutable pp = m.maskOfKind[Kind.pPrimary], ps = m.maskOfKind[Kind.pSibling], e = m.maskOfKind[Kind.eCore];
    // The second P-core, where the system leaves fewer of its own threads than on the first.
    immutable onePrimary = lowest(pp & ~lowest(pp)) ? lowest(pp & ~lowest(pp)) : lowest(pp);
    calScenario("onePrimary", onePrimary);
    if (ps)
    {
        // Its sibling: the sibling processors follow the primaries in the same order.
        ulong p = pp, s = ps, sib;
        while (p)
        {
            if (lowest(p) == onePrimary) { sib = lowest(s); break; }
            p &= p - 1; s &= s - 1;
        }
        if (sib) calScenario("primaryAndSibling", onePrimary | sib);
    }
    if (e) calScenario("oneE", lowest(e));
    if (gQuick) return;
    calScenario("allPrimaries", pp);
    if (ps) calScenario("allP", pp | ps);
    if (e) calScenario("allE", e);
    if (e) calScenario("primariesAndE", pp | e);
    if (ps || e) calScenario("everything", m.all);
}

int main(string[] args)
{
    enforce(args.length >= 2, "staffing: tick|sat|calib ...");
    auto m = machine();
    Args a;
    a.mode = args[1];
    switch (a.mode)
    {
        case "calib":
            keys(a, args[2 .. $]);
            writefln("MACHINE cores=%s processors=%s P=%s S=%s E=%s maskP=%x maskS=%x maskE=%x timer100ns=%s",
                m.cores, bits(m.all), m.countOfKind[0], m.countOfKind[1], m.countOfKind[2],
                m.maskOfKind[0], m.maskOfKind[1], m.maskOfKind[2], timerPeriod100ns());
            runCalib(m);
            return 0;
        case "tick":
            enforce(args.length >= 6, "staffing tick <set> <workers> <units> <seconds>");
            a.set = args[2];
            a.workers = args[3].to!uint;
            a.units = args[4].to!uint;
            a.seconds = args[5].to!double;
            keys(a, args[6 .. $]);
            runTick(m, a);
            return 0;
        case "sat":
            enforce(args.length >= 5, "staffing sat <set> <workers> <seconds>");
            a.set = args[2];
            a.workers = args[3].to!uint;
            a.seconds = args[4].to!double;
            keys(a, args[5 .. $]);
            runSat(m, a);
            return 0;
        default:
            enforce(false, "staffing: tick|sat|calib");
            return 1;
    }
}

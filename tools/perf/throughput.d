/++
 + Synthetic throughput sweep for a 16 MiB Ant Farm.
 +
 +   make -C tools/perf run
 +   ./throughput --grid 8
 +   ldc2 -O2 -release -i -I../.. -I. throughput.d -of=throughput.exe
 +
 + Default mode searches topology, then payload/table shape, and prints a
 + ranked table. `--once` runs a single configuration (see README).
 + `--grid N` runs a single-phase small-producer grid (nb=0) across ns and
 + nc from 1 through N.
 + `--constant-header` replaces the PayloadEntry pool with the common-callback
 + write overload while keeping the same bodies, batches, and callbacks.
 + `--constant-callandlength` additionally supplies the uniform body length,
 + selecting arithmetic sizing without inspecting body fronts.
 + `--full-header-size` sizes the quota-fit check with the pre-compact
 + 16-word Callback, for runs against runtimes before SPEC 2f.
 + `--mixed-calls` alternates the PayloadEntry pool between two equivalent
 + callbacks, so every table has two Calls and is never uniform (SPEC 2g).
 +/
module throughput;

import antfarm;
import payload_common;
import perf_common : medianBy, parseUint, parseUlong;
import core.atomic;
import core.memory : GC;
import core.thread;
import core.time;
import core.stdc.stdio;
import core.stdc.stdlib : malloc, free, abort;

__gshared TlsCallCounter g_calls;
__gshared shared(int) g_stop;
__gshared shared(int) g_ready;
__gshared bool g_globalCount;   // --global-count: old one-global-atomic callback
__gshared bool g_fullHeaderSize; // --full-header-size: pre-compact singleton sizing
__gshared bool g_mixedCalls;     // --mixed-calls: two Calls per PayloadEntry table

extern(C) void benchCbLocal(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto b = bodyPtr[0 .. bodyWords];
    g_calls.countOne();
}

/// benchCbLocal's twin for --mixed-calls; a distinct function so tables that
/// alternate the two are not uniform.
extern(C) void benchCbLocalAlt(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto b = bodyPtr[0 .. bodyWords];
    g_calls.countOne();
}

extern(C) void benchCbGlobal(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto b = bodyPtr[0 .. bodyWords];
    g_calls.countGlobal();
}

struct Cfg
{
    ulong ln = 1UL << 21;
    uint k = 8;
    uint nc = 4;
    uint nb = 1;
    uint ns = 0;
    uint body = 16;
    uint batch = 80;
    ulong n = 16_000_000;
    ulong qb = 0;      // 0 → segCap
    ulong qs = 4096;
    uint avgCost = DEFAULT_AVG_COST;  // chunk hint: MAX_CHUNK >> avgCost
    uint small = 64;   // small-table threshold; 0 = auto clamp(sq*chunk,16,256)
    uint repeats = 3;
    uint grid;   // --grid N: single-phase small-producer grid size
    bool huge;   // --huge: MADV_HUGEPAGE on the magic-buffer mapping
    WriteMode writeMode;
    bool nSet;
}

struct Trial
{
    Cfg cfg;
    double secs = 0;
    double mpps = 0;     // million payloads / s
    double mibs = 0;     // MiB/s of payload bodies
    ulong wt;
    uint stalls;
    bool ok;
    const(char)[] err;
}

struct ProdCtx
{
    AntFarm* f;
    PayloadPool* pool;
    size_t count;          // payloads this producer must commit
    Tier tier;
    uint batch;
    uint avgCost;          // chunk hint for write()
    WriteMode writeMode;
    shared uint* stalls;
    shared int* timedOut;
    MonoTime deadline;
}

struct ConsCtx
{
    AntFarm* f;
    long expected;
    MonoTime deadline;
    shared int* timedOut;
}

// Module-level classes (not function-nested): a nested class keeps `_outer`
// pointing at the creating stack frame.  Jobs live in a stable array and
// threads take `&jobs[i].run` so a loop-local cannot alias every worker to
// the last context (see tests/farm/torture_tests.d).
final class ProdJob
{
    ProdCtx* c;
    this(ProdCtx* c) { this.c = c; }
    void run() { producerMain(c); }
}

final class ConsJob
{
    ConsCtx* c;
    this(ConsCtx* c) { this.c = c; }
    void run() { consumerMain(c); }
}

void producerMain(ProdCtx* c)
{
    final switch (c.writeMode)
    {
    case WriteMode.payloadEntry:
        return producerMainImpl!(WriteMode.payloadEntry)(c);
    case WriteMode.constantHeader:
        return producerMainImpl!(WriteMode.constantHeader)(c);
    case WriteMode.constantCallAndLength:
        return producerMainImpl!(WriteMode.constantCallAndLength)(c);
    }
}

private void producerMainImpl(WriteMode writeMode)(ProdCtx* c)
{
    auto tok = c.f.registerProducer(c.tier);
    if (!tok.valid)
    {
        fprintf(stderr, "producer overregistration\n");
        abort();
    }
    ulong done;
    uint localStalls;
    while (done < c.count && atomicLoad(g_stop) == 0)
    {
        if (MonoTime.currTime > c.deadline)
        {
            atomicStore(*c.timedOut, 1);
            break;
        }
        immutable remain = c.count - done;
        immutable take = remain < c.batch ? remain : c.batch;
        immutable span = take < c.pool.poolN ? take : c.pool.poolN;
        immutable wrote = writeBatch!writeMode(c.f, c.pool, span, tok, c.avgCost);
        done += wrote;
        if (wrote == 0)
        {
            ++localStalls;
            Thread.yield();
        }
    }
    atomicOp!"+="(*c.stalls, localStalls);
    c.f.unregisterProducer(tok);
}

void consumerMain(ConsCtx* c)
{
    g_calls.resetWorker();
    ConsumerView v;
    if (v.subscribe(c.f) < 0)
    {
        fprintf(stderr, "subscribe failed\n");
        abort();
    }
    atomicFetchAdd(g_ready, 1);
    for (;;)
    {
        if (atomicLoad!(MemoryOrder.acq)(g_stop) != 0)
            break;
        if (!v.consumeNext())
        {
            g_calls.flush();
            if (g_calls.load() >= c.expected)
                break;
            if (atomicLoad!(MemoryOrder.acq)(g_stop) != 0)
                break;
            if (MonoTime.currTime > c.deadline)
            {
                atomicStore(*c.timedOut, 1);
                break;
            }
            Thread.yield();
        }
    }
    g_calls.flush();
    v.unsubscribe();
}

bool waitReady(int n, MonoTime deadline)
{
    while (atomicLoad!(MemoryOrder.acq)(g_ready) < n)
    {
        if (MonoTime.currTime > deadline)
            return false;
        Thread.yield();
    }
    return true;
}

bool cfgFits(ref const Cfg c)
{
    if (c.nb + c.ns == 0) return false;
    if (c.nc == 0 || c.nc > MAX_CONSUMERS_LIMIT) return false;
    immutable segCap = c.ln / c.k;
    immutable qb = c.qb == 0 ? segCap : c.qb;
    immutable exmax = cast(ulong) c.nb * qb + cast(ulong) c.ns * c.qs;
    if (exmax > (c.k - 1) * segCap) return false;
    immutable sq = sqcsOf(c.nc);
    immutable one = singletonSize(c.body, sq, g_fullHeaderSize);
    if (c.nb && one > qb) return false;
    if (c.ns && one > c.qs) return false;
    return true;
}

Trial runOnce(Cfg c)
{
    Trial t;
    t.cfg = c;
    if (c.batch == 0) { t.err = "bad batch"; return t; }
    if (c.body == 0) { t.err = "bad body"; return t; }
    if (!cfgFits(c)) { t.err = "skip (quota/Exmax)"; return t; }

    auto f = AntFarm.create(ringMiBFromUlongs(c.ln), c.k, c.nc, c.nb, c.qb, c.ns, c.qs, c.small, c.huge);
    scope (exit) f.destroy();

    PayloadPool pool;
    Callback cb0 = g_globalCount ? &benchCbGlobal : &benchCbLocal;
    Callback cb1 = &benchCbLocalAlt;
    if (!pool.init(c.body, c.batch, cb0, cb1, g_mixedCalls))
    {
        t.err = "alloc";
        return t;
    }

    immutable np = c.nb + c.ns;
    auto pctx = cast(ProdCtx*) malloc(np * ProdCtx.sizeof);
    auto cctx = cast(ConsCtx*) malloc(c.nc * ConsCtx.sizeof);
    scope (exit) { if (pctx) free(pctx); if (cctx) free(cctx); }
    if (pctx is null || cctx is null)
    {
        t.err = "context alloc";
        return t;
    }
    Thread[] producers = new Thread[np];
    Thread[] consumers = new Thread[c.nc];

    shared uint stalls;
    shared int timedOut;
    g_calls.resetTotal();
    atomicStore(g_stop, 0);
    atomicStore(g_ready, 0);
    atomicStore(stalls, 0);
    atomicStore(timedOut, 0);

    immutable expected = cast(long) c.n;
    auto deadline = MonoTime.currTime + 90.seconds;

    // Split the payload count across producers (bulk first, then small).
    // write() copies into the farm, so every producer reuses the same pool.
    size_t cursor;
    foreach (i; 0 .. np)
    {
        immutable remain = cast(size_t) c.n - cursor;
        immutable share = remain / (np - i);
        pctx[i] = ProdCtx(f, &pool, share,
                          i < c.nb ? Tier.bulk : Tier.small,
                          c.batch, c.avgCost, c.writeMode,
                          &stalls, &timedOut, deadline);
        cursor += share;
    }
    foreach (i; 0 .. c.nc)
        cctx[i] = ConsCtx(f, expected, deadline, &timedOut);

    auto prodJobs = new ProdJob[](np);
    auto consJobs = new ConsJob[](c.nc);

    GC.collect();
    GC.minimize();
    GC.disable();
    scope (exit) GC.enable();
    // Subscribe before the first write so tables see the live Cf/SqCs
    // rather than the Cf==0 fallback, and so a producer cannot lap an
    // unsubscribed farm.
    foreach (i; 0 .. c.nc)
    {
        consJobs[i] = new ConsJob(&cctx[i]);
        consumers[i] = new Thread(&consJobs[i].run);
        consumers[i].start();
    }
    if (!waitReady(cast(int) c.nc, MonoTime.currTime + 5.seconds))
    {
        atomicStore(g_stop, 1);
        foreach (cons; consumers)
            if (cons !is null)
                cons.join();
        t.err = "subscribe timeout";
        return t;
    }

    immutable t0 = MonoTime.currTime;
    foreach (i; 0 .. np)
    {
        prodJobs[i] = new ProdJob(&pctx[i]);
        producers[i] = new Thread(&prodJobs[i].run);
        producers[i].start();
    }
    foreach (p; producers)
        p.join();
    foreach (cons; consumers)
        cons.join();
    immutable t1 = MonoTime.currTime;

    immutable secs = (t1 - t0).total!"nsecs" / 1e9;
    immutable calls = g_calls.load();
    t.secs = secs;
    t.wt = atomicLoad(f.Wt);
    t.stalls = atomicLoad(stalls);

    if (atomicLoad(timedOut) || calls != expected)
    {
        t.err = atomicLoad(timedOut) ? "TIMEOUT" : "lost work";
        return t;
    }
    t.ok = true;
    t.mpps = (c.n / secs) / 1e6;
    t.mibs = (cast(double) c.n * c.body * 8.0 / secs) / (1024.0 * 1024.0);
    return t;
}

Trial runMedian(Cfg c)
{
    Trial[8] rs;
    if (c.repeats == 0 || c.repeats > rs.length)
    {
        rs[0].cfg = c;
        rs[0].err = "repeats must be 1..8";
        return rs[0];
    }
    uint n;
    foreach (r; 0 .. c.repeats)
    {
        rs[n++] = runOnce(c);
        if (!rs[n - 1].ok)
            return rs[n - 1];
    }
    return medianBy!(t => t.mpps)(rs[0 .. n]);
}

void printHeader()
{
    printf("%-3s %3s %3s %3s %5s %5s %10s  %7s %8s %8s %8s  %s\n",
           "K".ptr, "nc".ptr, "nb".ptr, "ns".ptr, "body".ptr, "bat".ptr,
           "N".ptr, "sec".ptr, "Mpps".ptr, "MiB/s".ptr, "stalls".ptr, "note".ptr);
}

void printRow(ref const Trial t)
{
    auto c = t.cfg;
    if (!t.ok)
    {
        printf(" %-2u %3u %3u %3u %5u %5u %10llu  %7s %8s %8s %8s  %.*s\n",
               c.k, c.nc, c.nb, c.ns, c.body, c.batch, cast(ulong) c.n,
               "-".ptr, "-".ptr, "-".ptr, "-".ptr,
               cast(int) t.err.length, t.err.ptr);
        return;
    }
    printf(" %-2u %3u %3u %3u %5u %5u %10llu  %7.3f %8.3f %8.1f %8u\n",
           c.k, c.nc, c.nb, c.ns, c.body, c.batch, cast(ulong) c.n,
           t.secs, t.mpps, t.mibs, t.stalls);
}

Cfg parseArgs(string[] args, Cfg base)
{
    Cfg c = base;
    for (size_t i = 1; i < args.length; ++i)
    {
        auto a = args[i];
        if (a == "--once" || a == "--sweep") continue;
        if (a == "--global-count") { g_globalCount = true; continue; }
        if (a == "--full-header-size") { g_fullHeaderSize = true; continue; }
        if (a == "--mixed-calls") { g_mixedCalls = true; continue; }
        if (a == "--constant-header") { c.writeMode = WriteMode.constantHeader; continue; }
        if (a == "--constant-callandlength" || a == "--constant-call-and-length")
        {
            c.writeMode = WriteMode.constantCallAndLength;
            continue;
        }
        if (a == "--huge") { c.huge = true; continue; }
        if (i + 1 >= args.length) break;
        auto v = args[++i];
        if (a == "--ln") c.ln = parseUlong(v);
        else if (a == "--k") c.k = parseUint(v);
        else if (a == "--nc") c.nc = parseUint(v);
        else if (a == "--nb") c.nb = parseUint(v);
        else if (a == "--ns") c.ns = parseUint(v);
        else if (a == "--body") c.body = parseUint(v);
        else if (a == "--batch") c.batch = parseUint(v);
        else if (a == "--n") { c.n = parseUlong(v); c.nSet = true; }
        else if (a == "--qb") c.qb = parseUlong(v);
        else if (a == "--qs") c.qs = parseUlong(v);
        else if (a == "--ac") c.avgCost = parseUint(v);
        else if (a == "--small") c.small = parseUint(v);
        else if (a == "--repeats") c.repeats = parseUint(v);
        else if (a == "--grid") c.grid = parseUint(v);
        else --i;
    }
    return c;
}

unittest
{
    // Non-NUL-terminated slices must not consume the following digit.
    auto raw = "67 35 17 100001 0x10f".idup;
    auto c = parseArgs(["throughput", "--nc", raw[0 .. 1],
        "--ac", raw[3 .. 4], "--repeats", raw[6 .. 7],
        "--n", raw[9 .. 14], "--ln", raw[16 .. 20]], Cfg.init);
    assert(c.nc == 6 && c.avgCost == 3 && c.repeats == 1);
    assert(c.n == 10_000 && c.nSet && c.ln == 16);
}

void scaleN(ref Cfg c)
{
    if (c.nSet) return;
    if (c.body >= 1024) c.n = 800_000;
    else if (c.body >= 256) c.n = 2_000_000;
    else if (c.body >= 64) c.n = 6_000_000;
    else c.n = 16_000_000;
}

void banner(ref const Cfg c)
{
    immutable bytes = c.ln * 8.0 / (1024.0 * 1024.0);
    printf("Ant Farm throughput  Ln=%llu (%.1f MiB)  repeats=%u  callback=%s  write=%s  huge=%s\n",
           cast(ulong) c.ln, bytes, c.repeats,
           g_mixedCalls ? "mixed-two-calls".ptr :
               (g_globalCount ? "global-atomic".ptr : "per-worker-batched".ptr),
           writeModeName(c.writeMode),
           c.huge ? "yes".ptr : "no".ptr);
    fflush(stdout);
}

int runGrid(Cfg base, uint gridN)
{
    if (gridN == 0 || gridN > MAX_CONSUMERS_LIMIT)
    {
        fprintf(stderr, "grid must be in 1..%u\n", MAX_CONSUMERS_LIMIT);
        return 1;
    }

    banner(base);
    printf("\n== phase 1: small-producer grid nb=0, ns/nc 1..%u (body=%u batch=%u) ==\n",
           gridN, base.body, base.batch);
    printHeader();

    double[] vals;
    Trial best;
    best.mpps = -1;

    foreach (ns; 1 .. gridN + 1)
        foreach (nc; 1 .. gridN + 1)
        {
            Cfg c = base;
            c.nb = 0;
            c.ns = ns;
            c.nc = nc;
            scaleN(c);
            auto t = runMedian(c);
            printRow(t);
            fflush(stdout);
            if (t.ok)
            {
                vals ~= t.mpps;
                if (t.mpps > best.mpps)
                    best = t;
            }
        }

    if (vals.length == 0)
    {
        printf("grid produced no successful runs\n");
        return 1;
    }

    printf("\nbest small-producer grid: nc=%u ns=%u  %.3f Mpps  %.1f MiB/s\n",
           best.cfg.nc, best.cfg.ns, best.mpps, best.mibs);
    printGridAggregate(vals);
    fflush(stdout);
    return 0;
}

int runSweep(Cfg base)
{
    banner(base);
    printf("\n== phase 1: topology (body=%u batch=%u) ==\n", base.body, base.batch);
    printHeader();

    enum uint[] ks = [4, 8];
    enum uint[] ncs = [1, 2, 4, 8];
    struct Mix { uint nb, ns; }
    Mix[4] mixes = [Mix(1, 0), Mix(2, 0), Mix(1, 4), Mix(0, 4)];

    Trial[] results;
    Trial best;
    best.mpps = -1;

    foreach (k; ks)
        foreach (nc; ncs)
            foreach (mix; mixes)
            {
                Cfg c = base;
                c.k = k;
                c.nc = nc;
                c.nb = mix.nb;
                c.ns = mix.ns;
                scaleN(c);
                auto t = runMedian(c);
                printRow(t);
                fflush(stdout);
                if (t.ok)
                {
                    results ~= t;
                    if (t.mpps > best.mpps)
                        best = t;
                }
            }

    if (best.mpps < 0)
    {
        printf("phase 1 produced no successful runs\n");
        return 1;
    }

    printf("\nphase 1 winner: K=%u nc=%u nb=%u ns=%u  %.3f Mpps  %.1f MiB/s\n",
           best.cfg.k, best.cfg.nc, best.cfg.nb, best.cfg.ns,
           best.mpps, best.mibs);

    printf("\n== phase 2: body x batch on the winning topology ==\n");
    printHeader();

    enum uint[] bodies = [2, 16, 64, 256, 1024];
    enum uint[] batches = [1, 8, 16, 32, 63, 64, 80, 128, 256];

    Trial best2 = best;
    Trial bestBytes = best;

    foreach (body; bodies)
        foreach (batch; batches)
        {
            Cfg c = best.cfg;
            c.body = body;
            c.batch = batch;
            c.n = base.n;
            c.repeats = base.repeats;
            scaleN(c);
            auto t = runMedian(c);
            printRow(t);
            fflush(stdout);
            if (t.ok)
            {
                results ~= t;
                if (t.mpps > best2.mpps)
                    best2 = t;
                if (t.mibs > bestBytes.mibs)
                    bestBytes = t;
            }
        }

    import std.algorithm.sorting : sort;
    printf("\n== ranked (successful runs, by Mpps) ==\n");
    printHeader();
    sort!((a, b) => a.mpps > b.mpps)(results);
    immutable show = results.length < 15 ? results.length : 15;
    foreach (i; 0 .. show)
        printRow(results[i]);

    printf("\nbest payloads/s : K=%u nc=%u nb=%u ns=%u body=%u batch=%u  %.3f Mpps  %.1f MiB/s\n",
           best2.cfg.k, best2.cfg.nc, best2.cfg.nb, best2.cfg.ns,
           best2.cfg.body, best2.cfg.batch, best2.mpps, best2.mibs);
    printf("best payload MiB/s: K=%u nc=%u nb=%u ns=%u body=%u batch=%u  %.3f Mpps  %.1f MiB/s\n",
           bestBytes.cfg.k, bestBytes.cfg.nc, bestBytes.cfg.nb, bestBytes.cfg.ns,
           bestBytes.cfg.body, bestBytes.cfg.batch, bestBytes.mpps, bestBytes.mibs);
    printf("phase-1 topology  : K=%u nc=%u nb=%u ns=%u  (held fixed in phase 2)\n",
           best.cfg.k, best.cfg.nc, best.cfg.nb, best.cfg.ns);
    fflush(stdout);
    return 0;
}

void main(string[] args)
{
    bool once;
    foreach (a; args[1 .. $])
        if (a == "--once")
            once = true;

    Cfg base;
    base = parseArgs(args, base);
    scaleN(base);

    if (base.grid > 0)
    {
        if (runGrid(base, base.grid) != 0)
            abort();
        return;
    }
    if (once)
    {
        banner(base);
        printHeader();
        auto t = runMedian(base);
        printRow(t);
        if (!t.ok)
        {
            fprintf(stderr, "run failed: %.*s\n",
                    cast(int) t.err.length, t.err.ptr);
            abort();
        }
        return;
    }
    if (runSweep(base) != 0)
        abort();
}

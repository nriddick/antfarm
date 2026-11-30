/++
 + Fork-join dispatcher benchmark: recursive fib(N) and parallel range reduction.
 +
 +   make -C tools/perf forkjoin_bench
 +   ./tools/perf/forkjoin_bench --fib 35 --reduce-n 4000000 --grain 1024 --workers 8 --rounds 3
 +/
module forkjoin_bench;

import forkjoin;
import perf_common : nowTicks, parseUint, parseUlong, spreadOf, ticksToNs;
import placement : orderedEligibleProcessors;
import threadpool;
import core.stdc.stdio : printf;
import std.exception : enforce;

struct Fib
{
    Node node;
    Fib* kids;
    ulong result;
    uint n;
}

Node* fibRun(Node* node) nothrow @nogc @system
{
    auto f = cast(Fib*) node;
    if (f.n < 2)
    {
        f.result = f.n;
        return complete(node);
    }
    auto kids = allocFrames!Fib(2);
    kids[0] = Fib.init; kids[0].n = f.n - 1; kids[0].node.run = &fibRun;
    kids[1] = Fib.init; kids[1].n = f.n - 2; kids[1].node.run = &fibRun;
    f.kids = kids;
    f.node.join = &fibJoin;
    Node*[2] nodes = [&kids[0].node, &kids[1].node];
    return fork(node, nodes[]);
}

Node* fibJoin(Node* node) nothrow @nogc @system
{
    auto f = cast(Fib*) node;
    f.result = f.kids[0].result + f.kids[1].result;
    freeFrame(f.kids);
    return null;
}

ulong expectedFib(uint n) nothrow @nogc pure
{
    if (n < 2) return n;
    ulong a = 0, b = 1;
    foreach (_; 2 .. n + 1)
    {
        immutable c = a + b;
        a = b;
        b = c;
    }
    return b;
}

void main(string[] args)
{
    uint fibN = 35;
    size_t reduceN = 4_000_000;
    size_t grain = 1024;
    uint workers = 0;
    uint rounds = 3;

    for (size_t i = 1; i + 1 < args.length; ++i)
    {
        auto a = args[i];
        auto v = args[++i];
        if (a == "--fib") fibN = parseUint(v);
        else if (a == "--reduce-n") reduceN = cast(size_t) parseUlong(v);
        else if (a == "--grain") grain = cast(size_t) parseUlong(v);
        else if (a == "--workers") workers = parseUint(v);
        else if (a == "--rounds") rounds = parseUint(v);
        else --i;
    }
    if (rounds == 0) rounds = 1;
    if (grain == 0) grain = 1;

    auto topo = CacheAwarePool.topology();
    auto ordered = orderedEligibleProcessors(topo);
    enforce(ordered.length != 0, "no eligible logical processors");
    immutable wantWorkers = workers == 0
        ? (ordered.length < 8 ? ordered.length : 8)
        : (workers > ordered.length ? ordered.length : workers);
    ProcessorId[] cpus;
    foreach (i; 0 .. wantWorkers)
        cpus ~= ordered[i].id;

    Dispatcher pool;
    pool.start(cpus);
    scope (exit) pool.stop();

    immutable wantFib = expectedFib(fibN);
    ulong fibResult;
    double[] fibMs;
    foreach (r; 0 .. rounds + 1)
    {
        Fib root;
        root.n = fibN;
        root.node.run = &fibRun;
        immutable t0 = nowTicks();
        runRoot(&root.node);
        immutable dtMs = ticksToNs(nowTicks() - t0) / 1e6;
        enforce(root.result == wantFib, "fib result mismatch");
        fibResult = root.result;
        if (r > 0) fibMs ~= dtMs;
    }

    auto data = new ulong[reduceN];
    foreach (i; 0 .. reduceN)
        data[i] = cast(ulong) i + 1;
    immutable wantSum = cast(ulong) reduceN * (cast(ulong) reduceN + 1) / 2;
    double[] reduceMs;
    foreach (r; 0 .. rounds + 1)
    {
        immutable t0 = nowTicks();
        immutable got = forkJoinReduce!((ulong x) => x, (ulong a, ulong b) => a + b)(
            data, 0UL, grain);
        immutable dtMs = ticksToNs(nowTicks() - t0) / 1e6;
        enforce(got == wantSum, "reduce result mismatch");
        if (r > 0) reduceMs ~= dtMs;
    }

    immutable fibMed = spreadOf(fibMs).median;
    immutable redMed = spreadOf(reduceMs).median;
    immutable mitems = redMed > 0 ? reduceN / (redMed * 1e3) : 0.0;
    printf("fib n=%u result=%llu workers=%zu rounds=%u ms=%.3f\n",
           fibN, fibResult, cpus.length, rounds, fibMed);
    printf("reduce n=%zu grain=%zu workers=%zu rounds=%u ms=%.3f reduce_Mitems/s=%.1f\n",
           reduceN, grain, cpus.length, rounds, redMed, mitems);
}

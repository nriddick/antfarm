module farm_compact_uniform_test;

import antfarm.templates;
import core.atomic;
import core.stdc.stdio : fflush, printf, stdout;
import core.stdc.stdlib : free, malloc;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import farm_common;

// ---------------------------------------------------------------------
// Compact ST tables (SPEC 2f)
// ---------------------------------------------------------------------

__gshared const(size_t)* g_compactLens;
__gshared size_t g_compactN;
__gshared shared(long) g_compactZero;
__gshared shared(long) g_compactBad;
__gshared shared(long) g_compactDispatchBad;
__gshared shared(long) g_compactCompletions;

ulong compactWord(size_t idx, size_t k) pure nothrow @nogc @safe
{
    return k == 0 ? cast(ulong) idx : (cast(ulong) idx << 20) + k;
}

/// Exact compact table size for n payloads with total body length sumBody.
ulong compactTableSize(ulong n, ulong sumBody, ulong sq) pure nothrow @nogc @safe
{
    return 27 + 8 * sq + 2 * n + sumBody;
}

/// Thead word 2's kind byte (SPEC 2g): 0 per-payload Call, 1 uniform Call,
/// 2 uniform Call and length.
enum ulong KIND_PER_PAYLOAD = 0, KIND_UNIFORM = 1, KIND_UNIFORM_FIXED = 2;

/// Exact uniform-call table size (SPEC 2g): Tcall plus a Tindex, or Tcall,
/// Tblen and no Tindex when every body has the same nonzero length.
ulong uniformTableSize(ulong n, ulong sumBody, ulong sq, bool sameLen)
    pure nothrow @nogc @safe
{
    return sameLen && sumBody != 0
        ? 27 + 8 * sq + 2 + sumBody
        : 27 + 8 * sq + 1 + n + sumBody;
}

ulong uniformKind(ulong sumBody, bool sameLen) pure nothrow @nogc @safe
{
    return sameLen && sumBody != 0
        ? KIND_UNIFORM_FIXED : KIND_UNIFORM;
}

ulong tableKindAt(AntFarm* f, ulong seq) nothrow @nogc @system
{
    return (atomicLoad!(MemoryOrder.raw)(f.buf[(seq & f.Lmask) + 2]) >> 32) & 255;
}

extern(C) void compactBodyCb(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    if (body.length == 0)
    {
        atomicFetchAdd!(MemoryOrder.raw)(g_compactZero, 1L);
        atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
        return;
    }
    immutable idx = body[0];
    if (idx >= g_compactN || body.length != g_compactLens[idx])
    {
        atomicFetchAdd!(MemoryOrder.raw)(g_compactBad, 1L);
        atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
        return;
    }
    bool ok = true;
    foreach (k, v; body)
        if (v != compactWord(idx, k)) ok = false;
    if (!ok) atomicFetchAdd!(MemoryOrder.raw)(g_compactBad, 1L);
    atomicFetchAdd(g_calls[idx], 1L);
    atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
    return;
}

extern(C) void compactOneCb(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    if (body.length != 1)
        atomicFetchAdd!(MemoryOrder.raw)(g_compactBad, 1L);
    atomicFetchAdd(g_calls[body[0]], 1L);
    atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
    return;
}

extern(C) void compactSingle28Cb(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    bool ok = body.length == 28;
    if (ok)
        foreach (k, w; body)
            if (w != k) ok = false;
    if (!ok) atomicFetchAdd!(MemoryOrder.raw)(g_compactBad, 1L);
    atomicFetchAdd(g_calls[0], 1L);
    atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
    return;
}

extern(C) void compactDispatchCb(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    if (body.length != 1) atomicFetchAdd!(MemoryOrder.raw)(g_compactDispatchBad, 1L);
    if (body.length > 0)
        atomicFetchAdd(g_calls[body[0]], 1L);
    atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
    return;
}

__gshared size_t g_compactWrapN;
__gshared shared(long) g_compactWrapBad;

extern(C) void compactWrapCb(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    if (body.length < 2 || body.length > 3)
    {
        atomicFetchAdd!(MemoryOrder.raw)(g_compactWrapBad, 1L);
        atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
        return;
    }
    immutable idx = body[0];
    if (idx >= g_compactWrapN
        || body[1] != ((cast(ulong) idx) ^ 0xA5A5_A5A5_A5A5_A5A5UL)
        || (body.length == 3 && body[2] != ~cast(ulong) idx))
        atomicFetchAdd!(MemoryOrder.raw)(g_compactWrapBad, 1L);
    if (idx < g_compactWrapN)
        atomicFetchAdd(g_calls[idx], 1L);
    atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
    return;
}

extern(C) void compactCompletion(void* context) nothrow @nogc @system
{
    atomicFetchAdd!(MemoryOrder.raw)(g_compactCompletions, 1L);
}

// Second Calls with the same checks. Alternating one with its original
// keeps a table's Calls non-uniform, so it stays compact (SPEC 2f) rather
// than uniform (SPEC 2g); g_compactAltCalls shows each record's own Call ran.
__gshared shared(long) g_compactAltCalls;

extern(C) void compactBodyCbAlt(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    atomicFetchAdd!(MemoryOrder.raw)(g_compactAltCalls, 1L);
    compactBodyCb(body.ptr, body.length);
}

extern(C) void compactOneCbAlt(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    atomicFetchAdd!(MemoryOrder.raw)(g_compactAltCalls, 1L);
    compactOneCb(body.ptr, body.length);
}

extern(C) void compactWrapCbAlt(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    atomicFetchAdd!(MemoryOrder.raw)(g_compactAltCalls, 1L);
    compactWrapCb(body.ptr, body.length);
}

extern(C) void compactDispatchCbAlt(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    atomicFetchAdd!(MemoryOrder.raw)(g_compactAltCalls, 1L);
    if (body.length != 1) atomicFetchAdd!(MemoryOrder.raw)(g_compactDispatchBad, 1L);
    if (body.length > 0)
        atomicFetchAdd(g_calls[body[0]], 1L);
    atomicFetchAdd!(MemoryOrder.raw)(g_totalCalls, 1L);
    return;
}

struct CompactBodies
{
    ulong* words;
    size_t i, n;
    @property bool empty() const nothrow @nogc @safe { return i >= n; }
    @property size_t length() const nothrow @nogc @safe { return n - i; }
    @property CompactBodies save() nothrow @nogc @safe { return this; }
    @property PayloadBody front() nothrow @nogc @system { return words[i .. i + 1]; }
    void popFront() nothrow @nogc @safe { ++i; }
}

/// One all-ST table, drained by one consumer; checks exact geometry,
/// the table kind, per-payload body/length/callback and exactly-once.
/// Alternating Calls make it compact (SPEC 2f); one Call makes it uniform
/// (SPEC 2g), index-free when every length matches and is nonzero.
void compactMixedCase(const(size_t)[] lens, uint avgCost, const(char)[] label,
                      bool uniformCall = false)
{
    immutable N = lens.length;
    ulong totalBody;
    size_t zeros;
    bool sameLen = true;
    foreach (l; lens)
    {
        totalBody += l;
        if (l == 0) ++zeros;
        if (l != lens[0]) sameLen = false;
    }

    allocCalls(N);
    scope (exit) freeCalls();
    auto callbacks = cast(Callback*) malloc(N * Callback.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    auto bodies = cast(ulong*) malloc((totalBody + 1) * ulong.sizeof);
    scope (exit) { free(callbacks); free(entries); free(bodies); }
    check(callbacks !is null && entries !is null && bodies !is null, label);

    g_compactLens = lens.ptr;
    g_compactN = N;
    atomicStore!(MemoryOrder.raw)(g_compactZero, 0L);
    atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
    atomicStore!(MemoryOrder.raw)(g_compactAltCalls, 0L);

    size_t off;
    foreach (i; 0 .. N)
    {
        callbacks[i] = Callback.init;

        callbacks[i] = !uniformCall && (i & 1) ? &compactBodyCbAlt : &compactBodyCb;
        auto b = bodies[off .. off + lens[i]];
        foreach (k; 0 .. lens[i]) b[k] = compactWord(i, k);
        entries[i] = PayloadEntry(callbacks[i], b);
        off += lens[i];
    }

    auto f = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
    scope (exit) f.destroy();
    ConsumerView v;
    check(v.subscribe(f) == 0, label);
    auto tok = f.registerProducer(Tier.small);

    immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(entries[0 .. N], tok, avgCost) == N, label);
    check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + (uniformCall
            ? uniformTableSize(N, totalBody, 1, sameLen)
            : compactTableSize(N, totalBody, 1)), label);
    check((atomicLoad!(MemoryOrder.raw)(f.buf[(before & f.Lmask) + 2]) >> 48) == 0, label);
    check(tableKindAt(f, before) == (uniformCall
            ? uniformKind(totalBody, sameLen) : KIND_PER_PAYLOAD), label);

    while (v.consumeNext()) {}
    check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, label);
    check(atomicLoad!(MemoryOrder.raw)(g_compactAltCalls) == (uniformCall ? 0 : N / 2),
        label);
    check(atomicLoad!(MemoryOrder.raw)(g_compactZero) == zeros, label);
    foreach (i; 0 .. N)
        if (lens[i] > 0)
            check(g_calls[i] == 1, label);
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == N, label);

    v.unsubscribe();
    f.unregisterProducer(tok);
}

// Catches M2 (compact sizing miscount), M3 (last Plen off-by-one) and M4
// (non-last Plen off-by-one). One claimed run (12 payloads < chunk 16).
void testCompactMixedBodies()
{
    static immutable size_t[12] lens = [0, 1, 2, 7, 31, 3, 0, 5, 9, 1, 2, 47];
    compactMixedCase(lens[], DEFAULT_AVG_COST, "compact mixed body contract");
    printf("testCompactMixedBodies OK\n"); fflush(stdout);
}

// Catches M7 (non-final run end read from the wrong Tindex entry): chunk 4
// (`avgCostForChunk(4)`), so 40 heterogeneous payloads form 10 claimed runs and nine
// of them take runCompact's `endOff = Tindex[runend]` branch. The last
// payload is zero-length, pinning the Tsize - END_PAD end rule at Plen 0.
void testCompactMultiRunBodies()
{
    static immutable size_t[40] lens = [
        3, 0, 5, 1, 9, 2, 0, 4, 7, 1, 1, 6, 0, 2, 13, 3, 5, 0, 1, 8,
        2, 2, 0, 11, 1, 4, 3, 0, 6, 1, 9, 2, 5, 0, 1, 3, 7, 2, 4, 0];
    compactMixedCase(lens[], avgCostForChunk(4), "compact multi-run body contract");
    printf("testCompactMultiRunBodies OK\n"); fflush(stdout);
}

Thread compactProducerThread(ProdCtx* c)
{
    return new Thread({ producerMain(c); });
}

Thread compactConsumerThread(ConsCtx* c, bool late)
{
    if (late)
        return new Thread({ Thread.sleep(5.msecs); consumerMain(c); });
    return new Thread({ consumerMain(c); });
}

enum WrapLayout { compact, uniform, uniformFixed }

// Exercises compact and uniform Plen derivation (and index-free strides)
// across multi-run tables and ring laps under TSan (backup for M3/M4, U4,
// U5), with a lagging consumer. `compact` alternates two Calls; `uniform`
// shares one Call over 2- and 3-word bodies; `uniformFixed` shares one Call
// over 2-word bodies.
void testCompactWraparound(WrapLayout layout = WrapLayout.compact)
{
    auto f = AntFarm.create(2, 8, 4, 0, 0, 4, 4096);
    scope (exit) f.destroy();

    // Enough payloads to lap the 2 MiB ring twice in every layout.
    immutable size_t N = layout == WrapLayout.compact ? 160000 : 400000;
    enum NP = 3;
    enum NC = 4;
    allocCalls(N);
    scope (exit) freeCalls();
    auto callbacks = cast(Callback*) malloc(N * Callback.sizeof);
    auto bodies = cast(ulong*) malloc(N * 3 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(callbacks); free(bodies); free(entries); }
    check(callbacks !is null && bodies !is null && entries !is null, "compact wrap alloc");

    g_compactWrapN = N;
    atomicStore!(MemoryOrder.raw)(g_compactWrapBad, 0L);
    atomicStore!(MemoryOrder.raw)(g_compactAltCalls, 0L);
    foreach (i; 0 .. N)
    {
        immutable len = layout == WrapLayout.uniform && i % 3 == 0 ? 3 : 2;
        callbacks[i] = Callback.init;

        callbacks[i] = layout == WrapLayout.compact && (i & 1)
            ? &compactWrapCbAlt : &compactWrapCb;
        bodies[i * 3] = i;
        bodies[i * 3 + 1] = cast(ulong) i ^ 0xA5A5_A5A5_A5A5_A5A5UL;
        bodies[i * 3 + 2] = ~cast(ulong) i;
        entries[i] = PayloadEntry(callbacks[i], bodies[i * 3 .. i * 3 + len]);
    }

    auto deadline = MonoTime.currTime + 120.seconds;
    Thread[NC] consumers;
    ConsCtx[NC] cctx;
    foreach (j; 0 .. NC)
    {
        cctx[j] = ConsCtx(f, N, deadline);
        consumers[j] = compactConsumerThread(&cctx[j], j == NC - 1);
        consumers[j].start();
    }

    Thread[NP] producers;
    ProdCtx[NP] pctx;
    size_t cursor;
    foreach (j; 0 .. NP)
    {
        immutable remain = N - cursor;
        immutable share = remain / (NP - j);
        pctx[j] = ProdCtx(f, entries + cursor, share, Tier.small);
        cursor += share;
        producers[j] = compactProducerThread(&pctx[j]);
        producers[j].start();
    }
    foreach (t; producers) t.join();
    foreach (t; consumers) t.join();

    check(atomicLoad!(MemoryOrder.raw)(f.Wt) > 2 * f.Ln,
        "compact wraparound laps the ring");
    check(atomicLoad!(MemoryOrder.raw)(g_compactWrapBad) == 0,
        "compact wraparound body and header contract");
    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "compact wraparound exact call count");
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == N, "compact wraparound total");
    check(atomicLoad!(MemoryOrder.raw)(g_compactAltCalls)
            == (layout == WrapLayout.compact ? N / 2 : 0),
        "compact wraparound ran each record's own Call");
    printf("testCompactWraparound(%s) OK\n",
        layout == WrapLayout.compact ? "compact".ptr
            : layout == WrapLayout.uniform ? "uniform".ptr : "uniformFixed".ptr);
    fflush(stdout);
}

// Catches M2 (writer miscounts compact size) and U2 (writer mis-sizes an
// index-free table), and verifies the accepted prefix is prepared/emitted
// exactly; zero admission leaves Wt untouched. The heterogeneous prefix
// alternates Calls (compact, SPEC 2f); hooked write and the broadcast
// overload share one Call (uniform, SPEC 2g).
void testCompactPartialAdmission()
{
    enum N = 20;
    enum K = 10;
    enum Q = 65; // compact table of 10 one-word bodies: 35 + 3*10.
    // Uniform table of 10 one-word bodies: 35 + 2 + 10 index-free.
    immutable QU = uniformTableSize(K, K, 1, true);

    // Heterogeneous accepted prefix.
    {
        allocCalls(N);
        scope (exit) freeCalls();
        auto callbacks = cast(Callback*) malloc(N * Callback.sizeof);
        auto bodies = cast(ulong*) malloc(N * ulong.sizeof);
        auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
        scope (exit) { free(callbacks); free(bodies); free(entries); }
        atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
        foreach (i; 0 .. N)
        {
            callbacks[i] = Callback.init;

            callbacks[i] = (i & 1) ? &compactOneCbAlt : &compactOneCb;
            bodies[i] = i;
            entries[i] = PayloadEntry(callbacks[i], bodies[i .. i + 1]);
        }
        auto f = AntFarm.create(2, 8, 1, 0, 0, 1, Q);
        scope (exit) f.destroy();
        ConsumerView v;
        check(v.subscribe(f) == 0, "compact partial subscribe");
        auto tok = f.registerProducer(Tier.small);
        immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
        atomicStore!(MemoryOrder.raw)(g_compactCompletions, 0L);
        TableCompletionHook hook = TableCompletionHook(null, &compactCompletion);
        check(f.write(entries[0 .. N], tok, DEFAULT_AVG_COST, &hook) == K, "compact partial admits exactly k");
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + Q,
            "compact partial exact Wt advance");
        while (v.consumeNext()) {}
        foreach (i; 0 .. K) check(g_calls[i] == 1, "compact partial prefix ran");
        foreach (i; K .. N) check(g_calls[i] == 0, "compact partial suffix not run");
        check(atomicLoad!(MemoryOrder.raw)(g_compactCompletions) == 1,
            "mixed-callback accepted prefix invokes one hook");
        check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, "compact partial body");
        v.unsubscribe();
        f.unregisterProducer(tok);
    }

    // hooked write with a completion hook.
    {
        allocCalls(N);
        scope (exit) freeCalls();
        static immutable size_t[N] ones = 1;
        g_compactLens = ones.ptr;
        g_compactN = N;
        atomicStore!(MemoryOrder.raw)(g_compactZero, 0L);
        atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
        ulong[N] words;
        foreach (i; 0 .. N) words[i] = i;
        auto f = AntFarm.create(2, 8, 1, 0, 0, 1, QU);
        scope (exit) f.destroy();
        ConsumerView v;
        check(v.subscribe(f) == 0, "compact tracked subscribe");
        auto tok = f.registerProducer(Tier.small);
        Callback h = Callback.init;

        h = &compactBodyCb;
        atomicStore!(MemoryOrder.raw)(g_compactCompletions, 0L);
        TableCompletionHook hook = TableCompletionHook(null, &compactCompletion);
        immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
        immutable got = f.write(h, CompactBodies(words.ptr, 0, N), 1, tok, DEFAULT_AVG_COST, &hook);
        check(got == K, "compact tracked partial admits exactly k");
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + QU,
            "compact tracked exact Wt advance");
        check(tableKindAt(f, before) == uniformKind(K, true), "tracked table is uniform");
        while (v.consumeNext()) {}
        check(atomicLoad!(MemoryOrder.raw)(g_compactCompletions) == 1,
            "compact tracked completion hook once");
        check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, "compact tracked body");
        v.unsubscribe();
        f.unregisterProducer(tok);
    }

    // Transactional prepareTableFrontN and zero admission.
    {
        allocCalls(N);
        scope (exit) freeCalls();
        ulong[N] words;
        foreach (i; 0 .. N) words[i] = i;
        size_t frontCalls, prepareCalls, prepared;
        bool permit = true;
        auto prep = PreparingBodyRange(words.ptr, 0, N, &frontCalls, &prepareCalls, &prepared, &permit);
        auto f = AntFarm.create(2, 8, 1, 0, 0, 1, QU);
        scope (exit) f.destroy();
        ConsumerView v;
        check(v.subscribe(f) == 0, "compact transactional subscribe");
        auto tok = f.registerProducer(Tier.small);
        Callback h = Callback.init;

        h = &compactOneCb;
        immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
        immutable got = f.write(h, prep, 1, tok);
        check(got == K, "compact transactional partial admits exactly k");
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + QU,
            "compact transactional exact Wt advance");
        check(prepared == K && prepareCalls == 1,
            "compact transactional prepared only the accepted prefix");
        while (v.consumeNext()) {}

        size_t rejectFrontCalls, rejectPrepareCalls, rejectPrepared;
        bool reject = false;
        auto rej = PreparingBodyRange(words.ptr, 0, 1, &rejectFrontCalls,
            &rejectPrepareCalls, &rejectPrepared, &reject);
        immutable beforeReject = atomicLoad!(MemoryOrder.raw)(f.Wt);
        check(f.write(h, rej, 1, tok) == 0, "compact transactional zero admission");
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == beforeReject,
            "compact transactional zero admission leaves Wt untouched");
        check(rejectPrepareCalls == 1 && rejectPrepared == 0 && rejectFrontCalls == 0,
            "compact transactional rejected prepare emitted nothing");
        v.unsubscribe();
        f.unregisterProducer(tok);
    }

    printf("testCompactPartialAdmission OK\n"); fflush(stdout);
}

// Catches M2 (compact sizing off-by-one) at the quota boundary.
void testCompactQuotaBoundaries()
{
    enum Q = 65;

    // Exact table: 10 one-word bodies -> 35 + 3*10 = 65.
    {
        allocCalls(10);
        scope (exit) freeCalls();
        auto callbacks = cast(Callback*) malloc(10 * Callback.sizeof);
        auto bodies = cast(ulong*) malloc(10 * ulong.sizeof);
        auto entries = cast(PayloadEntry*) malloc(10 * PayloadEntry.sizeof);
        scope (exit) { free(callbacks); free(bodies); free(entries); }
        atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
        foreach (i; 0 .. 10)
        {
            callbacks[i] = Callback.init;

            callbacks[i] = (i & 1) ? &compactOneCbAlt : &compactOneCb;
            bodies[i] = i;
            entries[i] = PayloadEntry(callbacks[i], bodies[i .. i + 1]);
        }
        auto f = AntFarm.create(2, 8, 1, 0, 0, 1, Q);
        scope (exit) f.destroy();
        ConsumerView v;
        check(v.subscribe(f) == 0, "compact boundary subscribe");
        auto tok = f.registerProducer(Tier.small);
        immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
        check(f.write(entries[0 .. 10], tok) == 10, "compact exact table admitted");
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + Q, "compact exact table size");
        while (v.consumeNext()) {}
        check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, "compact exact table bodies");
        foreach (i; 0 .. 10) check(g_calls[i] == 1, "compact exact table calls");
        v.unsubscribe();
        f.unregisterProducer(tok);
    }

    // One payload over: 11 one-word bodies -> 68 > 65, truncated to 10.
    {
        allocCalls(11);
        scope (exit) freeCalls();
        auto callbacks = cast(Callback*) malloc(11 * Callback.sizeof);
        auto bodies = cast(ulong*) malloc(11 * ulong.sizeof);
        auto entries = cast(PayloadEntry*) malloc(11 * PayloadEntry.sizeof);
        scope (exit) { free(callbacks); free(bodies); free(entries); }
        atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
        foreach (i; 0 .. 11)
        {
            callbacks[i] = Callback.init;

            callbacks[i] = (i & 1) ? &compactOneCbAlt : &compactOneCb;
            bodies[i] = i;
            entries[i] = PayloadEntry(callbacks[i], bodies[i .. i + 1]);
        }
        auto f = AntFarm.create(2, 8, 1, 0, 0, 1, Q);
        scope (exit) f.destroy();
        ConsumerView v;
        check(v.subscribe(f) == 0, "compact boundary subscribe 2");
        auto tok = f.registerProducer(Tier.small);
        immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
        check(f.write(entries[0 .. 11], tok) == 10, "compact over-quota table truncated");
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + Q, "compact truncated size");
        while (v.consumeNext()) {}
        check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, "compact truncated bodies");
        foreach (i; 0 .. 10) check(g_calls[i] == 1, "compact truncated calls");
        check(g_calls[10] == 0, "compact truncated payload not run");
        v.unsubscribe();
        f.unregisterProducer(tok);
    }

    // Exact-quota compact singleton: body 28 -> 35 + 2 + 28 = 65.
    {
        allocCalls(1);
        scope (exit) freeCalls();
        ulong[28] body;
        Callback h = Callback.init;

        h = &compactSingle28Cb;
        foreach (i; 0 .. 28) body[i] = i;
        PayloadEntry[1] entries = [PayloadEntry(h, body[])];
        atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
        auto f = AntFarm.create(2, 8, 1, 0, 0, 1, Q);
        scope (exit) f.destroy();
        ConsumerView v;
        check(v.subscribe(f) == 0, "compact singleton subscribe");
        auto tok = f.registerProducer(Tier.small);
        immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
        check(f.write(entries[], tok) == 1, "compact exact-quota singleton admitted");
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + Q, "compact singleton size");
        while (v.consumeNext()) {}
        check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0 && g_calls[0] == 1,
            "compact exact-quota singleton body and header");
        v.unsubscribe();
        f.unregisterProducer(tok);
    }
    printf("testCompactQuotaBoundaries OK\n"); fflush(stdout);
}

// Checks the callback dispatch and body length under one and several consumers.
void testCompactCallbackDispatch()
{
    enum N = 32;
    // Rounds 0/1: alternating Calls (compact); rounds 2/3: one Call
    // (uniform, SPEC 2g), which shares Tcall.
    foreach (round; 0 .. 4)
    {
        immutable uniformCall = round >= 2;
        allocCalls(N);
        scope (exit) freeCalls();
        auto callbacks = cast(Callback*) malloc(N * Callback.sizeof);
        auto bodies = cast(ulong*) malloc(N * ulong.sizeof);
        auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
        scope (exit) { free(callbacks); free(bodies); free(entries); }
        atomicStore!(MemoryOrder.raw)(g_compactDispatchBad, 0L);
        atomicStore!(MemoryOrder.raw)(g_compactAltCalls, 0L);
        foreach (i; 0 .. N)
        {
            callbacks[i] = Callback.init;

            callbacks[i] = !uniformCall && (i & 1)
                ? &compactDispatchCbAlt : &compactDispatchCb;
            bodies[i] = i;
            entries[i] = PayloadEntry(callbacks[i], bodies[i .. i + 1]);
        }
        auto f = AntFarm.create(2, 8, (round & 1) == 0 ? 1 : 4, 0, 0, 1, 4096);
        scope (exit) f.destroy();
        auto tok = f.registerProducer(Tier.small);
        if ((round & 1) == 0)
        {
            ConsumerView v;
            check(v.subscribe(f) == 0, "compact callback single subscribe");
            check(f.write(entries[0 .. N], tok) == N, "compact callback single write");
            while (v.consumeNext()) {}
            v.unsubscribe();
        }
        else
        {
            enum NC = 4;
            Thread[NC] threads;
            ConsCtx[NC] ctx;
            check(f.write(entries[0 .. N], tok) == N, "compact callback multi write");
            foreach (j; 0 .. NC)
            {
                ctx[j] = ConsCtx(f, N, MonoTime.currTime + 60.seconds);
                threads[j] = compactConsumerThread(&ctx[j], false);
                threads[j].start();
            }
            foreach (t; threads) t.join();
        }
        check(atomicLoad!(MemoryOrder.raw)(g_compactDispatchBad) == 0,
            "compact callback dispatch contract");
        foreach (i; 0 .. N)
            check(g_calls[i] == 1, "compact callback exact call count");
        check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == N, "compact callback total");
        check(atomicLoad!(MemoryOrder.raw)(g_compactAltCalls) == (uniformCall ? 0 : N / 2),
            "compact callback each record's own Call");
        f.unregisterProducer(tok);
    }
    printf("testCompactCallbackDispatch OK\n"); fflush(stdout);
}

// ---------------------------------------------------------------------
// Uniform-call ST tables (SPEC 2g)
// ---------------------------------------------------------------------

/// Bodies for `lens`, word k of payload i = compactWord(i, k), plus one
/// callback per payload from `calls[i]`. Owned by the caller.
struct UniformCase
{
    Callback* callbacks;
    PayloadEntry* entries;
    ulong* words;
    ulong totalBody;

    void build(const(size_t)[] lens, const(Callback)[] calls)
    {
        foreach (l; lens) totalBody += l;
        callbacks = cast(Callback*) malloc(lens.length * Callback.sizeof);
        entries = cast(PayloadEntry*) malloc(lens.length * PayloadEntry.sizeof);
        words = cast(ulong*) malloc((totalBody + 1) * ulong.sizeof);
        check(callbacks !is null && entries !is null && words !is null, "uniform case alloc");
        size_t off;
        foreach (i, l; lens)
        {
            callbacks[i] = Callback.init;

            callbacks[i] = calls[i];
            foreach (k; 0 .. l) words[off + k] = compactWord(i, k);
            entries[i] = PayloadEntry(callbacks[i], words[off .. off + l]);
            off += l;
        }
    }

    void release() nothrow @nogc @system
    {
        free(callbacks);
        free(entries);
        free(words);
    }
}

/// Body projection without a length property: inferred sizing must walk a
/// saved cursor and leave the caller's cursor unchanged on partial admission.
struct UniformBodyRange
{
    PayloadEntry* entries;
    size_t remaining;
    @property bool empty() const pure nothrow @nogc @safe { return remaining == 0; }
    @property PayloadBody front() nothrow @nogc @system { return entries.body; }
    void popFront() nothrow @nogc @system { ++entries; --remaining; }
    @property UniformBodyRange save() pure nothrow @nogc @safe { return this; }
}

/// Write `entries` as one table on a fresh one-consumer farm, check the
/// expected kind and exact size, drain it, and check bodies and that every payload ran its own callback exactly once.
void uniformDetectCase(const(size_t)[] lens, const(Callback)[] calls,
                       ulong kind, ulong size, const(char)[] label)
{
    immutable N = lens.length;
    UniformCase c;
    c.build(lens, calls);
    scope (exit) c.release();
    size_t alts, zeros;
    foreach (i; 0 .. N)
    {
        if (calls[i] == &compactBodyCbAlt) ++alts;
        if (lens[i] == 0) ++zeros;
    }
    allocCalls(N);
    scope (exit) freeCalls();
    g_compactLens = lens.ptr;
    g_compactN = N;
    atomicStore!(MemoryOrder.raw)(g_compactZero, 0L);
    atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
    atomicStore!(MemoryOrder.raw)(g_compactAltCalls, 0L);

    auto f = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
    scope (exit) f.destroy();
    ConsumerView v;
    check(v.subscribe(f) == 0, label);
    auto tok = f.registerProducer(Tier.small);
    immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(c.entries[0 .. N], tok) == N, label);
    check(tableKindAt(f, before) == kind, label);
    check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + size, label);
    check((atomicLoad!(MemoryOrder.raw)(f.buf[(before & f.Lmask) + 2]) >> 48) == 0, label);
    if (kind != KIND_PER_PAYLOAD)
        check(atomicLoad!(MemoryOrder.raw)(f.buf[(before & f.Lmask) + 5])
                == cast(ulong) cast(void*) calls[0], label);
    if (kind == KIND_UNIFORM_FIXED)
        check(atomicLoad!(MemoryOrder.raw)(f.buf[(before & f.Lmask) + 6]) == lens[0], label);
    while (v.consumeNext()) {}
    check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, label);
    check(atomicLoad!(MemoryOrder.raw)(g_compactZero) == zeros, label);
    check(atomicLoad!(MemoryOrder.raw)(g_compactAltCalls) == alts, label);
    foreach (i; 0 .. N)
        if (lens[i] > 0)
            check(g_calls[i] == 1, label);
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == N, label);
    v.unsubscribe();
    f.unregisterProducer(tok);
}

// Runtime detection on PayloadEntry ranges. Catches U1 (reader treats a
// non-uniform table as uniform), U3 (writer ignores a Call mismatch), U4
// (writer ignores a length mismatch) and U2 (index-free mis-sizing).
void testUniformDetection()
{
    alias A = compactBodyCb;
    alias B = compactBodyCbAlt;
    static immutable size_t[8] ones = 1;
    static immutable size_t[8] threes = 3;
    static immutable size_t[8] alt12 = [1, 2, 1, 2, 1, 2, 1, 2];
    static immutable size_t[8] lastLong = [1, 1, 1, 1, 1, 1, 1, 2];
    static immutable size_t[4] zeros = 0;
    Callback[8] same = &A;
    Callback[8] lastOther = &A;
    lastOther[7] = &B;
    Callback[8] firstOther = &A;
    firstOther[0] = &B;
    Callback[8] alternating;
    foreach (i; 0 .. 8) alternating[i] = (i & 1) ? &B : &A;

    uniformDetectCase(ones[], same[], uniformKind(8, true),
        uniformTableSize(8, 8, 1, true), "uniform one-word Call and length");
    uniformDetectCase(threes[], same[], uniformKind(24, true),
        uniformTableSize(8, 24, 1, true), "uniform three-word Call and length");
    uniformDetectCase(alt12[], same[], KIND_UNIFORM,
        uniformTableSize(8, 12, 1, false), "uniform Call, mixed lengths");
    uniformDetectCase(lastLong[], same[], KIND_UNIFORM,
        uniformTableSize(8, 9, 1, false), "uniform Call, last length differs");
    uniformDetectCase(zeros[], same[0 .. 4], KIND_UNIFORM,
        uniformTableSize(4, 0, 1, true), "uniform Call, zero-length bodies stay indexed");
    uniformDetectCase(ones[], alternating[], KIND_PER_PAYLOAD,
        compactTableSize(8, 8, 1), "alternating Calls stay compact");
    uniformDetectCase(ones[], lastOther[], KIND_PER_PAYLOAD,
        compactTableSize(8, 8, 1), "last Call differs: compact");
    uniformDetectCase(ones[], firstOther[], KIND_PER_PAYLOAD,
        compactTableSize(8, 8, 1), "first Call differs: compact");
    printf("testUniformDetection OK\n"); fflush(stdout);
}

// Explicit forms: broadcast without a length detects the length at run
// time, broadcast with a length and hooked write are uniform by
// construction, and pairPayloads detects the Call at run time.
void testUniformExplicitForms()
{
    enum N = 12;
    static immutable size_t[N] ones = 1;
    static immutable size_t[N] alt12 = [1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2];
    allocCalls(N);
    scope (exit) freeCalls();
    auto f = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
    scope (exit) f.destroy();
    ConsumerView v;
    check(v.subscribe(f) == 0, "uniform forms subscribe");
    auto tok = f.registerProducer(Tier.small);
    Callback h = Callback.init;

    h = &compactBodyCb;
    atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
    atomicStore!(MemoryOrder.raw)(g_compactZero, 0L);

    ulong[2 * N] words;
    PayloadBody[N] oneBodies, mixedBodies;
    size_t off;
    foreach (i; 0 .. N)
    {
        words[off] = i;
        if (alt12[i] == 2) words[off + 1] = compactWord(i, 1);
        mixedBodies[i] = words[off .. off + alt12[i]];
        oneBodies[i] = words[off .. off + 1];
        off += alt12[i];
    }

    void expect(ulong kind, ulong size, const(size_t)[] lens, ulong before,
                const(char)[] label)
    {
        check(tableKindAt(f, before) == kind, label);
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + size, label);
        g_compactLens = lens.ptr;
        g_compactN = N;
        while (v.consumeNext()) {}
        check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, label);
    }

    ulong before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(h, oneBodies[], tok) == N, "broadcast one-word");
    expect(uniformKind(N, true), uniformTableSize(N, N, 1, true), ones[], before,
        "broadcast without length detects a uniform length");

    before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(h, mixedBodies[], tok) == N, "broadcast mixed");
    expect(KIND_UNIFORM, uniformTableSize(N, 18, 1, false), alt12[], before,
        "broadcast without length, mixed lengths, stays indexed");

    before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(h, oneBodies[], 1, tok) == N, "broadcast fixed");
    expect(uniformKind(N, true), uniformTableSize(N, N, 1, true), ones[], before,
        "broadcast with length");

    TableCompletionHook hook = TableCompletionHook(null, &compactCompletion);
    atomicStore!(MemoryOrder.raw)(g_compactCompletions, 0L);
    before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(h, oneBodies[], 1, tok, DEFAULT_AVG_COST, &hook) == N, "tracked");
    expect(uniformKind(N, true), uniformTableSize(N, N, 1, true), ones[], before,
        "hooked write");
    check(atomicLoad!(MemoryOrder.raw)(g_compactCompletions) == 1, "uniform tracked hook once");
    check(atomicLoad!(MemoryOrder.raw)(f.buf[(before & f.Lmask) + 4])
            == cast(ulong) cast(void*) &hook, "uniform tracked hook word");

    Callback[N] hs = h;
    before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(hs[], oneBodies[], tok) == N, "pair");
    expect(uniformKind(N, true), uniformTableSize(N, N, 1, true), ones[], before,
        "pairPayloads detects a uniform Call");

    hs[5] = &compactBodyCbAlt;
    before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(hs[], oneBodies[], tok) == N, "pair mixed");
    expect(KIND_PER_PAYLOAD, compactTableSize(N, N, 1), ones[], before,
        "pairPayloads with two Calls stays compact");

    foreach (i; 0 .. N) check(g_calls[i] == 6, "uniform forms exact calls");

    PayloadBody[N] emptyBodies;
    static immutable size_t[N] zeros = 0;
    before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(h, emptyBodies[], tok) == N, "broadcast empty bodies");
    expect(KIND_UNIFORM, uniformTableSize(N, 0, 1, false), zeros[], before,
        "broadcast empty bodies retain indexes");
    check(atomicLoad!(MemoryOrder.raw)(g_compactZero) == N, "broadcast empty callbacks");
    v.unsubscribe();
    f.unregisterProducer(tok);
    printf("testUniformExplicitForms OK\n"); fflush(stdout);
}

// Catches U5 (index-free stride or payload-area offset wrong), U6 (uniform
// last Plen off by one) and U9 (scratch header Plen/Call not set): multi-run
// tables in both uniform layouts, each claimed run starting mid-table.
void testUniformMultiRunBodies()
{
    static immutable size_t[40] lens = [
        3, 0, 5, 1, 9, 2, 0, 4, 7, 1, 1, 6, 0, 2, 13, 3, 5, 0, 1, 8,
        2, 2, 0, 11, 1, 4, 3, 0, 6, 1, 9, 2, 5, 0, 1, 3, 7, 2, 4, 1];
    compactMixedCase(lens[], avgCostForChunk(4), "uniform multi-run body contract", true);
    static immutable size_t[12] mixed = [0, 1, 2, 7, 31, 3, 0, 5, 9, 1, 2, 47];
    compactMixedCase(mixed[], DEFAULT_AVG_COST, "uniform single-run body contract", true);
    static immutable size_t[300] threes = 3;
    compactMixedCase(threes[], avgCostForChunk(4), "uniform fixed multi-run (chunk 4)", true);
    compactMixedCase(threes[], 0, "uniform fixed multi-run (chunk 128)", true);
    static immutable size_t[37] sevens = 7;
    compactMixedCase(sevens[], avgCostForChunk(8), "uniform fixed partial last run", true);
    printf("testUniformMultiRunBodies OK\n"); fflush(stdout);
}

// A prefix of a uniform range is uniform: the accepted prefix keeps the
// layout it was sized with when the next payload would degrade it and no
// longer fits. Catches U8 (the writer takes the rejected candidate's
// layout). Also zero admission on a full ring leaves Wt untouched.
void testUniformPartialAdmission()
{
    enum K = 10;
    // Ten one-word bodies, index-free: 35 + 2 + 10 (indexed: 35 + 1 + 20).
    immutable Q = uniformTableSize(K, K, 1, true);
    static immutable size_t[K + 1] onesThenOne = 1;
    static immutable size_t[K + 1] onesThenTwo = [1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2];
    Callback[K + 1] same = &compactBodyCb;
    Callback[K + 1] lastOther = &compactBodyCb;
    lastOther[K] = &compactBodyCbAlt;

    foreach (round; 0 .. 3)
    {
        const(size_t)[] lens = round == 0 ? onesThenOne[] : onesThenTwo[];
        const(Callback)[] calls = round == 0 ? lastOther[] : same[];
        immutable label = round == 0 ? "uniform prefix before a Call change"
                                     : "uniform prefix before a length change";
        UniformCase c;
        c.build(lens, calls);
        scope (exit) c.release();
        allocCalls(K + 1);
        scope (exit) freeCalls();
        g_compactLens = lens.ptr;
        g_compactN = K + 1;
        atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
        atomicStore!(MemoryOrder.raw)(g_compactAltCalls, 0L);
        auto f = AntFarm.create(2, 8, 1, 0, 0, 1, Q);
        scope (exit) f.destroy();
        ConsumerView v;
        check(v.subscribe(f) == 0, label);
        auto tok = f.registerProducer(Tier.small);
        immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
        auto bodies = UniformBodyRange(c.entries, K + 1);
        immutable got = round == 2 ? f.write(&compactBodyCb, bodies, tok)
                                  : f.write(c.entries[0 .. K + 1], tok);
        check(got == K, label);
        check(bodies.entries == c.entries && bodies.remaining == K + 1,
            "inferred broadcast preserves caller cursor");
        check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + Q, label);
        check(tableKindAt(f, before) == uniformKind(K, true), label);
        while (v.consumeNext()) {}
        foreach (i; 0 .. K) check(g_calls[i] == 1, label);
        check(g_calls[K] == 0, label);
        // The rest goes out as its own (uniform singleton) table.
        immutable before2 = atomicLoad!(MemoryOrder.raw)(f.Wt);
        auto rest = UniformBodyRange(c.entries + K, 1);
        check((round == 2 ? f.write(&compactBodyCb, rest, tok)
                         : f.write(c.entries[K .. K + 1], tok)) == 1, label);
        check(tableKindAt(f, before2) == uniformKind(lens[K], true), label);
        while (v.consumeNext()) {}
        check(g_calls[K] == 1, label);
        check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, label);
        check(atomicLoad!(MemoryOrder.raw)(g_compactAltCalls) == (round == 0 ? 1 : 0), label);
        v.unsubscribe();
        f.unregisterProducer(tok);
    }

    // Zero admission: a parked consumer pins the ring, so uniform writes
    // stop with write() == 0 and Wt unchanged; draining releases them.
    {
        enum N = 4096;
        static immutable size_t[1] one = [1];
        g_compactLens = one.ptr;
        allocCalls(N);
        scope (exit) freeCalls();
        auto f = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
        scope (exit) f.destroy();
        ConsumerView v;
        check(v.subscribe(f) == 0, "uniform zero admission subscribe");
        auto tok = f.registerProducer(Tier.small);
        Callback h = Callback.init;

        h = &compactOneCb;
        ulong[N] words;
        foreach (i; 0 .. N) words[i] = i;
        auto bodies = CompactBodies(words.ptr, 0, N);
        size_t written, zeroes;
        bool sawZero;
        for (size_t round = 0; written < N * 100 && !sawZero; ++round)
        {
            auto b = bodies.save;
            immutable wtBefore = atomicLoad!(MemoryOrder.raw)(f.Wt);
            immutable got = f.write(h, b, 1, tok);
            if (got == 0)
            {
                check(atomicLoad!(MemoryOrder.raw)(f.Wt) == wtBefore,
                    "uniform zero admission leaves Wt untouched");
                sawZero = true;
            }
            written += got;
        }
        check(sawZero, "uniform writes fill a pinned ring");
        atomicStore!(MemoryOrder.raw)(g_totalCalls, 0L);
        while (v.consumeNext()) {}
        check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == written,
            "uniform zero admission: every admitted payload ran");
        check(f.write(h, bodies.save, 1, tok) > 0, "uniform write after drain");
        while (v.consumeNext()) {}
        v.unsubscribe();
        f.unregisterProducer(tok);
    }
    printf("testUniformPartialAdmission OK\n"); fflush(stdout);
}

// Catches U2 and U4 sizing off-by-ones at the quota boundary, for both
// uniform layouts.
void testUniformQuotaBoundaries()
{
    static immutable size_t[11] ones = 1;
    static immutable size_t[11] alt12 = [1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1];
    Callback[11] same = &compactBodyCb;
    foreach (round; 0 .. 4)
    {
        immutable sameLen = (round & 1) == 0;
        const(size_t)[] lens = sameLen ? ones[] : alt12[];
        immutable Q = uniformTableSize(10, sameLen ? 10 : 15, 1, sameLen);
        foreach (n; 10 .. 12)
        {
            immutable label = sameLen ? "uniform fixed quota boundary"
                                      : "uniform indexed quota boundary";
            UniformCase c;
            c.build(lens[0 .. n], same[0 .. n]);
            scope (exit) c.release();
            allocCalls(n);
            scope (exit) freeCalls();
            g_compactLens = lens.ptr;
            g_compactN = n;
            atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
            auto f = AntFarm.create(2, 8, 1, 0, 0, 1, Q);
            scope (exit) f.destroy();
            ConsumerView v;
            check(v.subscribe(f) == 0, label);
            auto tok = f.registerProducer(Tier.small);
            immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
            auto bodies = UniformBodyRange(c.entries, n);
            check((round >= 2 ? f.write(&compactBodyCb, bodies, tok)
                             : f.write(c.entries[0 .. n], tok)) == 10, label);
            check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + Q, label);
            check(tableKindAt(f, before) == (sameLen ? uniformKind(10, true) : KIND_UNIFORM),
                label);
            while (v.consumeNext()) {}
            foreach (i; 0 .. 10) check(g_calls[i] == 1, label);
            if (n == 11) check(g_calls[10] == 0, label);
            check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0, label);
            v.unsubscribe();
            f.unregisterProducer(tok);
        }
    }
    printf("testUniformQuotaBoundaries OK\n"); fflush(stdout);
}

void testUniformInferredPreparation()
{
    enum N = 12, K = 10;
    immutable quota = uniformTableSize(K, K, 1, true);
    allocCalls(N);
    scope (exit) freeCalls();
    ulong[N] words;
    foreach (i; 0 .. N) words[i] = i;
    size_t fronts, prepares, prepared;
    bool permit;
    auto bodies = PreparingBodyRange(words.ptr, 0, N, &fronts, &prepares,
        &prepared, &permit);
    auto f = AntFarm.create(2, 8, 1, 0, 0, 1, quota);
    scope (exit) f.destroy();
    ConsumerView v;
    check(v.subscribe(f) == 0, "inferred prepare subscribe");
    auto tok = f.registerProducer(Tier.small);
    TableCompletionHook hook = TableCompletionHook(null, &compactCompletion);
    atomicStore!(MemoryOrder.raw)(g_compactCompletions, 0L);
    atomicStore!(MemoryOrder.raw)(g_compactBad, 0L);
    immutable before = atomicLoad!(MemoryOrder.raw)(f.Wt);
    check(f.write(&compactOneCb, bodies, tok, DEFAULT_AVG_COST, &hook) == 0,
        "inferred prepare can reject");
    check(prepares == 1 && prepared == 0 && bodies.i == 0,
        "inferred rejected preparation preserves caller range");
    check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before && !v.consumeNext(),
        "inferred rejected preparation publishes no table");
    check(atomicLoad!(MemoryOrder.raw)(g_compactCompletions) == 0,
        "inferred rejected preparation invokes no hook");

    permit = true;
    check(f.write(&compactOneCb, bodies, tok, DEFAULT_AVG_COST, &hook) == K,
        "inferred prepare admits exact prefix after rejection");
    check(prepares == 2 && prepared == K && bodies.i == 0,
        "inferred prepare receives only accepted prefix");
    check(atomicLoad!(MemoryOrder.raw)(f.Wt) == before + quota
        && tableKindAt(f, before) == KIND_UNIFORM_FIXED,
        "inferred prepared prefix keeps fixed layout");
    while (v.consumeNext()) {}
    foreach (i; 0 .. N)
        check(g_calls[i] == (i < K ? 1 : 0), "inferred prepared exact callbacks");
    check(atomicLoad!(MemoryOrder.raw)(g_compactBad) == 0
        && atomicLoad!(MemoryOrder.raw)(g_compactCompletions) == 1,
        "inferred prepared prefix body contract and hook");
    v.unsubscribe();
    f.unregisterProducer(tok);
    printf("testUniformInferredPreparation OK\n"); fflush(stdout);
}

void runCompactAndUniform()
{
    testCompactMixedBodies();
    testCompactMultiRunBodies();
    testCompactWraparound();
    testCompactPartialAdmission();
    testCompactQuotaBoundaries();
    testCompactCallbackDispatch();

    testUniformDetection();
    testUniformExplicitForms();
    testUniformMultiRunBodies();
    testCompactWraparound(WrapLayout.uniform);
    testCompactWraparound(WrapLayout.uniformFixed);
    testUniformPartialAdmission();
    testUniformQuotaBoundaries();
    testUniformInferredPreparation();
}

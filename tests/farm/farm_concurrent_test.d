module farm_concurrent_test;

import antfarm.templates;
import core.atomic;
import core.lifetime : move;
import core.stdc.stdio : fflush, fprintf, printf, stderr, stdout;
import core.stdc.stdlib : abort, free, malloc;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import farm_common;
import std.range : hasLength, iota, isForwardRange, isInputRange, popFrontN;
import std.typecons : Tuple, tuple;

// ---------------------------------------------------------------------
// Range write overloads
// ---------------------------------------------------------------------

// Input-range write overload: a simple input range over the same malloc'd
// entries, not a D slice.
struct PayloadRange
{
    PayloadEntry* p;
    size_t len;
    size_t i;

    @property bool empty() const nothrow @nogc @safe { return i >= len; }
    @property ref PayloadEntry front() nothrow @nogc @system { return p[i]; }
    void popFront() nothrow @nogc @system { ++i; }
    @property PayloadRange save() nothrow @nogc @system { return this; }
}

// Copying this valid input range shares its cursor. It deliberately has no
// save checkpoint and must therefore be rejected by write's forward contract.
final class SharedPayloadInputRange
{
    PayloadEntry* p;
    size_t len;
    size_t i;

    this(PayloadEntry* entries, size_t count) nothrow @nogc
    {
        p = entries;
        len = count;
    }

    @property bool empty() const nothrow @nogc @safe { return i >= len; }
    @property ref PayloadEntry front() nothrow @nogc @system { return p[i]; }
    void popFront() nothrow @nogc @safe { ++i; }
}
static assert(isInputRange!SharedPayloadInputRange);
static assert(!isForwardRange!SharedPayloadInputRange);

struct CountingArgRange
{
    size_t i;
    size_t n;
    size_t* frontCalls;

    @property bool empty() const pure nothrow @nogc @safe { return i >= n; }
    @property size_t front() nothrow @nogc @system
    {
        ++*frontCalls;
        return i;
    }
    void popFront() pure nothrow @nogc @safe { ++i; }
    @property CountingArgRange save() pure nothrow @nogc @safe { return this; }
    @property size_t length() const pure nothrow @nogc @safe { return n - i; }
}

struct CountingBodyRange
{
    ulong* words;
    size_t i;
    size_t n;
    size_t* frontCalls;

    @property bool empty() const pure nothrow @nogc @safe { return i >= n; }
    @property PayloadBody front() nothrow @nogc @system
    {
        ++*frontCalls;
        return words[i .. i + 1];
    }
    void popFront() pure nothrow @nogc @safe { ++i; }
    @property CountingBodyRange save() pure nothrow @nogc @safe { return this; }
    @property size_t length() const pure nothrow @nogc @safe { return n - i; }
}

void testInputRangeWrite()
{
    auto f = AntFarm.create(2, 8, 2, 1, 8192, 4, 2048);
    scope (exit) f.destroy();

    enum N = 20;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 2 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    long expected;
    foreach (i; 0 .. N)
    {
        entries[i] = payloadEntry!testCb(bodies[i * 2 .. i * 2 + 2], i);
        ++expected;
    }

    ConsumerView v;
    check(v.subscribe(f) == 0, "subscribe before range write");
    auto tok = f.registerProducer(Tier.small);
    check(tok.valid, "register small producer");

    auto singlePass = new SharedPayloadInputRange(entries, N);
    static assert(!__traits(compiles, f.write(singlePass, tok)),
        "write must reject input ranges that cannot checkpoint");

    PayloadRange range = PayloadRange(entries, N);
    check(f.write(range, tok) == N, "write input range");
    check(v.consumeNext(), "consume range-written table");
    check(!v.consumeNext(), "no extra range table");

    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "range exact call count");
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == expected, "range total");

    v.unsubscribe();
    f.unregisterProducer(tok);
    printf("testInputRangeWrite OK\n"); fflush(stdout);
}

void testSeparateRanges()
{
    auto f = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
    scope (exit) f.destroy();

    enum N = 40;
    allocCalls(N);
    scope (exit) freeCalls();
    Callback[N] callbacks;
    ulong[N] words;
    PayloadBody[N] bodies;
    foreach (i; 0 .. N)
    {
        callbacks[i] = callbackFor!testCb1();
        words[i] = i;
        bodies[i] = words[i .. i + 1];
    }

    ConsumerView v;
    check(v.subscribe(f) == 0, "subscribe before separate-range write");
    auto tok = f.registerProducer(Tier.small);
    check(f.write(callbacks[], bodies[], tok, DEFAULT_AVG_COST) == N,
          "write separate callback/body ranges");

    check(v.consumeNext(), "consume separate-range table");
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == N,
          "separate-range table completed");

    v.unsubscribe();
    f.unregisterProducer(tok);
    printf("testSeparateRanges OK\n"); fflush(stdout);
}

void readImmutableInt(immutable(int)* p) nothrow @nogc @system {}
void takeUbyte(ubyte b) nothrow @nogc @system {}
void takeUlong(ulong v) nothrow @nogc @system {}

// Packed arguments convert implicitly or not at all: no silent narrowing and
// no mutable pointer laundered into an immutable parameter.
static assert(!argsConvert!(readImmutableInt, int*));
static assert(argsConvert!(readImmutableInt, immutable(int)*));
static assert(!argsConvert!(takeUbyte, int));
static assert(argsConvert!(takeUbyte, ubyte));
static assert(argsConvert!(takeUlong, uint));
static assert(!__traits(compiles, {
    Callback h; ulong[1] buf; int x;
    cast(void) payloadEntry!readImmutableInt(buf[], &x);
}));
static assert(!__traits(compiles, {
    Callback h; ulong[1] buf;
    cast(void) payloadEntry!takeUbyte(buf[], 1000);
}));

void testPayloadRange()
{
    auto f = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
    scope (exit) f.destroy();

    enum N = 40;
    allocCalls(2 * N);
    scope (exit) freeCalls();

    // Tuple form: fields map onto (idx, marker) of testPairCb.
    struct PairRange
    {
        size_t i, n;
        @property bool empty() const pure nothrow @nogc @safe
        {
            return i >= n;
        }
        @property Tuple!(size_t, ulong) front() pure nothrow @nogc @safe
        {
            return tuple(i + N, 1UL);
        }
        void popFront() pure nothrow @nogc @safe { ++i; }
        @property PairRange save() pure nothrow @nogc @safe { return this; }
    }

    ConsumerView v;
    check(v.subscribe(f) == 0, "subscribe before payloadRange write");
    auto tok = f.registerProducer(Tier.small);

    // Single-parameter form: element is the packed parameter itself.
    // ElementType of std.range.iota plugs straight into the single-param path.
    auto singles = payloadRange!testCb1(iota(0, N));
    check(f.write(singles, tok) == N, "payloadRange single-param write");

    // Tuple form: any arity, fields in declaration order.
    auto pairs = payloadRange!testPairCb(PairRange(0, N));
    check(f.write(pairs, tok) == N, "payloadRange tuple write");

    while (v.consumeNext()) {}
    foreach (i; 0 .. 2 * N)
        check(g_calls[i] == 1, "payloadRange exact per-payload call count");
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == 2 * N,
          "payloadRange total");

    v.unsubscribe();
    f.unregisterProducer(tok);
    printf("testPayloadRange OK\n"); fflush(stdout);
}

void testUniformRanges()
{
    // N and P exceed one 4096-word small-producer table even in the
    // index-free uniform ST layout (1 word per one-word payload, SPEC 2g).
    enum N = 5000;
    enum M = 24;
    enum F = 24;
    enum K = 8;
    enum P = 5000;
    allocCalls(N + M + F + K + P);
    scope (exit) freeCalls();

    auto f = AntFarm.create(2, 8, 1, 0, 0, 1, 4096);
    scope (exit) f.destroy();
    ConsumerView v;
    check(v.subscribe(f) == 0, "subscribe before uniform writes");
    auto tok = f.registerProducer(Tier.small);

    size_t frontCalls;
    auto jobs = payloadRange!testCb1(CountingArgRange(0, N, &frontCalls));
    static assert(isForwardRange!(typeof(jobs)));
    static assert(hasLength!(typeof(jobs)));

    size_t written;
    size_t tables;
    while (!jobs.empty)
    {
        immutable n = f.write(jobs, tok);
        if (n == 0)
        {
            while (v.consumeNext()) {}
            continue;
        }
        ++tables;
        written += n;
        check(jobs.popFrontN(n) == n, "uniform popFrontN");
        while (v.consumeNext()) {}
    }
    check(written == N && tables > 1, "uniform partial-write retry");
    check(frontCalls == N, "uniform sizing never evaluates front");

    Callback mutableHeader;
    mutableHeader = callbackFor!testCb1();
    const Callback commonHeader = mutableHeader;
    ulong[M + F] words;
    PayloadBody[M] bodies;
    foreach (i; 0 .. M)
    {
        words[i] = N + i;
        bodies[i] = words[i .. i + 1];
    }
    auto broadcast = broadcastPayloads(commonHeader, bodies[]);
    static assert(isForwardRange!(typeof(broadcast)));
    static assert(hasLength!(typeof(broadcast)));
    auto constPair = pairPayloads((&commonHeader)[0 .. 1], bodies[0 .. 1]);
    static assert(isForwardRange!(typeof(constPair)));
    check(constPair.front.call is mutableHeader,
        "const callback range pairing");
    auto unitGrains = payloadRange!testCb1(iota(0, 0), 1u);
    static assert(isForwardRange!(typeof(unitGrains)));
    check(unitGrains.empty, "empty unit-grain payloadRange");
    check(f.write(commonHeader, bodies[], tok) == M,
        "const common-callback broadcast write");
    while (v.consumeNext()) {}

    foreach (i; 0 .. F)
        words[M + i] = N + M + i;
    size_t bodyFrontCalls;
    auto fixedBodies = CountingBodyRange(
        words.ptr + M, 0, F, &bodyFrontCalls);
    check(f.write(commonHeader, fixedBodies, 1, tok) == F,
        "constant call-and-length write");
    check(bodyFrontCalls == F,
        "fixed-length sizing never evaluates body front");
    while (v.consumeNext()) {}

    // A transactional source is prepared only for the exact prefix which
    // fits the physical table, after sizing and before ring reservation.
    ulong[P] preparingWords;
    foreach (i; 0 .. P)
        preparingWords[i] = N + M + F + K + i;
    size_t preparingFrontCalls;
    size_t prepareCalls;
    size_t prepared;
    bool permitPreparation = true;
    auto preparing = PreparingBodyRange(preparingWords.ptr, 0, P,
        &preparingFrontCalls, &prepareCalls, &prepared,
        &permitPreparation);
    size_t preparingTables;
    while (!preparing.empty)
    {
        immutable count = cast(size_t) f.write(commonHeader, preparing,
            1, tok);
        check(count != 0, "transactional range write progress");
        check(preparing.popFrontN(count) == count,
            "transactional range popFrontN");
        ++preparingTables;
        while (v.consumeNext()) {}
    }
    check(preparingTables > 1 && prepareCalls == preparingTables,
        "transactional range prepared once per physical table");
    check(prepared == P && preparingFrontCalls == P,
        "transactional range prepared only emitted payloads");

    ulong rejectedWord;
    size_t rejectedFrontCalls;
    size_t rejectedPrepareCalls;
    size_t rejectedPrepared;
    bool rejectPreparation;
    auto rejected = PreparingBodyRange(&rejectedWord, 0, 1,
        &rejectedFrontCalls, &rejectedPrepareCalls, &rejectedPrepared,
        &rejectPreparation);
    immutable tailBeforeReject = atomicLoad!(MemoryOrder.acq)(f.Wt);
    check(f.write(commonHeader, rejected, 1, tok) == 0,
        "transactional range may reject before publication");
    check(atomicLoad!(MemoryOrder.acq)(f.Wt) == tailBeforeReject
            && rejectedPrepareCalls == 1 && rejectedPrepared == 0
            && rejectedFrontCalls == 0,
        "rejected transactional range leaves Farm untouched");

    Tuple!(size_t, ulong)[K] tupleArgs;
    foreach (i; 0 .. K)
        tupleArgs[i] = tuple(cast(size_t)(N + M + F + i), 2UL);
    auto tupleJobs = payloadRange!testPairCb(tupleArgs[]);
    // The quota left over from the uniform writes may admit only a prefix.
    size_t tupleWritten;
    while (tupleWritten < K)
    {
        immutable got = cast(size_t) f.write(tupleJobs, tok);
        check(got != 0, "uniform tuple index write");
        check(tupleJobs.popFrontN(got) == got, "uniform tuple popFrontN");
        tupleWritten += got;
        while (v.consumeNext()) {}
    }

    foreach (i; 0 .. N + M + F)
        check(g_calls[i] == 1, "uniform exact call count");
    foreach (i; N + M + F .. N + M + F + K)
        check(g_calls[i] == 1, "uniform tuple exact call count");
    foreach (i; N + M + F + K .. N + M + F + K + P)
        check(g_calls[i] == 1, "transactional range exact call count");
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls)
            == N + M + F + K + P,
        "uniform total");

    v.unsubscribe();
    f.unregisterProducer(tok);
    printf("testUniformRanges OK\n"); fflush(stdout);
}

// ---------------------------------------------------------------------
// Test 3: concurrent producers and consumers, exact call accounting
// ---------------------------------------------------------------------

__gshared ProdCtx p1ctx, p2ctx;

void testConcurrent()
{
    auto f = AntFarm.create(2, 8, 4, 1, 16384, 8, 4096);
    scope (exit) f.destroy();

    enum N = 6000;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 2 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    long expected;
    foreach (i; 0 .. N)
    {
        entries[i] = payloadEntry!testCb(bodies[i * 2 .. i * 2 + 2], i);
        ++expected;
    }

    auto p1 = new Thread({ producerMain(&p1ctx); });
    auto p2 = new Thread({ producerMain(&p2ctx); });
    p1ctx = ProdCtx(f, entries, N / 2, Tier.bulk);
    p2ctx = ProdCtx(f, entries + N / 2, N - N / 2, Tier.small);

    Thread[3] consumers;
    ConsCtx[3] cctx;
    foreach (i; 0 .. 3)
    {
        cctx[i] = ConsCtx(f, expected, MonoTime.currTime + 60.seconds);
        auto cc = &cctx[i];
        consumers[i] = new Thread({ consumerMain(cc); });
    }
    foreach (t; consumers) t.start();
    p1.start();
    p2.start();
    p1.join();
    p2.join();
    foreach (t; consumers) t.join();

    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "concurrent exact call count");
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == expected, "concurrent total");
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == 0, "Cf drained");
    checkQuiescentLive(f, "only the frontier Live after all consumers left");

    printf("testConcurrent OK\n"); fflush(stdout);
}

// ---------------------------------------------------------------------
// Test 4: wraparound over several laps; consumer starts late (producer
// stalls on epoch 0's Live until the consumer arrives and keeps up).
// ---------------------------------------------------------------------

void testWraparound()
{
    auto f = AntFarm.create(2, 8, 1, 1, 2048, 2, 1024);
    scope (exit) f.destroy();

    // Enough mixed-width ST entries to lap the 2^18-word ring repeatedly.
    enum N = 300000;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 3 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    long expected;
    foreach (i; 0 .. N)
    {
        immutable plen = 1 + i % 3;
        auto body = bodies[i * 3 .. i * 3 + plen];
        if (plen == 1)
            entries[i] = payloadEntry!testCb1(body, i);
        else
        {
            entries[i] = payloadEntry!testCb(body, i);
            entries[i].body = body;
        }
        ++expected;
    }

    p1ctx = ProdCtx(f, entries, N, Tier.small);
    auto p = new Thread({ producerMain(&p1ctx); });
    auto cctx = ConsCtx(f, expected, MonoTime.currTime + 60.seconds);
    auto c = new Thread({ consumerMain(&cctx); });

    p.start();
    Thread.sleep(50.msecs); // let the producer run ahead and stall on epoch 0's Live
    check(atomicLoad!(MemoryOrder.raw)(f.Wt) > 0, "producer ran ahead");
    check(atomicLoad!(MemoryOrder.raw)(f.Wt) < f.Ln, "producer blocked before lapping Live epoch 0");
    c.start();
    p.join();
    c.join();

    check(atomicLoad!(MemoryOrder.raw)(f.Wt) > 2 * f.Ln, "wrapped multiple laps");
    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "wraparound exact call count");
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == 0, "Cf drained");
    checkQuiescentLive(f, "wraparound: only the frontier Live, no references");

    printf("testWraparound OK\n"); fflush(stdout);
}

// ---------------------------------------------------------------------
// Test 6: subscribe/unsubscribe churn while production is ongoing.
// Steady consumers drain the stream; churners keep joining and leaving
// (exercising arrivals and departures with no last-of-Farm special case).
// ---------------------------------------------------------------------

__gshared shared(int) g_churnStop;

struct ChurnCtx { AntFarm* f; MonoTime deadline; }

void churnerMain(ChurnCtx* c)
{
    while (atomicLoad!(MemoryOrder.raw)(g_churnStop) == 0)
    {
        ConsumerView v;
        if (v.subscribe(c.f) >= 0)
        {
            foreach (_; 0 .. 50)
            {
                v.consumeNext();
                if (MonoTime.currTime > c.deadline)
                {
                    fprintf(stderr, "churner watchdog timeout\n");
                    abort();
                }
            }
            v.unsubscribe();
        }
        Thread.yield();
    }
}

void testChurn(size_t nsteady)
{
    auto f = AntFarm.create(2, 8, 6, 1, 4096, 4, 2048);
    scope (exit) f.destroy();

    enum N = 4000;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 2 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    long expected;
    foreach (i; 0 .. N)
    {
        entries[i] = payloadEntry!testCb(bodies[i * 2 .. i * 2 + 2], i);
        ++expected;
    }

    atomicStore!(MemoryOrder.raw)(g_churnStop, 0);
    p1ctx = ProdCtx(f, entries, N, Tier.bulk);
    auto p = new Thread({ producerMain(&p1ctx); });

    Thread[] steady = new Thread[nsteady];
    ConsCtx[] sctx = new ConsCtx[nsteady];
    auto deadline = MonoTime.currTime + 90.seconds;
    // With the idle re-walk, even a single steady consumer drains every
    // table; with more, shard coverage is a performance property, not a
    // completion requirement.
    foreach (i; 0 .. nsteady)
    {
        sctx[i] = ConsCtx(f, expected, deadline);
        auto cc = &sctx[i];
        steady[i] = new Thread({ consumerMain(cc); });
    }
    Thread[3] churners;
    ChurnCtx[3] hctx;
    foreach (i; 0 .. 3)
    {
        hctx[i] = ChurnCtx(f, deadline);
        auto hc = &hctx[i];
        churners[i] = new Thread({ churnerMain(hc); });
    }

    foreach (t; steady) t.start();
    foreach (t; churners) t.start();
    p.start();
    p.join();
    foreach (t; steady) t.join();   // steady consumers leave once all work is done
    atomicStore!(MemoryOrder.raw)(g_churnStop, 1);
    foreach (t; churners) t.join();

    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "churn exact call count");
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == 0, "Cf drained after churn");
    checkQuiescentLive(f, "only the frontier Live after churn");

    printf("testChurn(%zu) OK\n", nsteady); fflush(stdout);
}

// ---------------------------------------------------------------------
// Test 7: lossless backlog. Producer outruns consumers; A consumes part
// and unsubscribes (its unconfirmed epochs keep their Live);
// B subscribes later and drains the rest. Every payload executes
// exactly once.
// ---------------------------------------------------------------------

void testBacklog()
{
    auto f = AntFarm.create(2, 8, 2, 1, 2048, 2, 1024);
    scope (exit) f.destroy();

    enum N = 3000;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 3 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    long expected;
    foreach (i; 0 .. N)
    {
        immutable plen = 1 + i % 3;
        auto body = bodies[i * 3 .. i * 3 + plen];
        if (plen == 1)
            entries[i] = payloadEntry!testCb1(body, i);
        else
        {
            entries[i] = payloadEntry!testCb(body, i);
            entries[i].body = body;
        }
        ++expected;
    }

    p1ctx = ProdCtx(f, entries, N, Tier.small);
    auto p = new Thread({ producerMain(&p1ctx); });
    p.start();
    Thread.sleep(30.msecs); // producer fills the buffer and stalls on epoch 0's Live

    ConsumerView a;
    check(a.subscribe(f) >= 0, "A subscribes");
    foreach (_; 0 .. 20)
        a.consumeNext();
    a.unsubscribe();
    // A's departure created nothing: the epochs it left unconfirmed, and
    // those it never reached, are still Live.
    check(liveSlots(f) >= 1, "abandoned work still Live");

    ConsumerView b;
    check(b.subscribe(f) >= 0, "B subscribes");
    auto deadline = MonoTime.currTime + 60.seconds;
    while (atomicLoad!(MemoryOrder.acq)(g_totalCalls) < expected)
    {
        b.consumeNext();
        if (MonoTime.currTime > deadline)
        {
            fprintf(stderr, "backlog watchdog timeout\n");
            abort();
        }
    }
    b.unsubscribe();
    p.join();

    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "backlog exact call count");
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == 0, "Cf drained");
    checkQuiescentLive(f, "backlog drained: only the frontier stays Live");

    printf("testBacklog OK\n"); fflush(stdout);
}

// ---------------------------------------------------------------------
// Test 8: tables spanning segment boundaries, including one that fully
// spans a segment. Verifies exact execution and that no references leak.
// ---------------------------------------------------------------------

void testSpannedTables()
{
    // segCap = 2^18/8 = 32768; bulk quota 110000 allows a 100k table to
    // span ~3 segments and a 34k table to span a boundary.
    auto f = AntFarm.create(2, 8, 2, 1, 110000, 2, 1024);
    scope (exit) f.destroy();

    enum N = 64;
    allocCalls(N);
    scope (exit) freeCalls();

    auto callbacks = cast(Callback*) malloc(N * Callback.sizeof);
    scope (exit) free(callbacks);
    // One huge body (~100000 ulongs -> its table fully spans segments),
    // one large body (~34000 -> spans a boundary), the rest small.
    auto huge = cast(ulong*) malloc(100000 * ulong.sizeof);
    auto large = cast(ulong*) malloc(34000 * ulong.sizeof);
    auto small = cast(ulong*) malloc((N - 2) * 2 * ulong.sizeof);
    scope (exit) { free(huge); free(large); free(small); }
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) free(entries);

    long expected;
    foreach (i; 0 .. N)
    {
        callbacks[i] = callbackFor!testCb();
        ++expected;
    }
    foreach (i; 0 .. 100000) huge[i] = (i == 0) ? 0 : 1;    // payload 0: body[0] = index
    foreach (i; 0 .. 34000) large[i] = (i == 0) ? 1 : 1;    // payload 1
    huge[0] = 0; large[0] = 1;
    entries[0].call = callbacks[0]; entries[0].body = huge[0 .. 100000];
    entries[1].call = callbacks[1]; entries[1].body = large[0 .. 34000];
    foreach (i; 2 .. N)
    {
        small[(i - 2) * 2] = i;
        small[(i - 2) * 2 + 1] = 1;
        entries[i].call = callbacks[i]; entries[i].body = small[(i - 2) * 2 .. (i - 2) * 2 + 2];
    }
    // Order: some small tables, the huge one, the large one, more small.
    // (entries already in that order: 0 huge, 1 large, then small.)

    auto cctx = ConsCtx(f, expected, MonoTime.currTime + 60.seconds);
    auto c = new Thread({ consumerMain(&cctx); });
    c.start();
    auto tok = f.registerProducer(Tier.bulk);
    check(tok.valid, "register bulk");
    size_t off;
    while (off < N)
    {
        immutable n = f.write(entries[off .. N], tok);
        off += n;
        if (n == 0) { Thread.yield(); }
    }
    f.unregisterProducer(tok);
    c.join();

    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "spanned exact call count");
    checkQuiescentLive(f, "spanned tables: only the frontier Live, no references");
    printf("testSpannedTables OK\n"); fflush(stdout);
}

// Writes at most 12 entries per call, so every table is a small table.
void smallProducerMain(ProdCtx* c)
{
    auto tok = c.f.registerProducer(c.tier);
    if (!tok.valid) fatal("producer overregistration");
    size_t off;
    while (off < c.count)
    {
        immutable batch = c.count - off < 12 ? c.count - off : 12;
        immutable n = c.f.write(c.entries[off .. off + batch], tok);
        off += n;
        if (n == 0)
            Thread.yield();
    }
    c.f.unregisterProducer(tok);
}

// Small tables only: starvation of the single shard 0 under churn, covered
// by the carried sweeper role (and the idle re-walk backstop).
void testSmallTableChurn()
{
    auto f = AntFarm.create(2, 8, 6, 1, 4096, 4, 2048);
    scope (exit) f.destroy();

    enum N = 4000;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 2 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    long expected;
    foreach (i; 0 .. N)
    {
        entries[i] = payloadEntry!testCb(bodies[i * 2 .. i * 2 + 2], i);
        ++expected;
    }

    atomicStore!(MemoryOrder.raw)(g_churnStop, 0);
    p1ctx = ProdCtx(f, entries, N, Tier.bulk);
    auto p = new Thread({ smallProducerMain(&p1ctx); });

    Thread[2] steady;
    ConsCtx[2] sctx;
    auto deadline = MonoTime.currTime + 90.seconds;
    foreach (i; 0 .. 2)
    {
        sctx[i] = ConsCtx(f, expected, deadline);
        auto cc = &sctx[i];
        steady[i] = new Thread({ consumerMain(cc); });
    }
    Thread[2] churners;
    ChurnCtx[2] hctx;
    foreach (i; 0 .. 2)
    {
        hctx[i] = ChurnCtx(f, deadline);
        auto hc = &hctx[i];
        churners[i] = new Thread({ churnerMain(hc); });
    }

    foreach (t; steady) t.start();
    foreach (t; churners) t.start();
    p.start();
    p.join();
    foreach (t; steady) t.join();
    atomicStore!(MemoryOrder.raw)(g_churnStop, 1);
    foreach (t; churners) t.join();

    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "small-table churn exact call count");
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == 0, "Cf drained after small-table churn");
    checkQuiescentLive(f, "small-table churn: only the frontier Live, no references");

    printf("testSmallTableChurn OK\n"); fflush(stdout);
}

// H1: two small producers after the C1 idle-pin migrate. Previously a stale
// position pin on a spanning table's start starved refreshQuota.
void testMultiSmallProducers()
{
    auto f = AntFarm.create(2, 8, 2, 1, 8192, 2, 4096);
    scope (exit) f.destroy();

    enum N = 2000;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 2 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    long expected;
    foreach (i; 0 .. N)
    {
        entries[i] = payloadEntry!testCb(bodies[i * 2 .. i * 2 + 2], i);
        ++expected;
    }

    p1ctx = ProdCtx(f, entries, N / 2, Tier.small);
    p2ctx = ProdCtx(f, entries + N / 2, N - N / 2, Tier.small);
    auto p1 = new Thread({ producerMain(&p1ctx); });
    auto p2 = new Thread({ producerMain(&p2ctx); });
    ConsCtx[2] cctx;
    Thread[2] consumers;
    foreach (i; 0 .. 2)
    {
        cctx[i] = ConsCtx(f, expected, MonoTime.currTime + 60.seconds);
        auto cc = &cctx[i];
        consumers[i] = new Thread({ consumerMain(cc); });
    }
    foreach (t; consumers) t.start();
    p1.start();
    p2.start();
    p1.join();
    p2.join();
    foreach (t; consumers) t.join();

    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "multi-small exact call count");
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == expected, "multi-small total");
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == 0, "Cf drained");
    printf("testMultiSmallProducers OK\n"); fflush(stdout);
}

// ---------------------------------------------------------------------
// Quota balance, producer lifecycle churn, provenance, join, chunks
// ---------------------------------------------------------------------

private extern(C) void quotaProbeCallback(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    return;
}

void testSweptQuotaBalance()
{
    enum ulong quota = 512;
    auto f = AntFarm.create(2, 8, 1, 0, 0, 1, quota);
    scope (exit) f.destroy();
    ConsumerView view;
    check(view.subscribe(f) >= 0, "quota balance subscription");
    scope (exit) view.unsubscribe();
    auto token = f.registerProducer(Tier.small);
    scope (exit) f.unregisterProducer(token);

    // The documented producer-slot layout exposes the authoritative ledger.
    // A fresh registration does not authorize an unchecked write excursion.
    auto ledger = f.prodHashSmall + token.slot * 8 + 1;
    check(atomicLoad(*ledger) == 0, "registration waits for a checked grant");
    Callback header;

    header = &quotaProbeCallback;
    PayloadEntry[1] entries = [PayloadEntry(header, null)];
    ulong spent;
    foreach (i; 0 .. 6)
    {
        immutable before = atomicLoad(f.Wt);
        check(f.write(entries[], token) == 1, "quota balance publication");
        spent += atomicLoad(f.Wt) - before;
        check(spent < quota, "probe remains within the first grant");
        check(atomicLoad(*ledger) == quota - spent,
            "publication spends quota without automatic renewal");
    }
    while (view.consumeNext()) {}
    printf("testSweptQuotaBalance OK\n"); fflush(stdout);
}

__gshared shared(int) g_producerLifecycleReady;
__gshared shared(int) g_producerLifecycleStop;

private final class ProducerLifecycleConsumer
{
    AntFarm* farm;
    this(AntFarm* farm) { this.farm = farm; }
    void run()
    {
        ConsumerView view;
        check(view.subscribe(farm) >= 0, "producer lifecycle subscription");
        atomicFetchAdd(g_producerLifecycleReady, 1);
        while (atomicLoad(g_producerLifecycleStop) == 0)
            if (!view.consumeNext()) Thread.yield();
        while (view.consumeNext()) {}
        view.unsubscribe();
    }
}

private final class ProducerLifecycleJob
{
    AntFarm* farm;
    Tier tier;
    this(AntFarm* farm, Tier tier) { this.farm = farm; this.tier = tier; }
    void run()
    {
        PayloadEntry[] emptyBatch;
        Callback header;

        header = &quotaProbeCallback;
        PayloadEntry[1] entries = [PayloadEntry(header, null)];
        auto deadline = MonoTime.currTime + 30.seconds;
        foreach (i; 0 .. 10_000)
        {
            auto token = farm.registerProducer(tier);
            check(token.valid, "producer lifecycle has spare capacity");
            while (farm.write(entries[], token) == 0)
            {
                check(MonoTime.currTime < deadline,
                    "producer lifecycle publication timeout");
                Thread.yield();
            }
            // Even an empty write validates the authoritative quota ledger.
            // Reusing a released hash must not let the departing producer
            // clear the new registration's ledger after this call starts.
            check(farm.write(emptyBatch, token) == 0,
                "fresh producer ticket remains valid under churn");
            farm.unregisterProducer(token);
        }
    }
}

void testProducerLifecycleChurn()
{
    auto f = AntFarm.create(2, 8, 4, 8, 4096, 8, 4096);
    scope (exit) f.destroy();
    atomicStore(g_producerLifecycleReady, 0);
    atomicStore(g_producerLifecycleStop, 0);
    ProducerLifecycleConsumer[4] consumers;
    Thread[4] consumerThreads;
    foreach (i; 0 .. consumerThreads.length)
    {
        consumers[i] = new ProducerLifecycleConsumer(f);
        consumerThreads[i] = new Thread(&consumers[i].run);
        consumerThreads[i].start();
    }
    auto deadline = MonoTime.currTime + 5.seconds;
    while (atomicLoad(g_producerLifecycleReady) != consumerThreads.length)
    {
        check(MonoTime.currTime < deadline, "producer lifecycle startup timeout");
        Thread.yield();
    }
    ProducerLifecycleJob[8] jobs;
    Thread[8] threads;
    foreach (i; 0 .. threads.length)
    {
        jobs[i] = new ProducerLifecycleJob(f, i < 4 ? Tier.small : Tier.bulk);
        threads[i] = new Thread(&jobs[i].run);
    }
    foreach (thread; threads) thread.start();
    foreach (thread; threads) thread.join();
    atomicStore(g_producerLifecycleStop, 1);
    foreach (thread; consumerThreads) thread.join();
    printf("testProducerLifecycleChurn OK\n"); fflush(stdout);
}

// Cross-Farm provenance, positive side: with every token now carrying its
// issuing Farm's identity, independent Farms must keep working normally --
// ordinary writes, token transfer, slot reuse after unregister, and
// concurrent operation. (The fatal side lives in the tests/private
// death harness: cross-farm-write / cross-farm-flush / cross-farm-unregister.)
class CrossFarmWorker
{
    AntFarm* farm;
    this(AntFarm* f) { farm = f; }
    void run()
    {
        ConsumerView v;
        check(v.subscribe(farm) >= 0, "cross-farm worker subscribe");
        scope (exit) v.unsubscribe();
        auto tok = farm.registerProducer(Tier.small);
        check(tok.valid, "cross-farm worker register");
        scope (exit) farm.unregisterProducer(tok);
        Callback h;
        ulong[2] body;
        PayloadEntry[1] e = [payloadEntry!testCb(body[0 .. 2], 0)];
        foreach (_; 0 .. 64)
        {
            while (farm.write(e[], tok) == 0) pause();
            while (v.consumeNext()) {}
        }
    }
}

void testTokenMoveOnly()
{
    // A copy (explicit, by-value parameter, or through an algorithm that
    // takes elements by value) must not compile: the copy-then-invalidate
    // of the old transfer-on-copy token silently invalidated the source.
    static assert(!__traits(compiles,
    {
        Token src;
        Token dst = src;
    }));
    static assert(!__traits(compiles,
    {
        Token src;
        Token dst;
        dst = src;
    }));
    static assert(!__traits(compiles,
    {
        void takesByValue(Token taken) {}
        Token src;
        takesByValue(src);
    }));
    // Transfer is explicit: move into a local or an rvalue parameter, and
    // move-assignment into an invalid destination, all compile.
    static assert(__traits(compiles,
    {
        Token src;
        Token dst = move(src);
        Token dst2;
        dst2 = move(src);
        void takesByValue(Token taken) {}
        takesByValue(move(dst));
    }));

    enum N = 4;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 2 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    foreach (i; 0 .. N)
        entries[i] = payloadEntry!testCb(bodies[i * 2 .. i * 2 + 2], i);

    auto f = AntFarm.create(2, 8, 2, 1, 8192, 4, 2048);
    scope (exit) f.destroy();
    ConsumerView v;
    check(v.subscribe(f) >= 0, "subscribe for move-only token test");

    auto tok = f.registerProducer(Tier.small);
    check(tok.valid, "move-only test registers a token");
    Token moved = move(tok);
    check(!tok.valid, "move consumes the source token");
    check(moved.valid, "moved-into token stays valid");
    check(f.write(entries[0 .. N], moved) == N, "write with moved token");
    while (v.consumeNext()) {}
    Token reassigned;
    reassigned = move(moved);
    check(!moved.valid, "move-assignment consumes its source");
    check(reassigned.valid, "move-assignment destination valid");
    check(f.write(entries[0 .. N], reassigned) == N,
        "write with reassigned token");
    while (v.consumeNext()) {}
    f.unregisterProducer(reassigned);
    check(!reassigned.valid, "unregistered moved token invalid");
    v.unsubscribe();
    printf("testTokenMoveOnly OK\n"); fflush(stdout);
}

void testCrossFarmProvenance()
{
    enum N = 8;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 2 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    foreach (i; 0 .. N)
        entries[i] = payloadEntry!testCb(bodies[i * 2 .. i * 2 + 2], i);

    auto fa = AntFarm.create(2, 8, 2, 1, 8192, 4, 2048);
    scope (exit) fa.destroy();
    auto fb = AntFarm.create(2, 8, 2, 1, 8192, 4, 2048);
    scope (exit) fb.destroy();

    ConsumerView va;
    check(va.subscribe(fa) >= 0, "subscribe farm A");
    ConsumerView vb;
    check(vb.subscribe(fb) >= 0, "subscribe farm B");

    auto ta = fa.registerProducer(Tier.small);
    check(ta.valid, "register on farm A");
    auto tb = fb.registerProducer(Tier.small);
    check(tb.valid, "register on farm B");
    // Identical registration histories still produce identical slot hashes;
    // provenance, not the hash, is what distinguishes the tickets now.
    check(ta.hash == tb.hash, "matching histories collide in the slot hash");

    // Ordinary writes on each farm, consumed by that farm's own view.
    check(fa.write(entries[0 .. 4], ta) == 4, "write farm A");
    check(fb.write(entries[4 .. 8], tb) == 4, "write farm B");
    while (va.consumeNext()) {}
    while (vb.consumeNext()) {}
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == N, "both farms executed");

    // Token transfer stays a same-farm transfer: the source is consumed and
    // the destination carries the provenance.
    Token ta2 = move(ta);
    check(!ta.valid, "transfer consumes source");
    check(ta2.valid, "transfer destination valid");
    check(fa.write(entries[0 .. 2], ta2) == 2, "write with transferred token");
    while (va.consumeNext()) {}

    // Unregister then re-register: slot reuse on each farm keeps working.
    fa.unregisterProducer(ta2);
    check(!ta2.valid, "unregistered token invalid");
    fb.unregisterProducer(tb);
    auto ta3 = fa.registerProducer(Tier.small);
    check(ta3.valid, "re-register farm A");
    auto tb3 = fb.registerProducer(Tier.small);
    check(tb3.valid, "re-register farm B");
    check(fa.write(entries[2 .. 4], ta3) == 2, "write after reuse on farm A");
    check(fb.write(entries[6 .. 8], tb3) == 2, "write after reuse on farm B");
    while (va.consumeNext()) {}
    while (vb.consumeNext()) {}
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == N + 2 + 4, "reuse executed");

    // Concurrent Farms: two threads each register, write, consume, and
    // unregister on their own Farm at the same time.
    auto wa = new CrossFarmWorker(fa);
    auto wb = new CrossFarmWorker(fb);
    auto tha = new Thread(&wa.run);
    auto thb = new Thread(&wb.run);
    tha.start();
    thb.start();
    tha.join();
    thb.join();
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == N + 2 + 4 + 128,
        "concurrent farms executed");

    va.unsubscribe();
    vb.unsubscribe();
    fa.unregisterProducer(ta3);
    fb.unregisterProducer(tb3);
    printf("testCrossFarmProvenance OK\n"); fflush(stdout);
}

// Same-shard plain-write completion join.
//
// Both consumers claim different 1-payload runs of shard 0 (smallThreshold
// is uint.max, so the table is not split across shards; MAX_AVG_COST makes
// chunk size 1). The handshake before the plain writes is relaxed. There is
// no test-side release after those writes, so a missing Farm join cannot hide
// behind the test.
//
// Mutation check, do not leave applied: in processShard, change
//   atomicFetchAdd!(MemoryOrder.acq_rel)(*shc, cast(ulong) runlen)
// back to MemoryOrder.raw, rebuild the Farm TSan binary, and run
//   ANTFARM_HUGE_PAGES=0 TSAN_OPTIONS=history_size=7:halt_on_error=1 \
//     ./antfarm_test_tsan join-only
// ThreadSanitizer reports a data race in joined (exit 66). Acquire/release
// passes with no TSan warning.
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
void joinAbort() nothrow @nogc @system
{
    fprintf(stderr, "FAIL same-shard join\n");
    abort();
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
extern(C) void joinWorkAlt(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    joinWork(body.ptr, body.length);
}
extern(C) void joined(void* p) nothrow @nogc @system
{
    auto probe = cast(JoinProbe*) p;
    if (probe.values[0] != 1 || probe.values[1] != 2) joinAbort();
    if (atomicFetchAdd!(MemoryOrder.rel)(probe.done, 1u) != 0) joinAbort();
}
void testSameShardPlainWriteJoin()
{
    foreach (acrossShards; [false, true])
    {
        auto farm = AntFarm.create(2, 8, 9, 0, 0, 1, 8192,
            acrossShards ? 1 : uint.max);
        scope(exit) farm.destroy();
        auto token = farm.registerProducer(Tier.small);
        scope(exit) farm.unregisterProducer(token);
        ConsumerView[7] observers;
        if (acrossShards) foreach (ref observer; observers)
            check(observer.subscribe(farm) >= 0, "join observer subscribe");
        scope(exit) if (acrossShards) foreach (ref observer; observers) observer.unsubscribe();
        shared uint stop, started;
        Thread[2] threads;
        foreach (i; 0 .. threads.length)
        {
            threads[i] = new Thread({
                ConsumerView view;
                if (view.subscribe(farm) < 0) joinAbort();
                scope(exit) view.unsubscribe();
                atomicFetchAdd(started, 1u);
                while (atomicLoad(stop) == 0)
                    if (!view.consumeNext()) pause();
                while (view.consumeNext()) {}
            });
            threads[i].start();
        }
        auto startDeadline = MonoTime.currTime + 10.seconds;
        while (atomicLoad(started) < threads.length)
            check(MonoTime.currTime < startDeadline, "join consumers did not start");
        foreach (_; 0 .. 30)
        {
            JoinProbe probe;
            TableCompletionHook hook = TableCompletionHook(&probe, &joined);
            Callback[2] callbacks;
            callbacks[0] = &joinWork;
            callbacks[1] = &joinWorkAlt;
            ulong[3][2] words = [[cast(ulong) &probe, 0, 0], [cast(ulong) &probe, 1, 0]];
            PayloadBody[2] bodies = [words[0][0 .. 2], words[1][]];
            PayloadEntry[2] entries = [PayloadEntry(callbacks[0], bodies[0]),
                PayloadEntry(callbacks[1], bodies[1])];
            ulong n;
            final switch (_ % 6)
            {
            case 0: n = farm.write(callbacks[0], JoinBodies(&probe), 2, token, MAX_AVG_COST, &hook); break;
            case 1: n = farm.write(entries[], token, MAX_AVG_COST, &hook); break;
            case 2:
                import std.algorithm.iteration : map;
                n = farm.write(entries[].map!(e => e), token, MAX_AVG_COST, &hook); break;
            case 3: n = farm.write(callbacks[], bodies[], token, MAX_AVG_COST, &hook); break;
            case 4: n = farm.write(callbacks[0], bodies[], token, MAX_AVG_COST, &hook); break;
            case 5: n = farm.write(callbacks[0], JoinBodies(&probe), 2, token, MAX_AVG_COST, &hook); break;
            }

            check(n == 2, "join table was not fully admitted");
            auto deadline = MonoTime.currTime + 10.seconds;
            while (atomicLoad!(MemoryOrder.acq)(probe.done) == 0)
                check(MonoTime.currTime < deadline, "join timeout");
        }
        atomicStore(stop, 1u);
        foreach (t; threads) t.join();
    }
    printf("PASS same/cross-shard plain-write completion join, all write forms\n"); fflush(stdout);
}

// Spec 7a chunk boundaries. A wholesale table (smallThreshold is uint.max) is
// claimed in runs of `128 >> avgCost` entries by the consumers of shard 0. The
// callback of entry 0 holds its run open until a second thread has executed an
// entry of the table, so that thread owns the second claim and no thread can
// take two runs. A table of three chunks must then split exactly as
// [0, chunk) on one thread and [chunk, 2 * chunk) on the other: a smaller
// chunk would hand the first run's tail to the second thread, and a larger
// one would fold the second run into the first. The expected chunks below are
// literals on purpose: they pin MAX_CHUNK = 128 and the default class.
__gshared size_t g_chunkTableN;
shared ulong[3 * 128] g_chunkOwner;
shared uint g_chunkCalls;
shared ulong g_chunkNextId;
ulong t_chunkId; // thread-local: set once per consumer thread
void chunkAbort() nothrow @nogc @system
{
    fprintf(stderr, "FAIL chunk boundary probe timed out\n");
    abort();
}
bool chunkOtherThreadRan(ulong me) nothrow @nogc @system
{
    foreach (j; 1 .. atomicLoad!(MemoryOrder.raw)(g_chunkTableN))
    {
        immutable owner = atomicLoad!(MemoryOrder.acq)(g_chunkOwner[j]);
        if (owner != 0 && owner != me) return true;
    }
    return false;
}
extern(C) void chunkProbeWork(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    immutable i = cast(size_t) body[0];
    immutable me = t_chunkId;
    atomicStore!(MemoryOrder.rel)(g_chunkOwner[i], me);
    if (i == 0)
    {
        immutable deadline = MonoTime.currTime + 10.seconds;
        while (!chunkOtherThreadRan(me))
        {
            if (MonoTime.currTime > deadline) chunkAbort();
            pause();
        }
    }
    atomicFetchAdd!(MemoryOrder.rel)(g_chunkCalls, 1u);
    return;
}
shared uint g_chunkHookDone;
extern(C) void chunkHookDone(void*) nothrow @nogc @system
{
    atomicStore!(MemoryOrder.rel)(g_chunkHookDone, 1u);
}
final class ChunkRig
{
    AntFarm* farm;
    Token token;
    shared uint stop, started;
    Thread[2] threads;
    Callback header;
    ulong[3 * 128] ids;
    PayloadEntry[3 * 128] entries;
    Callback[3 * 128] headerPtrs;
    PayloadBody[3 * 128] bodies;
    TableCompletionHook hook;

    this()
    {
        farm = AntFarm.create(2, 8, 2, 0, 0, 1, 8192, uint.max);
        token = farm.registerProducer(Tier.small);
        foreach (i; 0 .. threads.length)
        {
            threads[i] = new Thread({
                t_chunkId = atomicFetchAdd(g_chunkNextId, 1UL) + 1;
                ConsumerView view;
                if (view.subscribe(farm) < 0) chunkAbort();
                scope(exit) view.unsubscribe();
                atomicFetchAdd(started, 1u);
                while (atomicLoad(stop) == 0)
                    if (!view.consumeNext()) pause();
                while (view.consumeNext()) {}
            });
            threads[i].start();
        }
        auto startDeadline = MonoTime.currTime + 10.seconds;
        while (atomicLoad(started) < threads.length)
            check(MonoTime.currTime < startDeadline, "chunk consumers did not start");

        header = &chunkProbeWork;
        hook = TableCompletionHook(null, &chunkHookDone);
        foreach (i; 0 .. entries.length)
        {
            ids[i] = i;
            bodies[i] = ids[i .. i + 1];
            headerPtrs[i] = header;
            entries[i] = PayloadEntry(header, bodies[i]);
        }
    }

    void finish()
    {
        atomicStore(stop, 1u);
        foreach (t; threads) t.join();
        farm.unregisterProducer(token);
        farm.destroy();
    }

    // Runs one table of `3 * chunk` entries through `write` and checks the
    // split. `write` returns the entries admitted.
    void expectSplit(size_t chunk, scope size_t delegate(size_t n) write,
                     const(char)[] label)
    {
        immutable n = 3 * chunk;
        atomicStore!(MemoryOrder.raw)(g_chunkTableN, n);
        foreach (ref o; g_chunkOwner) atomicStore!(MemoryOrder.raw)(o, 0UL);
        atomicStore!(MemoryOrder.raw)(g_chunkCalls, 0u);
        atomicStore!(MemoryOrder.raw)(g_chunkHookDone, 0u);
        check(write(n) == n, label);
        auto deadline = MonoTime.currTime + 10.seconds;
        while (atomicLoad!(MemoryOrder.acq)(g_chunkCalls) != n)
            check(MonoTime.currTime < deadline, "chunk table timeout");
        immutable first = atomicLoad!(MemoryOrder.raw)(g_chunkOwner[0]);
        immutable second = atomicLoad!(MemoryOrder.raw)(g_chunkOwner[chunk]);
        check(first != 0 && second != 0 && first != second, label);
        foreach (i; 0 .. chunk)
            check(atomicLoad!(MemoryOrder.raw)(g_chunkOwner[i]) == first, label);
        foreach (i; chunk .. 2 * chunk)
            check(atomicLoad!(MemoryOrder.raw)(g_chunkOwner[i]) == second, label);
    }
}
void testChunkBoundariesPerClass()
{
    auto rig = new ChunkRig;
    // Class k claims 128 >> k entries: classes 0 .. 7.
    static immutable size_t[8] chunks = [128, 64, 32, 16, 8, 4, 2, 1];
    foreach (avgCost; 0 .. chunks.length)
        rig.expectSplit(chunks[avgCost],
            (size_t n) => rig.farm.write(rig.entries[0 .. n], rig.token, cast(uint) avgCost),
            "explicit avgCost chunk split");
    rig.finish();
    printf("PASS chunk boundaries for cost classes 0..7\n");
    fflush(stdout);
}
// Every write overload without an avgCost argument publishes the default
// class: claims of exactly 16 entries (the literal pins DEFAULT_AVG_COST = 3).
void testDefaultAvgCostChunk()
{
    import std.algorithm.iteration : map;
    auto rig = new ChunkRig;
    enum chunk = 16;
    rig.expectSplit(chunk, (size_t n) => rig.farm.write(rig.entries[0 .. n], rig.token),
        "default write(PayloadEntry[]) chunk");
    rig.expectSplit(chunk,
        (size_t n) => rig.farm.write(iota(n).map!(i => rig.entries[i]), rig.token),
        "default write(range) chunk");
    rig.expectSplit(chunk,
        (size_t n) => rig.farm.write(rig.headerPtrs[0 .. n], rig.bodies[0 .. n], rig.token),
        "default write(callbacks, bodies) chunk");
    rig.expectSplit(chunk,
        (size_t n) => rig.farm.write(rig.header, rig.bodies[0 .. n], rig.token),
        "default broadcast write chunk");
    rig.expectSplit(chunk,
        (size_t n) => rig.farm.write(rig.header, rig.bodies[0 .. n], 1UL, rig.token),
        "default broadcast write(bodyWords) chunk");
    rig.expectSplit(chunk,
        (size_t n) => rig.farm.write(rig.header, rig.bodies[0 .. n], 1UL, rig.token, DEFAULT_AVG_COST, &rig.hook),
        "default hooked write chunk");
    auto doneDeadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad!(MemoryOrder.acq)(g_chunkHookDone) == 0)
        check(MonoTime.currTime < doneDeadline, "default hooked write hook did not run");
    rig.finish();
    printf("PASS default write overloads claim 16 entries\n");
    fflush(stdout);
}
// Hardcoded pins for the class constants and the chunk-to-class helper.
static assert(MAX_CHUNK == 128 && MAX_AVG_COST == 7 && DEFAULT_AVG_COST == 3);
static assert(avgCostForChunk(128) == 0 && avgCostForChunk(1000) == 0);
static assert(avgCostForChunk(32) == 2 && avgCostForChunk(16) == 3);
static assert(avgCostForChunk(8) == 4 && avgCostForChunk(1) == 7);
static assert(avgCostForChunk(0) == 7 && avgCostForChunk(24) == 3);

// Regression: Wt reservation must be acq_rel (spec 5a, 9). P spends a quota
// balance granted before Q drives the ring through several laps; the
// consumer's callback reads ring body words plainly. With a release-only
// reservation, P's ring stores have no happens-before with those reads (TSan
// reported races with the historical full-header fixture). Handshakes are
// relaxed so the test supplies no synchronization of its own. The ST fixture
// uses enough compact records for several laps; its TSan negative control
// must be re-established on Linux before claiming equivalent race sensitivity.
__gshared AntFarm* g_staleFarm;
shared int g_stalePReady, g_staleQDone;
shared long g_staleCalls;
shared ulong g_staleObserved;
enum STALE_N = 400_000;
extern(C) void staleQuotaCb(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    atomicStore!(MemoryOrder.raw)(g_staleObserved, body[0] + body[1]); // plain ring reads
    atomicFetchAdd!(MemoryOrder.raw)(g_staleCalls, 1L);
    return;
}
void staleQuotaPaused()
{
    auto tok = g_staleFarm.registerProducer(Tier.small);
    Callback h;
    h = &staleQuotaCb;
    ulong[2] body = [1, 2];
    PayloadEntry[1] e = [PayloadEntry(h, body[])];
    while (g_staleFarm.write(e[], tok) == 0) Thread.yield();
    atomicStore!(MemoryOrder.raw)(g_stalePReady, 1);
    while (atomicLoad!(MemoryOrder.raw)(g_staleQDone) == 0) Thread.yield();
    // Spends the original grant after Q has lapped the ring.
    check(g_staleFarm.write(e[], tok) == 1, "stale quota write");
    g_staleFarm.unregisterProducer(tok);
}
void staleQuotaMoving()
{
    while (atomicLoad!(MemoryOrder.raw)(g_stalePReady) == 0) Thread.yield();
    auto tok = g_staleFarm.registerProducer(Tier.small);
    Callback h;
    h = &staleQuotaCb;
    ulong[2] body = [3, 4];
    auto entries = cast(PayloadEntry*) malloc(STALE_N * PayloadEntry.sizeof);
    scope (exit) free(entries);
    foreach (i; 0 .. STALE_N) entries[i] = PayloadEntry(h, body[]);
    size_t off;
    while (off < STALE_N)
    {
        off += g_staleFarm.write(entries[off .. STALE_N], tok);
        Thread.yield();
    }
    atomicStore!(MemoryOrder.raw)(g_staleQDone, 1);
    g_staleFarm.unregisterProducer(tok);
}
void staleQuotaConsume()
{
    ConsumerView v;
    check(v.subscribe(g_staleFarm) >= 0, "stale quota subscribe");
    while (atomicLoad!(MemoryOrder.raw)(g_staleCalls) < STALE_N + 2)
        if (!v.consumeNext()) Thread.yield();
    v.unsubscribe();
}
void testStaleQuotaReuse()
{
    g_staleFarm = AntFarm.create(2, 8, 1, 0, 0, 2, 4096);
    atomicStore!(MemoryOrder.raw)(g_stalePReady, 0);
    atomicStore!(MemoryOrder.raw)(g_staleQDone, 0);
    atomicStore!(MemoryOrder.raw)(g_staleCalls, 0L);
    auto c = new Thread(&staleQuotaConsume);
    auto p = new Thread(&staleQuotaPaused);
    auto q = new Thread(&staleQuotaMoving);
    c.start(); p.start(); q.start();
    p.join(); q.join(); c.join();
    check(atomicLoad!(MemoryOrder.raw)(g_staleFarm.Wt) > 2 * g_staleFarm.Ln,
        "stale quota test lapped the ring");
    g_staleFarm.destroy();
    g_staleFarm = null;
    printf("testStaleQuotaReuse OK\n"); fflush(stdout);
}

module farm_sanity_test;

import antfarm.templates;
import core.atomic;
import core.stdc.stdio : fflush, printf, stdout;
import core.stdc.stdlib : free, malloc;
import farm_common;

// ---------------------------------------------------------------------
// Test 1: geometry, arithmetic, canFit, Live membership
// ---------------------------------------------------------------------

void testMagicWrap()
{
    void probe(bool huge, const(char)[] label)
    {
        auto f = AntFarm.create(2, 8, 1, 1, 2048, 1, 512,
            DEFAULT_SMALL_TABLE_THRESHOLD, huge);
        scope (exit) f.destroy();
        if (huge && !f.usedLargePages)
            return; // ANTFARM_HUGE_PAGES=0
        auto p = cast(ulong*) f.buf;
        p[0] = 0x1111_2222_3333_4444UL;
        p[f.Ln - 1] = 0xAAAA_BBBB_CCCC_DDDDUL;
        check(p[f.Ln] == p[0], label);
        check(p[2 * f.Ln - 1] == p[f.Ln - 1], label);
        p[f.Ln] = 0x5555_6666_7777_8888UL;
        check(p[0] == 0x5555_6666_7777_8888UL, label);
    }
    probe(false, "wrap 4K");
    probe(true, "wrap large pages");
    printf("testMagicWrap OK\n"); fflush(stdout);
}

void testRingSizeUnits()
{
    foreach (mib; [1u, 2u, 4u, 8u])
    {
        auto f = AntFarm.create(ringMiB: mib, k: 8, expectedConsumers: 1,
                                maxBulk: 0, maxSmall: 1, quotaSmall: 512);
        check(f.Ln == cast(ulong) mib << ULONGS_PER_MIB_SHIFT,
            "ringMiB maps to Ln ulongs");
        check(f.bufBytes == cast(ulong) mib * 1024 * 1024, "ring bytes");
        f.destroy();
    }
    check(ringMiBFromUlongs(1UL << 17) == 1, "2^17 ulongs is 1 MiB");
    check(ringMiBFromUlongs(1UL << 18) == 2, "2^18 ulongs is 2 MiB");
    check(ringMiBFromUlongs(1UL << 20) == 8, "2^20 ulongs is 8 MiB");
    printf("testRingSizeUnits OK\n"); fflush(stdout);
}

void testCheckGeometry()
{
    void rejects(FarmCreateError e, string detail, string what)
    {
        check(e.kind == FarmCreateFailure.geometry, what);
        check(e.detail == detail, what);
        check(e.osError == 0, what);
    }
    enum kMsg = "K must be a power of 2 in [2, KMAX]";
    enum ringMsg = "ringMiB must be a power of 2 >= 1 (the ring size is in MiB, not ulongs)";
    enum exmaxMsg = "Exmax exceeds K-1 segments' capacities";
    check(AntFarm.checkGeometry(8, 8, 4, 2, 0, 16, 4096).kind == FarmCreateFailure.none,
        "create defaults accepted");
    check(AntFarm.checkGeometry(8, 8, 4, 2, 0, 16, 4096) == FarmCreateError.init,
        "accepted geometry is FarmCreateError.init");
    rejects(AntFarm.checkGeometry(8, 1, 4, 0, 0, 1, 4096), kMsg, "k 1");
    rejects(AntFarm.checkGeometry(8, 3, 4, 0, 0, 1, 4096), kMsg, "k 3");
    rejects(AntFarm.checkGeometry(8, KMAX * 2, 4, 0, 0, 1, 4096), kMsg, "k > KMAX");
    rejects(AntFarm.checkGeometry(0, 8, 4, 0, 0, 1, 4096), ringMsg, "ringMiB below minimum");
    check(AntFarm.checkGeometry(1, 8, 4, 0, 0, 1, 4096).kind == FarmCreateFailure.none, "1 MiB ring accepted");
    rejects(AntFarm.checkGeometry(6, 8, 4, 0, 0, 1, 4096), ringMsg, "ringMiB not a power of 2");
    rejects(AntFarm.checkGeometry(MAX_RING_MIB * 2, 8, 4, 0, 0, 1, 4096),
        "ringMiB exceeds MAX_RING_MIB (the ring size is in MiB, not ulongs)", "ringMiB above maximum");
    // "segment capacity too small" is subsumed: MIN_RING_MIB with KMAX
    // segments still gives 2^13 ulongs per segment.
    check(AntFarm.checkGeometry(MIN_RING_MIB, KMAX, 1, 0, 0, 1, 64).kind == FarmCreateFailure.none,
        "smallest ring with KMAX segments");
    rejects(AntFarm.checkGeometry(8, 8, 0, 0, 0, 1, 4096), "expected consumers must be > 0", "consumers 0");
    rejects(AntFarm.checkGeometry(8, 8, 4, 0, 0, 1, 0), "small quota must be > 0", "small quota 0");
    rejects(AntFarm.checkGeometry(8, 8, 4, 0, 0, 0, 4096), "no producer capacity configured", "no producers");
    // 2 MiB, K 8: segCap 32768 ulongs, so Exmax may be at most 7 * 32768.
    check(AntFarm.checkGeometry(2, 8, 1, 0, 0, 1, 7 * 32768).kind == FarmCreateFailure.none,
        "Exmax at (K-1)*segCap");
    rejects(AntFarm.checkGeometry(2, 8, 1, 0, 0, 1, 7 * 32768 + 1), exmaxMsg, "Exmax above (K-1)*segCap");
    rejects(AntFarm.checkGeometry(2, 8, 1, 1, 0, 1, 6 * 32768 + 1), exmaxMsg,
        "auto bulk quota (segCap) counts toward Exmax");
    // "quota exceeds Exmax" needs a wrapped Exmax; overflow is rejected first.
    rejects(AntFarm.checkGeometry(8, 8, 4, 0, 0, uint.max, ulong.max), exmaxMsg, "small product overflow");
    rejects(AntFarm.checkGeometry(8, 8, 4, 2, ulong.max / 2 + 1, 0, 0), exmaxMsg, "bulk product overflow");
    rejects(AntFarm.checkGeometry(8, 8, 4, 1, ulong.max, 1, 1), exmaxMsg, "quota sum overflow");
    rejects(AntFarm.checkGeometry(8, 8, 4, uint.max, 1, 1, 1), exmaxMsg,
        "producer count sum does not wrap to zero");
    // Disabled tiers are normalized before validation.
    check(AntFarm.checkGeometry(8, 8, 4, 0, ulong.max, 1, 4096).kind == FarmCreateFailure.none,
        "disabled bulk quota ignored");
    check(AntFarm.checkGeometry(8, 8, 4, 1, 0, 0, ulong.max).kind == FarmCreateFailure.none,
        "disabled small quota ignored");
    printf("testCheckGeometry OK\n"); fflush(stdout);
}

void testTryCreate()
{
    FarmCreateError error;
    check(AntFarm.tryCreate(8, 3, 4, 0, 0, 1, 4096, DEFAULT_SMALL_TABLE_THRESHOLD, false, &error) is null,
        "tryCreate rejects K 3");
    check(error.kind == FarmCreateFailure.geometry, "tryCreate geometry kind");
    check(error.detail == "K must be a power of 2 in [2, KMAX]", "tryCreate geometry detail");
    check(AntFarm.tryCreate(8, 8, 0) is null, "tryCreate without an error pointer");

    version (Posix)
    {
        import core.stdc.stdlib : getenv;
        import core.sys.posix.stdlib : setenv, unsetenv;
        import std.string : fromStringz, toStringz;
        auto saved = getenv("ANTFARM_HUGE_PAGES");
        immutable savedValue = saved is null ? null : fromStringz(saved).idup;
        setenv("ANTFARM_HUGE_PAGES", "bogus", 1);
        auto bogus = AntFarm.tryCreate(2, 8, 1, 0, 0, 1, 4096,
            DEFAULT_SMALL_TABLE_THRESHOLD, false, &error);
        if (savedValue is null) unsetenv("ANTFARM_HUGE_PAGES");
        else setenv("ANTFARM_HUGE_PAGES", savedValue.toStringz, 1);
        check(bogus is null, "tryCreate rejects ANTFARM_HUGE_PAGES=bogus");
        check(error.kind == FarmCreateFailure.hugePagesSetting, "hugePagesSetting kind");
        check(error.detail == "ANTFARM_HUGE_PAGES must be 0 or 1", "hugePagesSetting detail");
    }

    auto f = AntFarm.tryCreate(2, 8, 1, 0, 0, 1, 4096, DEFAULT_SMALL_TABLE_THRESHOLD, false, &error);
    check(f !is null, "tryCreate success");
    check(error == FarmCreateError.init, "tryCreate success clears the error");
    check(f.Ln == 2UL << ULONGS_PER_MIB_SHIFT && f.maxSmall == 1 && f.quotaSmall == 4096,
        "tryCreate geometry");
    auto tok = f.registerProducer(Tier.small);
    check(tok.valid, "tryCreate Farm registers a producer");
    f.unregisterProducer(tok);
    f.destroy();
    printf("testTryCreate OK\n"); fflush(stdout);
}

void testArithmetic()
{
    check(sqcsOf(1) == 1, "sqcsOf(1)");
    check(sqcsOf(2) == 1, "sqcsOf(2)");
    check(sqcsOf(3) == 2, "sqcsOf(3)");
    check(sqcsOf(4) == 2, "sqcsOf(4)");
    check(sqcsOf(5) == 3, "sqcsOf(5)");
    check(sqcsOf(100) == 10, "sqcsOf(100)");
    check(sqcsOf(128) == 12, "sqcsOf(128)");
    check(sentinelOf(0) != sentinelOf(1), "sentinel distinct");
    check(sentinelOf(0) != 0, "sentinel nonzero");
    // shard partition (spec 7a) sums to Tlen
    foreach (tlen; 64 .. 200)
        foreach (sq; 1 .. 13)
        {
            immutable shbase = tlen / sq, shrm = tlen % sq;
            ulong sum = 0;
            foreach (shi; 0 .. sq)
                sum += shi < shrm ? shbase + 1 : shbase;
            check(sum == tlen, "shard partition");
        }
    printf("testArithmetic OK\n"); fflush(stdout);
}

void testCanFit()
{
    auto f = AntFarm.create(2, 4, 9, 1, 2048, 1, 512);
    scope(exit) f.destroy();
    Callback header;
    header = callbackFor!testCb();
    foreach (tier; [Tier.small, Tier.bulk])
    {
        immutable quota = tier == Tier.small ? 512UL : 2048UL;
        check(f.canFit(header, quota - 37, tier), "canFit exact boundary");
        check(!f.canFit(header, quota - 36, tier), "canFit one word over");
        foreach(words; [ulong.max, ulong.max - 16, ulong.max - 40])
            check(!f.canFit(header, words, tier), "canFit overflow");
        header = null;
        check(!f.canFit(header, 0, tier), "canFit null callback");
        header = callbackFor!testCb();
    }
    ConsumerView[9] views;
    foreach(ref view; views) check(view.subscribe(f) >= 0, "canFit subscribe");
    check(f.canFit(header, 459, Tier.small), "canFit grown consumer boundary");
    check(!f.canFit(header, 460, Tier.small), "canFit grown consumer overflow");
    foreach(ref view; views) view.unsubscribe();
    check(f.canFit(header, 475, Tier.small), "canFit after consumer departure");
    printf("testCanFit OK\n");
}

// Live is epoch-owned: membership changes neither discharge it nor create
// extra Live units. Exercise shared leaves and cached leaf identity at every K.
void testLiveMembership()
{
    foreach (k; [2u, 4u, 8u, 16u])
    {
        auto f = AntFarm.create(1, k, 64, 0, 0, 1, 512);
        scope (exit) f.destroy();
        checkQuiescentLive(f, "constructed Farm: Live frontier, no membership or pins");
        ConsumerView invalid;
        check(invalid.subscribeOnce(null) == SUBSCRIBE_INVALID, "null Farm rejected");
        invalid.unsubscribe();
        check(!invalid.hasRef && invalid.F is null, "invalid/default view remains detached");

        ConsumerView[27] views;
        foreach (i, ref v; views)
        {
            check(v.subscribeOnce(f) == 0, "empty epoch 0 subscription succeeds");
            check(v.oldestEi == 0 && v.newestEi == 0, "new view holds one epoch");
            checkStableTallies(f, cast(long) i + 1, "arrival propagates occupied leaves only");
            immutable sq = atomicLoad(f.stats[0].sqcs);
            check(lowHalf(f, 0) == LIVE + (i + 1 < sq ? i + 1 : sq),
                "Live remains one bit while consumers share leaves");
        }
        check(views[0].subscribeOnce(f) == SUBSCRIBE_INVALID, "already attached rejected");
        checkStableTallies(f, views.length, "invalid attempt leaves all tallies unchanged");

        // Scheduler nudges must not change which leaf a held reference drops.
        views[0].IDc += 1;
        long members = views.length;
        foreach (parity; 0 .. 2)
            for (size_t i = parity; i < views.length; i += 2)
            {
                views[i].unsubscribe();
                --members;
                checkStableTallies(f, members, "departure drops its cached leaf");
                check((lowHalf(f, 0) & LIVE) != 0, "departure never discharges an open epoch");
                views[i].unsubscribe();
                checkStableTallies(f, members, "repeated unsubscribe is a no-op");
            }
        checkQuiescentLive(f, "empty Farm still has exactly its constructed Live");
    }
    printf("testLiveMembership OK\n"); fflush(stdout);
}

// ---------------------------------------------------------------------
// Test 2: single-threaded end to end, Live lifecycle, resubscription
// ---------------------------------------------------------------------

void testSingleThreaded()
{
    auto f = AntFarm.create(2, 8, 2, 1, 8192, 4, 2048);
    scope (exit) f.destroy();

    // Epoch 0 is constructed Live, blocking reclamation of segment 0.
    check(lowHalf(f, 0) == LIVE, "epoch 0 Live at construction");
    foreach (ki; 1 .. 8)
        check(lowHalf(f, cast(uint) ki) == 0, "other Rt zero");

    enum N = 20;
    allocCalls(N);
    scope (exit) freeCalls();

    auto bodies = cast(ulong*) malloc(N * 2 * ulong.sizeof);
    auto entries = cast(PayloadEntry*) malloc(N * PayloadEntry.sizeof);
    scope (exit) { free(bodies); free(entries); }
    foreach (i; 0 .. N)
    {
        entries[i] = payloadEntry!testCb(bodies[i * 2 .. i * 2 + 2], i);
    }
    immutable expected = N;

    ConsumerView v;
    immutable r = v.subscribe(f);
    check(r == 0, "first subscribe returns epoch 0");
    // The first reference leaves Live alone: epoch 0 is still unconfirmed.
    check(lowHalf(f, 0) == (LIVE | 1), "epoch 0 Live with one consumer ref");
    checkNoLeftoverSub(f, "no leftover Sub after first subscribe");

    auto tok = f.registerProducer(Tier.small);
    check(tok.valid, "register small producer");
    check(f.write(entries[0 .. 10], tok) == 10, "write first 10");
    check(f.write(entries[10 .. 20], tok) == 10, "write second 10");

    // Consume the two tables; third call finds nothing published.
    check(v.consumeNext(), "consume table 1");
    check(v.consumeNext(), "consume table 2");
    check(!v.consumeNext(), "no third table");

    foreach (i; 0 .. N)
        check(g_calls[i] == 1, "exact call count");
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == expected, "total calls");

    v.unsubscribe();
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == 0, "Cf back to 0");
    // Leaving created no protection: the unconfirmed frontier epoch keeps
    // the Live it had, and it is the only Live slot.
    checkQuiescentLive(f, "only the frontier stays Live after unsubscribe");

    // Resubscribe: finds the frontier by its Live and takes a reference there.
    ConsumerView v2;
    check(v2.subscribe(f) == 0, "resubscribe at the Live frontier");
    check(lowHalf(f, 0) == (LIVE | 1), "frontier Live with the new reference");
    foreach (ki; 1 .. 8)
        check(lowHalf(f, cast(uint) ki) == 0, "other roots still zero");
    checkNoLeftoverSub(f, "no leftover Sub after resubscribe");
    while (v2.consumeNext()) {}
    // No payload was re-executed: tables were already complete.
    check(atomicLoad!(MemoryOrder.raw)(g_totalCalls) == expected, "no re-execution");
    v2.unsubscribe();
    f.unregisterProducer(tok);

    printf("testSingleThreaded OK\n"); fflush(stdout);
}

// ---------------------------------------------------------------------
// Test 5: subscription cap (spec 4c, 6b) and immediate reuse of slots
// ---------------------------------------------------------------------

void testSubscriptionCap()
{
    auto f = AntFarm.create(2, 8, 4, 1, 2048, 2, 1024);
    scope (exit) f.destroy();

    auto views = cast(ConsumerView*) malloc(MAX_CONSUMERS_LIMIT * ConsumerView.sizeof);
    scope (exit) free(views);
    foreach (i; 0 .. MAX_CONSUMERS_LIMIT)
    {
        views[i] = ConsumerView.init;
        check(views[i].subscribe(f) >= 0, "subscribe within cap");
    }
    ConsumerView extra;
    immutable before = atomicLoad(f.Rt[0][0]);
    check(extra.subscribeOnce(f) == SUBSCRIBE_FULL, "oversubscription reports full");
    check(!extra.hasRef && extra.F is null, "FULL leaves the attempted view detached");
    check(atomicLoad(f.Rt[0][0]) == before, "FULL did not change the root");
    checkStableTallies(f, MAX_CONSUMERS_LIMIT, "FULL unwinds membership without leaking pins");
    check(views[0].subscribe(f) == SUBSCRIBE_INVALID,
        "resubscribing a live view reports invalid");
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == MAX_CONSUMERS_LIMIT, "Cf at cap");
    views[0].unsubscribe();
    check(extra.subscribeOnce(f) == 0, "a single released membership slot can be reused");
    checkStableTallies(f, MAX_CONSUMERS_LIMIT, "replacement restores cap with balanced leaves");
    extra.unsubscribe();
    foreach (i; 0 .. MAX_CONSUMERS_LIMIT)
        views[i].unsubscribe();
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == 0, "Cf drained");
    checkQuiescentLive(f, "only the frontier Live after mass unsubscribe");
    // Slot reuse works after leaving.
    check(views[0].subscribe(f) >= 0, "resubscribe after cap");
    views[0].unsubscribe();
    printf("testSubscriptionCap OK\n"); fflush(stdout);
}

private shared ulong gPrefSum;
private extern (C) void prefAddCb(const(ulong)* body, size_t) nothrow @nogc @system
{
    atomicOp!"+="(gPrefSum, body[0]);
}

void testSubscribePreferredId()
{
    auto f = AntFarm.create(2, 8, 4, 0, 0, 2, 1024);
    scope (exit) f.destroy();

    ConsumerView v0, v1;
    check(v0.subscribe(f) >= 0, "first subscribe allocates IDc");
    check(v1.subscribe(f) >= 0, "second subscribe allocates IDc");
    immutable savedId = v1.IDc;
    immutable reqsAfterInitial = atomicLoad!(MemoryOrder.raw)(f.Reqs_c);
    check(savedId != v0.IDc && reqsAfterInitial == 2, "distinct initial IDs from Reqs_c");

    // Re-subscribing with a prior ID preserves IDc without advancing Reqs_c,
    // including across subscribeOnce and normal consumption.
    v1.unsubscribe();
    check(v1.IDc == 0 && !v1.hasRef, "unsubscribe clears IDc");
    check(v1.subscribe(f, savedId) >= 0, "resubscribe with preferredId");
    check(v1.IDc == savedId, "preferredId preserved");
    check(atomicLoad!(MemoryOrder.raw)(f.Reqs_c) == reqsAfterInitial,
        "preferredId does not advance Reqs_c");

    // Consume work after re-subscribing with preferredId.
    auto tok = f.registerProducer(Tier.small);
    scope (exit) f.unregisterProducer(tok);
    atomicStore(gPrefSum, 0UL);
    ulong[1] bodyWord = [7];
    PayloadEntry[4] entries;
    foreach (ref e; entries) e = PayloadEntry(&prefAddCb, bodyWord[]);
    check(f.write(entries[], tok) == 4, "write 4 payloads");
    while (v0.consumeNext() || v1.consumeNext()) {}
    check(atomicLoad(gPrefSum) == 28, "payloads consumed after preferredId resubscribe");

    // subscribeOnce with preferredId also preserves IDc and honors SUBSCRIBE_FULL.
    v1.unsubscribe();
    check(v1.subscribeOnce(f, savedId) >= 0 && v1.IDc == savedId,
        "subscribeOnce preserves preferredId");
    check(atomicLoad!(MemoryOrder.raw)(f.Reqs_c) == reqsAfterInitial,
        "subscribeOnce with preferredId does not advance Reqs_c");

    // Fill remaining capacity to verify preferredId still respects MAX_CONSUMERS_LIMIT.
    auto filler = cast(ConsumerView*) malloc((MAX_CONSUMERS_LIMIT - 2) * ConsumerView.sizeof);
    scope (exit) free(filler);
    foreach (i; 0 .. MAX_CONSUMERS_LIMIT - 2)
    {
        filler[i] = ConsumerView.init;
        check(filler[i].subscribe(f) >= 0, "fill cap");
    }
    ConsumerView overflow;
    check(overflow.subscribeOnce(f, savedId) == SUBSCRIBE_FULL,
        "preferredId respects MAX_CONSUMERS_LIMIT");
    check(!overflow.hasRef && overflow.F is null, "FULL leaves view detached");
    foreach (i; 0 .. MAX_CONSUMERS_LIMIT - 2) filler[i].unsubscribe();
    v1.unsubscribe();
    v0.unsubscribe();
    checkQuiescentLive(f, "quiescent after preferredId test");
    printf("testSubscribePreferredId OK\n"); fflush(stdout);
}

// Fast, deterministic API and lifetime checks. The default run also retains
// concurrent, table-format, completion-ordering, and actor coverage.
void runFarmSanity()
{
    testMagicWrap();
    testRingSizeUnits();
    testCheckGeometry();
    testTryCreate();
    testArithmetic();
    testCanFit();
    testLiveMembership();
    testSingleThreaded();
    testSubscriptionCap();
    testSubscribePreferredId();
}

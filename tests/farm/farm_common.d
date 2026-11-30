module farm_common;

import antfarm.templates;
import core.atomic;
import core.stdc.stdio : fprintf, stderr;
import core.stdc.stdlib : abort, free, malloc;
import core.thread : Thread;
import core.time : MonoTime;

static assert(!DEFAULT_HUGE_PAGES, "ordinary 4 KiB backing is the public default");

// ---------------------------------------------------------------------
// Shared test state and callback ledger
// ---------------------------------------------------------------------

__gshared shared(long)* g_calls;   // per-payload call counts
__gshared size_t g_npayloads;
__gshared shared(long) g_totalCalls;
__gshared ulong* g_keepalive;      // keeps GC away (we malloc instead)

private long incCalls(size_t idx) nothrow @nogc @system
{
    if (g_calls is null || idx >= g_npayloads)
        fatal("test callback id outside the allocated ledger");
    atomicFetchAdd(g_calls[idx], 1L);
    atomicFetchAdd(g_totalCalls, 1L);
    return 1;
}

long testCb(size_t idx) nothrow @nogc @system
{
    return incCalls(idx);
}

long testPairCb(size_t idx, ulong marker) nothrow @nogc @system
{
    if (marker != 1 && marker != 2) fatal("tuple marker not decoded");
    return incCalls(idx);
}

long testCb1(size_t idx) nothrow @nogc @system
{
    return incCalls(idx);
}

void allocCalls(size_t n)
{
    check(g_calls is null, "previous callback ledger was freed");
    g_calls = cast(shared(long)*) malloc(n * long.sizeof);
    check(g_calls !is null, "callback ledger allocation");
    g_npayloads = n;
    foreach (i; 0 .. n)
        g_calls[i] = 0;
    atomicStore!(MemoryOrder.raw)(g_totalCalls, 0L);
}

void freeCalls() { free(cast(void*) g_calls); g_calls = null; g_npayloads = 0; }

void check(bool cond, const(char)[] msg, string file = __FILE__, int line = __LINE__)
{
    if (!cond)
    {
        fprintf(stderr, "CHECK FAILED %s:%d: %.*s\n", file.ptr, line, cast(int) msg.length, msg.ptr);
        abort();
    }
}

ulong lowHalf(AntFarm* f, uint ki)
{
    return atomicLoad!(MemoryOrder.raw)(f.Rt[ki][0]) & LOWMASK;
}

ulong highHalf(AntFarm* f, uint ki)
{
    return atomicLoad!(MemoryOrder.raw)(f.Rt[ki][0]) >> 32;
}

void checkNoLeftoverSub(AntFarm* f, const(char)[] msg)
{
    foreach (ki; 0 .. f.K)
        check(highHalf(f, cast(uint) ki) == 0, msg);
}

// Slots whose epoch is still Live (spec 6c).
uint liveSlots(AntFarm* f)
{
    uint n;
    foreach (ki; 0 .. f.K)
        if ((lowHalf(f, cast(uint) ki) & LIVE) != 0) ++n;
    return n;
}

// Quiescent only: after every view drained and left, the frontier epoch is the
// one Live slot and no references remain anywhere (spec 6e postconditions).
void checkQuiescentLive(AntFarm* f, const(char)[] msg)
{
    checkStableTallies(f, 0, msg);
    immutable epoch = atomicLoad!(MemoryOrder.raw)(f.Wt) >> f.segShift;
    immutable frontier = cast(uint)(epoch & f.kMask);
    check(atomicLoad!(MemoryOrder.raw)(f.stats[frontier].es) == cast(long) epoch, msg);
    foreach (ki; 0 .. f.K)
        check(atomicLoad!(MemoryOrder.raw)(f.Rt[ki][0]) == (ki == frontier ? LIVE : 0UL), msg);
}

// Stable observation only: no subscribe, reference move/drop, or producer is
// running. During a leaf zero-edge propagation the equality need not hold.
void checkStableTallies(AntFarm* f, long members, const(char)[] msg)
{
    check(atomicLoad!(MemoryOrder.raw)(f.Cf) == members, msg);
    foreach (ki; 0 .. f.K)
    {
        immutable rt = atomicLoad!(MemoryOrder.raw)(f.Rt[ki][0]);
        check((rt & ~(COUNTMASK | LIVE)) == 0, msg); // no Sub or reserved bits
        uint occupied;
        foreach (l; 0 .. MAX_LEAVES)
        {
            immutable count = atomicLoad!(MemoryOrder.raw)(f.Lt[ki * MAX_LEAVES + l][0]);
            check(count >= 0, msg);
            if (count != 0)
            {
                check(members != 0, msg);
                check(l < atomicLoad!(MemoryOrder.raw)(f.stats[ki].sqcs), msg);
                ++occupied;
            }
        }
        check((rt & COUNTMASK) == occupied, msg);
    }
}

// Quiescent only: every initialized epoch that is not yet confirmed is Live.
void checkUnconfirmedLive(AntFarm* f, const(char)[] msg)
{
    foreach (ki; 0 .. f.K)
    {
        immutable e = atomicLoad!(MemoryOrder.raw)(f.stats[ki].es);
        if (e < 0) continue;
        immutable k1 = cast(uint)((e + 1) & f.kMask);
        immutable confirmed = atomicLoad!(MemoryOrder.raw)(f.stats[k1].es) == e + 1
            && atomicLoad!(MemoryOrder.raw)(f.stats[ki].seqt) + atomicLoad!(MemoryOrder.raw)(f.stats[ki].sd)
                >= atomicLoad!(MemoryOrder.raw)(f.stats[k1].seqt);
        if (!confirmed)
            check((lowHalf(f, cast(uint) ki) & LIVE) != 0, msg);
    }
}

// Shared transactional body range used by range, compact, and uniform tests.
struct PreparingBodyRange
{
    ulong* words;
    size_t i;
    size_t n;
    size_t* frontCalls;
    size_t* prepareCalls;
    size_t* prepared;
    bool* permit;

    @property bool empty() const pure nothrow @nogc @safe { return i >= n; }
    @property PayloadBody front() nothrow @nogc @system
    {
        ++*frontCalls;
        return words[i .. i + 1];
    }
    void popFront() pure nothrow @nogc @safe { ++i; }
    @property PreparingBodyRange save() pure nothrow @nogc @safe
    {
        return this;
    }
    @property size_t length() const pure nothrow @nogc @safe { return n - i; }
    bool prepareTableFrontN(size_t count) nothrow @nogc @system
    {
        if (count > length) return false;
        ++*prepareCalls;
        if (*permit) *prepared += count;
        return *permit;
    }
}

// Shared concurrent producer/consumer worker contexts.
struct ProdCtx
{
    AntFarm* f;
    PayloadEntry* entries;
    size_t count;
    Tier tier;
}

struct ConsCtx
{
    AntFarm* f;
    long expected;
    MonoTime deadline;
}

void producerMain(ProdCtx* c)
{
    auto tok = c.f.registerProducer(c.tier);
    if (!tok.valid) fatal("producer overregistration");
    size_t off;
    while (off < c.count)
    {
        immutable n = c.f.write(c.entries[off .. c.count], tok);
        off += n;
        if (n == 0)
            Thread.yield();
    }
    c.f.unregisterProducer(tok);
}

void consumerMain(ConsCtx* c)
{
    ConsumerView v;
    if (v.subscribe(c.f) < 0) fatal("subscribe failed");
    for (;;)
    {
        if (!v.consumeNext())
        {
            if (atomicLoad!(MemoryOrder.acq)(g_totalCalls) >= c.expected)
                break;
            if (MonoTime.currTime > c.deadline)
            {
                fprintf(stderr, "consumer watchdog timeout\n");
                abort();
            }
            Thread.yield();
        }
    }
    v.unsubscribe();
}

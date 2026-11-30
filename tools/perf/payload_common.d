/++
 + Shared payload pool, write-mode dispatch, TLS-batched call counter, and
 + grid aggregate printing for tools/perf/throughput.d and tools/perf/dual.d.
 +/
module payload_common;

import antfarm;
import perf_common : spreadOf;
import core.atomic : MemoryOrder, atomicFetchAdd, atomicLoad, atomicStore;
import core.stdc.stdio : printf;
import core.stdc.stdlib : free, malloc;

enum WriteMode : ubyte
{
    payloadEntry,
    constantHeader,
    constantCallAndLength,
}

const(char)* writeModeName(WriteMode mode) nothrow @nogc pure
{
    final switch (mode)
    {
    case WriteMode.payloadEntry:
        return "payload-entry";
    case WriteMode.constantHeader:
        return "constant-header";
    case WriteMode.constantCallAndLength:
        return "constant-callandlength";
    }
}

/// Singleton table size for one ST payload; used to skip unsizable configs.
/// The bench's payloads are all ST, so the table is compact (SPEC 2f):
/// one Call word per record. `fullHeaderSize` restores the 16-word legacy
/// payload header for runs against pre-compact runtimes.
ulong singletonSize(uint body, uint sq, bool fullHeaderSize = false) nothrow @nogc pure
{
    return (fullHeaderSize ? 8 : 5) + 1 + 7 + 1 + 7 + 8UL * sq
        + (fullHeaderSize ? 16 : 1) + body + 7;
}

/// RAII-managed payload buffers reused across writes in a trial.
struct PayloadPool
{
    Callback* callbacks;
    ulong* body;
    PayloadEntry* entries;
    PayloadBody* bodies;
    size_t poolN;
    uint bodyWords;

    @disable this(this);

    bool init(uint bodyWords, size_t minPoolN, Callback cb0, Callback cb1,
        bool mixedCalls) nothrow @nogc @system
    {
        release();
        poolN = minPoolN < 256 ? 256 : minPoolN;
        this.bodyWords = bodyWords;
        callbacks = cast(Callback*) malloc(2 * Callback.sizeof);
        body = cast(ulong*) malloc(bodyWords * ulong.sizeof);
        entries = cast(PayloadEntry*) malloc(poolN * PayloadEntry.sizeof);
        bodies = cast(PayloadBody*) malloc(poolN * PayloadBody.sizeof);
        if (callbacks is null || body is null || entries is null || bodies is null)
        {
            release();
            return false;
        }
        callbacks[0] = cb0;
        callbacks[1] = cb1;
        foreach (i; 0 .. bodyWords)
            body[i] = i;
        foreach (i; 0 .. poolN)
        {
            entries[i].call = callbacks[mixedCalls && (i & 1) ? 1 : 0];
            entries[i].body = body[0 .. bodyWords];
            bodies[i] = body[0 .. bodyWords];
        }
        return true;
    }

    void release() nothrow @nogc @system
    {
        if (callbacks) { free(callbacks); callbacks = null; }
        if (body) { free(body); body = null; }
        if (entries) { free(entries); entries = null; }
        if (bodies) { free(bodies); bodies = null; }
    }

    ~this() nothrow @nogc @system
    {
        release();
    }
}

ulong writeBatch(WriteMode mode)(AntFarm* f, PayloadPool* pool, size_t span,
    ref Token tok, uint avgCost) nothrow @nogc @system
{
    static if (mode == WriteMode.constantHeader)
        return f.write(*pool.callbacks, pool.bodies[0 .. span], tok, avgCost);
    else static if (mode == WriteMode.constantCallAndLength)
        return f.write(*pool.callbacks, pool.bodies[0 .. span], pool.bodyWords, tok, avgCost);
    else
        return f.write(pool.entries[0 .. span], tok, avgCost);
}

/// Per-worker batched callback counter so callbacks do not contend on a single
/// global atomic every invocation; consumers flush on idle and before exit.
struct TlsCallCounter
{
    enum uint LOCAL_FLUSH = 1024;
    shared(long) total;

    private static uint* localSlot() nothrow @nogc @system
    {
        static uint n;
        return &n;
    }

    void resetWorker() nothrow @nogc @system
    {
        *localSlot() = 0;
    }

    void resetTotal() nothrow @nogc @system
    {
        atomicStore(total, 0L);
    }

    long load() nothrow @nogc @system
    {
        return atomicLoad!(MemoryOrder.acq)(total);
    }

    void countOne() nothrow @nogc @system
    {
        auto p = localSlot();
        if (++(*p) >= LOCAL_FLUSH)
        {
            atomicFetchAdd(total, cast(long) *p);
            *p = 0;
        }
    }

    void countGlobal() nothrow @nogc @system
    {
        atomicFetchAdd(total, 1L);
    }

    void flush() nothrow @nogc @system
    {
        auto p = localSlot();
        if (*p != 0)
        {
            atomicFetchAdd(total, cast(long) *p);
            *p = 0;
        }
    }
}

void printGridAggregate(const(double)[] vals)
{
    auto sp = spreadOf(vals);
    printf("grid aggregate: %llu topologies  mean=%.3f Mpps  stddev=%.3f Mpps  median=%.3f Mpps\n",
           cast(ulong) sp.n, sp.mean, sp.stddev, sp.median);
}

module uv_common;

import ant_uv;
import antfarm.ring;
import core.stdc.stdio : fflush, printf, stdout;
import core.stdc.stdlib : abort, free;
import core.thread : Thread;
import core.time;
import threadpool.topology : ProcessorId;

version (linux)
{
    import core.sys.linux.sched : cpu_set_t, CPU_ISSET, sched_getaffinity;
}
else version (Windows)
{
    import core.sys.windows.windows : GetCurrentThread;
    import threadpool.sys.win_bindings : GetThreadGroupAffinity, GROUP_AFFINITY;
}

alias Ring = SlotRing!RingElement;

// ANTUV_TEST_IO_URING=1 runs every loop with UvLoopOptions.ioUring, so open,
// close, read, write, stat and fstat go through the ring (Linux only), and
// adds ioUringRingAtCreate.
__gshared bool gIoUring;

UvLoopOptions testOptions()
{
    UvLoopOptions o;
    o.ioUring = gIoUring;
    return o;
}

void check(bool condition, string what, int line = __LINE__) @trusted
{
    if (!condition)
    {
        printf("FAIL line %d: %.*s\n", line, cast(int) what.length, what.ptr);
        fflush(stdout);
        abort();
    }
}

void pass(string name) @trusted
{
    printf("PASS %.*s\n", cast(int) name.length, name.ptr);
    fflush(stdout);
}

bool waitUntil(scope bool delegate() done, Duration timeout = 10.seconds) @trusted
{
    immutable deadline = MonoTime.currTime + timeout;
    while (!done())
    {
        if (MonoTime.currTime >= deadline) return false;
        Thread.sleep(200.usecs);
    }
    return true;
}

Thread spawn(void delegate() body)
{
    auto t = new Thread(body);
    t.start();
    return t;
}

ProcessorId[] threadCpus()
{
    ProcessorId[] cpus;
    version (linux)
    {
        cpu_set_t set;
        sched_getaffinity(0, cpu_set_t.sizeof, &set);
        foreach (cpu; 0 .. cpu_set_t.sizeof * 8)
            if (CPU_ISSET(cpu, &set)) cpus ~= ProcessorId(0, cast(ushort) cpu);
    }
    else version (Windows)
    {
        GROUP_AFFINITY affinity;
        check(GetThreadGroupAffinity(GetCurrentThread(), &affinity) != 0, "GetThreadGroupAffinity");
        foreach (lp; 0 .. 64)
            if ((affinity.Mask >> lp) & 1) cpus ~= ProcessorId(affinity.Group, cast(ushort) lp);
    }
    return cpus;
}

ubyte[] pattern(size_t seed, size_t length) @safe
{
    auto bytes = new ubyte[length];
    ulong x = seed * 0x9E37_79B9_7F4A_7C15UL + 1;
    foreach (ref b; bytes)
    {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        b = cast(ubyte) x;
    }
    return bytes;
}

bool allFinished(const(UvRequest)[] requests)
{
    foreach (ref r; requests)
        if (!r.finished) return false;
    return true;
}

// Submit from this thread and spin until the loop publishes.
bool readNow(UvLoop loop, UvRequest* r)
{
    return loop.submit(r) == UvSubmit.accepted && waitUntil(() => r.finished);
}

void noopCallback(UvRequest*, void*) nothrow @nogc {}

// The Microsoft C runtime has no aligned_alloc: over-allocate and keep the
// malloc block just below the aligned address.
version (CRuntime_Microsoft)
{
    void* alignedAllocate(size_t alignment, size_t bytes) nothrow @nogc @system
    {
        import core.stdc.stdlib : malloc;
        auto raw = malloc(bytes + alignment + (void*).sizeof);
        if (raw is null) return null;
        auto aligned = (cast(size_t) raw + (void*).sizeof + alignment - 1) & ~(alignment - 1);
        (cast(void**) aligned)[-1] = raw;
        return cast(void*) aligned;
    }

    void alignedFree(void* memory) nothrow @nogc @system
    {
        if (memory !is null) free((cast(void**) memory)[-1]);
    }
}
else
{
    void* alignedAllocate(size_t alignment, size_t bytes) nothrow @nogc @system
    {
        import core.stdc.stdlib : aligned_alloc;
        return aligned_alloc(alignment, bytes);
    }

    alias alignedFree = free;
}

// libuv's io_uring polling threads in this process, by the name the kernel
// gives them (`iou-sqp-<pid>`).
version (linux) size_t pollingThreads()
{
    import std.algorithm.searching : startsWith;
    import std.file : dirEntries, readText, SpanMode;
    size_t n;
    foreach (entry; dirEntries("/proc/self/task", SpanMode.shallow))
    {
        try
        {
            if (readText(entry.name ~ "/comm").startsWith("iou-sqp")) ++n;
        }
        catch (Exception) {} // the thread exited meanwhile
    }
    return n;
}

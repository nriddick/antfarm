module files_test;

import ant_fibers;
import ant_uv;
import ant_uv.binding;
import core.atomic;
import core.stdc.stdio : printf;
import core.thread : Thread;
import core.time;
import std.file : write;
import std.path : buildPath;
import std.string : toStringz;
import threadpool.groups : GroupHost, GroupHostOptions;
import threadpool.host : CallerPlacement, HostGroups;
import uv_common;

__gshared TaskHandle gTimerWaiter;
__gshared FiberDomain gLoopDomain;

void loopFibers(string path, const(ubyte)[] expected)
{
    UvFibers fibers;
    shared int outcome, cancelOutcome, waiterReady;
    auto cpath = path.toStringz;
    UvLoopOptions o = testOptions();
    o.start = () {
        auto loop = UvLoop.current;
        fibers = new UvFibers(loop);
        gLoopDomain = fibers.domain;
        // Parks on a long timer, then is cancelled from the main thread: the
        // request must be published before the cancellation unwinds.
        gTimerWaiter = fibers.spawnHandle(() {
            UvRequest r;
            r.op = UvOp.timer;
            r.timeoutMs = 10_000;
            r.event = new FiberEvent(fibers.domain);
            atomicStore(waiterReady, 1);
            try
            {
                submitAndWait(loop, &r);
                atomicStore(cancelOutcome, 2);
            }
            catch (FiberCancelled cancelled)
            {
                atomicStore(cancelOutcome,
                    r.finished && r.result == UV_ECANCELED ? 1 : 3);
                throw cancelled;
            }
        });
        fibers.spawn(() {
            FiberDomain.sleepFor(5.msecs);
            auto event = new FiberEvent(fibers.domain);
            UvRequest r;
            r.op = UvOp.readFile;
            r.path = cpath;
            r.event = event;
            bool good = submitAndWait(loop, &r) == UvSubmit.accepted && r.done
                && r.result == expected.length && r.size == expected.length;
            auto data = r.takeBuffer();
            good = good && data.bytes == expected && loop.onLoopThread;
            data.free();
            atomicStore(outcome, good ? 1 : 2);
        });
    };
    o.step = () => fibers.step();
    o.stop = () { fibers.shutdown(); };
    auto loop = UvLoop.create(o);
    check(waitUntil(() => atomicLoad(outcome) != 0), "loop-thread Fiber did not finish");
    check(atomicLoad(outcome) == 1, "loop-thread Fiber read the wrong bytes");
    check(waitUntil(() => atomicLoad(waiterReady) != 0 && loop.maxInFlight >= 1),
        "timer waiter did not start");
    Thread.sleep(2.msecs);
    check(gLoopDomain.requestCancel(gTimerWaiter) == CancellationSubmission.queued,
        "cancellation not queued");
    check(waitUntil(() => atomicLoad(cancelOutcome) != 0), "cancelled waiter did not unwind");
    check(atomicLoad(cancelOutcome) == 1, "cancellation unwound before the request was published");
    auto report = loop.close();
    check(report.completed == 2 && report.cancelled == 1 && report.loopClose == 0,
        "loop fibers close report");
    gLoopDomain = null;
    pass("Fibers on the loop thread sleep, read a file, and outwait their request when cancelled");
}

// A Fiber on the loop thread spawned from @safe code: the wait by reference
// for a timer and a stat from a string, a sleep, a semaphore, and the
// refusal of a request that names a callback.
void safeFiberWait(string path)
{
    UvFibers fibers;
    shared int finished;
    UvLoopOptions options = testOptions();
    // `create` returns once the loop serves, before the start hook has
    // run, so the Fiber is spawned from the hook itself.
    options.start = () {
        auto loop = UvLoop.current;
        fibers = new UvFibers(loop);
        fibers.spawn(() @safe {
            auto domain = fibers.domain;
            auto r = UvRequest.timer(1);
            r.event = new FiberEvent(domain);
            check(submitAndWait(loop, r) == UvSubmit.accepted && r.done, "a timer awaited by reference");
            r = UvRequest.stat(path);
            r.event = new FiberEvent(domain);
            check(submitAndWait(loop, r) == UvSubmit.accepted && r.succeeded && r.size == 4096,
                "stat from a string, awaited by reference");
            r = UvRequest.nop();
            r.event = new FiberEvent(domain);
            r.callback = &noopCallback;
            check(submitAndWait(loop, r) == UvSubmit.invalid, "the wait refuses a callback");
            FiberDomain.sleepFor(1.msecs);
            auto gate = new FiberSemaphore(domain, 1);
            gate.wait();
            gate.post();
            check(gate.available == 1, "a semaphore from @safe");
            atomicStore(finished, 1);
        });
    };
    options.step = () => fibers.step();
    options.stop = () { fibers.shutdown(); };
    auto loop = UvLoop.create(options);
    check(waitUntil(() => atomicLoad(finished) == 1), "the @safe Fiber finished");
    auto report = loop.close();
    check(report.failure is null, "close after the @safe Fiber");
    pass("@safe Fiber bodies on the loop thread: spawn, the wait by reference for a timer and a "
        ~ "stat from a string, a sleep, a semaphore, a callback refused");
}

shared long gPublished, gSubmitted;

void countPublication(UvRequest*, void*) nothrow @nogc
{
    atomicOp!"+="(gPublished, 1);
}

bool submitted(UvSubmit s)
{
    if (s == UvSubmit.accepted) atomicOp!"+="(gSubmitted, 1);
    return s == UvSubmit.accepted;
}

void delegate() readerBody(UvLoop loop, FiberDomain domain, size_t index, string path,
    const(ubyte)[] expected, shared(int)* ok, shared(int)* bad)
{
    return () {
        auto cpath = path.toStringz;
        bool good;
        if (index % 3 == 0)
        {
            // Whole file into the loop's allocation, woken by an event.
            UvRequest r;
            r.op = UvOp.readFile;
            r.path = cpath;
            r.event = new FiberEvent(domain);
            r.callback = &countPublication;
            good = submitted(submitAndWait(loop, &r)) && r.done
                && r.result == expected.length && r.size == expected.length;
            auto data = r.takeBuffer();
            good = good && data.bytes == expected;
            data.free();
        }
        else if (index % 3 == 1)
        {
            // open, fstat, read in pieces into a GC buffer, close: one
            // record reused, woken by a counted trigger.
            auto trigger = new FiberGenerationTrigger(domain);
            UvRequest r;
            r.trigger = trigger;
            r.callback = &countPublication;
            bool run(UvOp op)
            {
                r.op = op;
                for (;;)
                {
                    immutable s = loop.submit(&r);
                    if (s == UvSubmit.full)
                    {
                        FiberDomain.yieldReady();
                        continue;
                    }
                    if (!submitted(s)) return false;
                    break;
                }
                trigger.waitNext();
                return r.done;
            }
            r.path = cpath;
            r.flags = UV_FS_O_RDONLY;
            good = run(UvOp.open) && r.result >= 0;
            if (good)
            {
                immutable file = cast(int) r.result;
                r.file = file;
                good = run(UvOp.fstat) && r.result == 0 && r.size == expected.length;
                auto buffer = new ubyte[expected.length + 1];
                size_t got;
                while (good)
                {
                    r.file = file;
                    r.buffer = buffer.ptr + got;
                    r.length = 4096 < buffer.length - got ? 4096 : buffer.length - got;
                    r.offset = cast(long) got;
                    good = run(UvOp.read) && r.result >= 0;
                    if (!good || r.result == 0) break;
                    got += cast(size_t) r.result;
                }
                good = good && got == expected.length && buffer[0 .. got] == expected;
                r.file = file;
                r.buffer = null;
                r.length = 0;
                good = run(UvOp.close) && r.result == 0 && good;
            }
        }
        else
        {
            // Whole file into a caller buffer one byte short: truncated.
            auto buffer = new ubyte[expected.length == 0 ? 1 : expected.length - 1];
            UvRequest r;
            r.op = UvOp.readFile;
            r.path = cpath;
            r.buffer = buffer.ptr;
            r.length = expected.length == 0 ? 1 : buffer.length;
            r.event = new FiberEvent(domain);
            r.callback = &countPublication;
            good = submitted(submitAndWait(loop, &r)) && r.done && r.size == expected.length;
            immutable want = expected.length == 0 ? 0 : expected.length - 1;
            good = good && r.result == want && buffer[0 .. want] == expected[0 .. want]
                && !r.ownsBuffer;
        }
        atomicOp!"+="(*(good ? ok : bad), 1);
    };
}

void workerFiberReads(string[] paths, ubyte[][] contents)
{
    GroupHostOptions probe;
    probe.groups = HostGroups.all();
    if (GroupHost.resolve(probe).workers.length == 0)
    {
        printf("SKIP worker Fiber reads: no pool workers\n");
        return;
    }
    auto loop = UvLoop.create(testOptions());
    auto domain = new FiberDomain;
    auto fibers = new FiberGroups(domain);
    auto o = probe;
    o.farmPerGroup = GroupHost.resolve(o).groups.length > 1;
    o.caller = CallerPlacement.unchanged;
    o.farm.ringMiB = 2;
    o.attachments = [fibers.attachment];
    auto host = new GroupHost(o);
    enum readers = 96;
    shared int ok, bad;
    atomicStore(gPublished, 0);
    atomicStore(gSubmitted, 0);
    foreach (i; 0 .. readers)
    {
        immutable llc = host.groups[i % host.groups.length];
        fibers.spawnOn(llc, readerBody(loop, domain, i, paths[i % paths.length],
            contents[i % paths.length], &ok, &bad));
    }
    check(waitUntil(() => atomicLoad(ok) + atomicLoad(bad) == readers, 60.seconds),
        "worker Fiber reads stalled");
    check(atomicLoad(bad) == 0, "a worker Fiber read the wrong bytes");
    check(waitUntil(() => domain.drained), "worker Fibers did not finish");
    // A worker Fiber cancelled while parked on a long timer holds its worker
    // until the loop publishes the request, then unwinds.
    shared int waiterReady, workerCancel;
    auto waiter = fibers.spawnHandle(() {
        UvRequest r;
        r.op = UvOp.timer;
        r.timeoutMs = 10_000;
        r.event = new FiberEvent(domain);
        atomicStore(waiterReady, 1);
        try
        {
            submitAndWait(loop, &r);
            atomicStore(workerCancel, 2);
        }
        catch (FiberCancelled cancelled)
        {
            atomicStore(workerCancel, r.finished && r.result == UV_ECANCELED ? 1 : 3);
            throw cancelled;
        }
    });
    check(waitUntil(() => atomicLoad(waiterReady) != 0), "worker timer waiter did not start");
    Thread.sleep(5.msecs);
    check(domain.requestCancel(waiter) == CancellationSubmission.queued, "worker cancellation not queued");
    check(waitUntil(() => atomicLoad(workerCancel) != 0), "cancelled worker Fiber did not unwind");
    check(atomicLoad(workerCancel) == 1, "worker cancellation unwound before publication");
    check(waitUntil(() => domain.drained), "cancelled worker Fiber did not finish");
    cast(void) domain.retire();
    auto report = loop.close();
    host.close();
    domain.beginShutdown();
    // The loop runs a request's callback after its trigger or event has
    // woken the Fiber, so the count can trail until close joins the loop
    // thread; after that every callback has run.
    check(atomicLoad(gPublished) == atomicLoad(gSubmitted), "publications differ from submissions");
    check(report.completed == cast(ulong) atomicLoad(gSubmitted) + 1 && report.cancelled == 1
        && report.loopClose == 0, "worker reads close report");
    printf("  %d reads, %lld requests on %u workers in %zu group(s)\n", readers,
        atomicLoad(gSubmitted), host.workers, host.groups.length);
    pass("worker Fibers on a GroupHost read files through the loop; a cancelled one outwaits its request");
}

// An allocator that counts its calls, checks each free against the block it
// last allocated, and notes whether it ran on the loop thread. Allocations
// happen on the loop thread and are published before anyone frees them, so
// the `last*` fields need no atomics.
struct CountingHeap
{
    shared long allocations, deallocations, offLoopAllocations, loopFrees, mismatches;
    shared bool refuse;
    void* lastBlock;
    size_t lastBytes, lastAlignment;
}

void* countingAllocate(void* context, size_t bytes, size_t alignment) nothrow @nogc @system
{
    auto heap = cast(CountingHeap*) context;
    atomicOp!"+="(heap.allocations, 1);
    if (UvLoop.current is null) atomicOp!"+="(heap.offLoopAllocations, 1);
    if (atomicLoad(heap.refuse)) return null;
    auto block = alignedAllocate(alignment, (bytes + alignment - 1) & ~(alignment - 1));
    heap.lastBlock = block;
    heap.lastBytes = bytes;
    heap.lastAlignment = alignment;
    return block;
}

void countingDeallocate(void* context, void* memory, size_t bytes, size_t alignment)
    nothrow @nogc @system
{
    auto heap = cast(CountingHeap*) context;
    atomicOp!"+="(heap.deallocations, 1);
    if (UvLoop.current !is null) atomicOp!"+="(heap.loopFrees, 1);
    if (memory !is heap.lastBlock || bytes != heap.lastBytes || alignment != heap.lastAlignment)
        atomicOp!"+="(heap.mismatches, 1);
    alignedFree(memory);
}

void readFileAllocators(string dir, string path, const(ubyte)[] expected, string emptyPath)
{
    auto loop = UvLoop.create(testOptions());
    CountingHeap heap;
    auto counting = ActorAllocator(&heap, &countingAllocate, &countingDeallocate);
    auto cpath = path.toStringz;
    long allocations() { return atomicLoad(heap.allocations); }
    long deallocations() { return atomicLoad(heap.deallocations); }

    // The request's allocator at page alignment: allocated on the loop
    // thread, freed here with the block, size and alignment it allocated,
    // even after the request's own field changed.
    UvRequest r;
    r.op = UvOp.readFile;
    r.path = cpath;
    r.allocator = counting;
    r.alignment = 4096;
    check(readNow(loop, &r) && r.succeeded && r.ownsBuffer, "read into the request's allocator");
    check(r.buffer[0 .. r.length] == expected, "the file in place");
    check(allocations == 1 && atomicLoad(heap.offLoopAllocations) == 1,
        "allocated once, on libuv's thread");
    r.allocator = ActorAllocator.init;
    auto file = r.takeBuffer();
    check(!r.ownsBuffer && r.buffer is null && r.length == 0, "takeBuffer clears the request");
    check(file.bytes == expected && file.capacity == expected.length && file.alignment == 4096
        && (cast(size_t) file.bytes.ptr & 4095) == 0, "the handed-over block");
    check(r.takeBuffer().bytes is null, "a second take hands over nothing");
    file.free();
    check(file.bytes is null && file.capacity == 0, "free empties the buffer");
    file.free();
    check(deallocations == 1 && atomicLoad(heap.mismatches) == 0
        && atomicLoad(heap.loopFrees) == 0, "freed once, here, as allocated");

    // freeBuffer frees through the same allocator.
    r = UvRequest.init;
    r.op = UvOp.readFile;
    r.path = cpath;
    r.allocator = counting;
    r.alignment = 16;
    check(readNow(loop, &r) && r.succeeded, "second read");
    check(loop.submit(&r) == UvSubmit.invalid, "a request owning a block is refused");
    r.freeBuffer();
    check(allocations == 2 && deallocations == 2 && atomicLoad(heap.mismatches) == 0,
        "freeBuffer frees through the allocator");

    // Unset: the C runtime's 64-byte-aligned pair.
    UvRequest plain;
    plain.op = UvOp.readFile;
    plain.path = cpath;
    check(readNow(loop, &plain) && plain.succeeded, "default allocator read");
    auto plainFile = plain.takeBuffer();
    check(plainFile.bytes == expected && plainFile.alignment == 64
        && (cast(size_t) plainFile.bytes.ptr & 63) == 0, "default block");
    plainFile.free();

    // A directory fails with EISDIR and size 0 on every platform, before the
    // loop allocates or reads anything, with or without a caller buffer.
    {
        immutable allocated = allocations;
        UvRequest directory;
        directory.op = UvOp.readFile;
        directory.path = dir.toStringz;
        directory.allocator = counting;
        check(readNow(loop, &directory) && directory.done && directory.result == UV_EISDIR
            && directory.errorName == "EISDIR" && directory.size == 0 && !directory.ownsBuffer
            && allocations == allocated, "a directory is refused before allocating");
        ubyte[64] into;
        directory = UvRequest.init;
        directory.op = UvOp.readFile;
        directory.path = dir.toStringz;
        directory.buffer = into.ptr;
        directory.length = into.length;
        check(readNow(loop, &directory) && directory.done && directory.result == UV_EISDIR
            && directory.size == 0, "a directory is refused with a caller buffer");
    }

    // A read that fails after allocating: the loop frees the block. On
    // Windows the file is one whose bytes another handle has locked: it
    // opens (libuv shares everything) and reports its size, then its read
    // fails with EBUSY. On Linux it is a sysfs attribute, which reports a
    // page as its size; the loopback device's link speed then fails to read
    // with EINVAL.
    version (Windows)
    {
        import core.sys.windows.windows : CloseHandle, CreateFileW, FILE_ATTRIBUTE_NORMAL,
            FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, GENERIC_READ, GENERIC_WRITE,
            INVALID_HANDLE_VALUE, LockFileEx, LOCKFILE_EXCLUSIVE_LOCK, LOCKFILE_FAIL_IMMEDIATELY,
            OPEN_EXISTING, OVERLAPPED;
        import std.utf : toUTF16z;
        auto failedPath = buildPath(dir, "locked");
        write(failedPath, pattern(7, 4096));
        auto locker = CreateFileW(failedPath.toUTF16z, GENERIC_READ | GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL, null);
        check(locker != INVALID_HANDLE_VALUE, "open the file to lock");
        scope (exit) CloseHandle(locker);
        OVERLAPPED whole;
        check(LockFileEx(locker, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0,
            uint.max, uint.max, &whole) != 0, "lock the file");
        immutable failedReports = true;
    }
    else
    {
        // Checked first, so another kernel skips rather than fails.
        import std.exception : collectException;
        import std.file : exists, getSize, read;
        auto failedPath = "/sys/class/net/lo/speed";
        immutable failedReports = exists(failedPath) && getSize(failedPath) != 0
            && collectException(read(failedPath)) !is null;
    }
    if (!failedReports)
        printf("  SKIP failed-read free: %s does not report a size and fail to read\n",
            failedPath.toStringz);
    else
    {
        immutable allocated = allocations, freedBefore = deallocations;
        UvRequest failed;
        failed.op = UvOp.readFile;
        failed.path = failedPath.toStringz;
        failed.allocator = counting;
        check(readNow(loop, &failed) && failed.done && failed.result < 0 && !failed.ownsBuffer,
            "a read that fails after allocating");
        version (Windows)
            check(failed.errorName == "EBUSY", "the locked read is EBUSY");
        check(allocations == allocated + 1 && deallocations == freedBefore + 1
            && atomicLoad(heap.loopFrees) == 1 && atomicLoad(heap.mismatches) == 0,
            "the loop freed the failed read's block");
        printf("  a read failing with %.*s after allocating: the loop freed the block\n",
            cast(int) failed.errorName.length, failed.errorName.ptr);
    }
    immutable before = allocations;
    immutable freed = deallocations;

    // An allocator that returns null fails the request with ENOMEM.
    atomicStore(heap.refuse, true);
    UvRequest refused;
    refused.op = UvOp.readFile;
    refused.path = cpath;
    refused.allocator = counting;
    check(readNow(loop, &refused) && refused.done && refused.result == UV_ENOMEM
        && !refused.ownsBuffer, "a refused allocation is ENOMEM");
    check(allocations == before + 1 && deallocations == freed, "nothing to free after a refusal");
    atomicStore(heap.refuse, false);

    // An empty file allocates nothing and hands over nothing.
    UvRequest empty;
    empty.op = UvOp.readFile;
    empty.path = emptyPath.toStringz;
    empty.allocator = counting;
    check(readNow(loop, &empty) && empty.succeeded && empty.result == 0 && !empty.ownsBuffer,
        "empty file read");
    auto none = empty.takeBuffer();
    check(none.bytes is null && none.capacity == 0, "an empty file hands over nothing");
    none.free();
    check(allocations == before + 1, "an empty file allocated");

    // Allocation fields are checked only when the loop allocates.
    UvRequest bad;
    bad.op = UvOp.readFile;
    bad.path = cpath;
    bad.alignment = 0;
    check(loop.submit(&bad) == UvSubmit.invalid, "alignment 0 accepted");
    bad.alignment = 48;
    check(loop.submit(&bad) == UvSubmit.invalid, "alignment 48 accepted");
    bad.alignment = 64;
    bad.allocator.allocate = counting.allocate;
    check(loop.submit(&bad) == UvSubmit.invalid, "half an allocator accepted");
    ubyte[16] small;
    bad.buffer = small.ptr;
    bad.length = small.length;
    bad.alignment = 0;
    check(readNow(loop, &bad) && bad.succeeded && bad.result == 16 && !bad.ownsBuffer
        && small[] == expected[0 .. 16], "a caller buffer ignores the allocation fields");

    auto report = loop.close();
    check(report.failure is null && report.loopClose == 0, "allocators close report");
    check(allocations == before + 1 && deallocations == freed, "unbalanced allocator calls");
    pass("readFile allocates from the request's allocator at its alignment and frees once");
}

version (AntfarmMimallocV3)
{
    import antfarm.actors.mimalloc : mimallocV3ActorAllocator;

    extern (C) int mi_version() nothrow @nogc;
    extern (C) bool mi_is_in_heap_region(const(void)* p) nothrow @nogc;
    extern (C) size_t mi_usable_size(const(void)* p) nothrow @nogc;

    // The real mimalloc v3 adapter: blocks allocated on the loop thread,
    // freed on this one.
    void mimallocReads(string path, const(ubyte)[] expected)
    {
        immutable v = mi_version();
        check(v >= 30000 && v < 40000, "mimalloc is not v3");
        auto loop = UvLoop.create(testOptions());
        UvBuffer[16] files;
        foreach (ref file; files)
        {
            UvRequest r;
            r.op = UvOp.readFile;
            r.path = path.toStringz;
            r.allocator = mimallocV3ActorAllocator();
            r.alignment = 256;
            check(readNow(loop, &r) && r.succeeded, "mimalloc read");
            file = r.takeBuffer();
            check(file.bytes == expected && (cast(size_t) file.bytes.ptr & 255) == 0
                && mi_is_in_heap_region(file.bytes.ptr)
                && mi_usable_size(file.bytes.ptr) >= expected.length, "a mimalloc block");
        }
        foreach (ref file; files)
            file.free();
        auto report = loop.close();
        check(report.completed == files.length && report.loopClose == 0, "mimalloc close report");
        printf("  mimalloc %d.%d.%d\n", v / 10000, v / 100 % 100, v % 100);
        pass("readFile into mimalloc v3 on libuv's thread, freed on another");
    }
}

// The per-operation constructors, and the loop's default allocator: a
// readFile that names no allocator takes the loop's, a request's own wins,
// and both run on libuv's thread.
void constructorsAndDefaultAllocator(string path, const(ubyte)[] expected)
{
    CountingHeap loopHeap, ownHeap;
    auto loopAllocator = ActorAllocator(&loopHeap, &countingAllocate, &countingDeallocate);
    auto ownAllocator = ActorAllocator(&ownHeap, &countingAllocate, &countingDeallocate);
    auto o = testOptions();
    o.allocator = loopAllocator;
    auto loop = UvLoop.create(o);
    auto cpath = path.toStringz;

    auto r = UvRequest.readFile(cpath);
    check(readNow(loop, &r) && r.succeeded && r.buffer[0 .. r.length] == expected
        && (cast(size_t) r.buffer & 63) == 0, "readFile(path) through the loop's allocator");
    check(atomicLoad(loopHeap.allocations) == 1 && atomicLoad(loopHeap.offLoopAllocations) == 1
        && atomicLoad(ownHeap.allocations) == 0, "the loop's allocator, on libuv's thread");
    r.freeBuffer();
    check(atomicLoad(loopHeap.deallocations) == 1 && atomicLoad(loopHeap.mismatches) == 0, "freed once");

    r = UvRequest.readFile(cpath, ownAllocator, 128);
    check(readNow(loop, &r) && r.succeeded && (cast(size_t) r.buffer & 127) == 0,
        "readFile(path, allocator, alignment)");
    check(atomicLoad(ownHeap.allocations) == 1 && atomicLoad(loopHeap.allocations) == 1,
        "the request's allocator wins");
    r.freeBuffer();

    auto into = new ubyte[expected.length];
    r = UvRequest.readFile(cpath, into);
    check(readNow(loop, &r) && r.succeeded && r.result == expected.length && !r.ownsBuffer
        && into == expected, "readFile(path, buffer)");

    r = UvRequest.stat(cpath);
    check(readNow(loop, &r) && r.succeeded && r.size == expected.length, "stat(path)");
    r = UvRequest.open(cpath, UV_FS_O_RDONLY);
    check(readNow(loop, &r) && r.succeeded, "open(path, flags)");
    immutable file = cast(int) r.result;
    r = UvRequest.fstat(file);
    check(readNow(loop, &r) && r.succeeded && r.size == expected.length, "fstat(file)");
    ubyte[16] tail;
    immutable offset = expected.length > 16 ? expected.length - 16 : 0;
    r = UvRequest.read(file, tail[], cast(long) offset);
    check(readNow(loop, &r) && r.succeeded && r.result == expected.length - offset
        && tail[0 .. expected.length - offset] == expected[offset .. $], "read(file, buffer, offset)");
    r = UvRequest.close(file);
    check(readNow(loop, &r) && r.succeeded, "close(file)");
    r = UvRequest.timer(1);
    check(readNow(loop, &r) && r.succeeded, "timer(ms)");
    r = UvRequest.nop();
    check(readNow(loop, &r) && r.succeeded, "nop()");

    auto report = loop.close();
    check(report.completed == 10 && report.loopClose == 0, "constructors close report");
    check(atomicLoad(loopHeap.allocations) == atomicLoad(loopHeap.deallocations)
        && atomicLoad(ownHeap.allocations) == atomicLoad(ownHeap.deallocations), "unbalanced allocators");
    pass("one fresh record per operation; the loop's default allocator and the request's own");
}

// An allocator that only counts, with atomics: several pool threads may
// allocate at once.
struct StormHeap
{
    shared long allocations, deallocations;
}

void* stormAllocate(void* context, size_t bytes, size_t alignment) nothrow @nogc @system
{
    atomicOp!"+="((cast(StormHeap*) context).allocations, 1);
    return alignedAllocate(alignment, (bytes + alignment - 1) & ~(alignment - 1));
}

void stormDeallocate(void* context, void* memory, size_t, size_t) nothrow @nogc @system
{
    atomicOp!"+="((cast(StormHeap*) context).deallocations, 1);
    alignedFree(memory);
}

// Whole-file reads cancelled in flight, through a counting allocator and the
// C runtime: every request publishes once, a cancelled one with UV_ECANCELED
// and no block, and every block allocated is freed exactly once.
void readFileCancelStorm(string path, const(ubyte)[] expected)
{
    auto loop = UvLoop.create(testOptions());
    StormHeap heap;
    auto storm = ActorAllocator(&heap, &stormAllocate, &stormDeallocate);
    enum perKind = 72;
    auto requests = new UvRequest[2 * perKind];
    auto cpath = path.toStringz;
    foreach (i, ref r; requests)
    {
        r = i < perKind ? UvRequest.readFile(cpath, storm) : UvRequest.readFile(cpath);
        check(loop.submit(&r) == UvSubmit.accepted, "storm submit");
    }
    // Let the pool get going, so the cancels below meet jobs that are queued,
    // running, or between their two halves, and blocks already allocated.
    size_t finishedCount()
    {
        size_t n;
        foreach (ref r; requests) n += r.finished;
        return n;
    }
    check(waitUntil(() => finishedCount() >= 6), "storm reads did not start");
    foreach_reverse (ref r; requests)
        check(loop.cancel(&r), "storm cancel refused");
    check(waitUntil(() => allFinished(requests)), "storm requests did not publish");
    size_t cancelled, completed;
    foreach (ref r; requests)
    {
        check(r.done, "a storm request was abandoned");
        if (r.result == UV_ECANCELED)
        {
            ++cancelled;
            check(!r.ownsBuffer, "a cancelled read owns a block");
        }
        else
        {
            ++completed;
            check(r.succeeded && r.length == expected.length && r.buffer[0 .. r.length] == expected,
                "a storm read that completed");
            r.freeBuffer();
        }
    }
    check(completed >= 6 && cancelled > 0, "the storm did not mix completed and cancelled reads");
    auto report = loop.close();
    check(report.loopClose == 0 && report.cancelled == cancelled, "storm close report");
    check(atomicLoad(heap.allocations) == atomicLoad(heap.deallocations),
        "a storm block leaked or was freed twice");
    printf("  %d cancelled, %d completed, %lld blocks\n", cast(int) cancelled, cast(int) completed,
        atomicLoad(heap.allocations));
    pass("readFile cancelled in flight publishes once and frees every block");
}

void runFilesTests(string dir, string[] paths, ubyte[][] contents, string statPath)
{
    loopFibers(paths[7], contents[7]);
    safeFiberWait(statPath);
    workerFiberReads(paths, contents);
    readFileAllocators(dir, paths[8], contents[8], paths[0]);
    constructorsAndDefaultAllocator(paths[8], contents[8]);
    readFileCancelStorm(paths[8], contents[8]);
    version (AntfarmMimallocV3) mimallocReads(paths[8], contents[8]);
}

module abandon_test;

import ant_uv;
import ant_uv.binding;
import core.atomic;
import core.thread : Thread;
import core.time;
import std.conv : to;
import std.path : buildPath;
import std.process : thisProcessID;
import std.string : toStringz;
import uv_common;

// A whole-file read abandoned inside its allocator, which waits for the
// thread that calls close: close abandons the job, the job frees the block
// itself once the allocator returns, and abandonedJobs says when it ended.
struct GateHeap
{
    shared long allocations, deallocations, wrongBlocks;
    shared int open;
    void* block; // written and read on the job's thread
}

// On libuv's thread: no druntime.
void napMs(uint ms) nothrow @nogc @system
{
    version (Windows)
    {
        import core.sys.windows.winbase : Sleep;
        Sleep(ms);
    }
    else
    {
        import core.sys.posix.time : nanosleep, timespec;
        auto ts = timespec(ms / 1000, (ms % 1000) * 1_000_000L);
        nanosleep(&ts, null);
    }
}

void* gateAllocate(void* context, size_t bytes, size_t alignment) nothrow @nogc @system
{
    auto heap = cast(GateHeap*) context;
    atomicOp!"+="(heap.allocations, 1);
    while (atomicLoad!(MemoryOrder.acq)(heap.open) == 0) napMs(1);
    heap.block = alignedAllocate(alignment, (bytes + alignment - 1) & ~(alignment - 1));
    return heap.block;
}

void gateDeallocate(void* context, void* memory, size_t, size_t) nothrow @nogc @system
{
    auto heap = cast(GateHeap*) context;
    atomicOp!"+="(heap.deallocations, 1);
    if (memory !is heap.block) atomicOp!"+="(heap.wrongBlocks, 1);
    alignedFree(memory);
}

void abandonReadFileInAllocator(string path)
{
    UvLoopOptions o = testOptions();
    o.closeGrace = 20.msecs;
    o.abandonAfter = 50.msecs;
    auto loop = UvLoop.create(o);
    GateHeap heap;
    auto r = new UvRequest;
    *r = UvRequest.readFile(path.toStringz, ActorAllocator(&heap, &gateAllocate, &gateDeallocate));
    check(loop.submit(r) == UvSubmit.accepted, "gated submit");
    check(waitUntil(() => atomicLoad(heap.allocations) == 1), "the job did not reach the allocator");
    check(loop.abandonedJobs == 0, "abandonedJobs before close");
    auto report = loop.close();
    check(report.abandoned == 1 && report.loopClose == UV_EBUSY, "close did not abandon the read");
    check(r.state == UvRequestState.abandoned && r.result == UV_ECANCELED && !r.ownsBuffer,
        "abandoned read state");
    // The job is still inside the allocator: nothing can have been freed.
    check(loop.abandonedJobs == 1 && atomicLoad(heap.deallocations) == 0,
        "abandonedJobs after close");
    atomicStore!(MemoryOrder.rel)(heap.open, 1);
    check(waitUntil(() => loop.abandonedJobs == 0), "the abandoned job did not end");
    check(atomicLoad(heap.deallocations) == 1 && atomicLoad(heap.wrongBlocks) == 0,
        "the abandoned job did not free its block once");
    pass("close abandons a readFile inside its allocator; the job frees the block and leaves abandonedJobs");
}

// An operation that blocks in an auxiliary thread cannot be cancelled by
// libuv: close abandons it and leaves the loop allocated. The test then
// unblocks it so the auxiliary thread is free again. Linux opens a FIFO
// that has no writer; Windows opens a named pipe and reads it before its
// server writes, because opening a pipe there does not block.
void abandonBlocked(string dir)
{
    UvLoopOptions o = testOptions();
    o.closeGrace = 20.msecs;
    o.abandonAfter = 50.msecs;
    version (linux)
    {
        import core.sys.posix.fcntl : open, O_WRONLY;
        import core.sys.posix.sys.stat : mkfifo;
        import core.sys.posix.unistd : close;
        auto fifo = buildPath(dir, "fifo");
        auto cfifo = fifo.toStringz;
        check(mkfifo(cfifo, 0x180) == 0, "mkfifo");
        auto loop = UvLoop.create(o);
        auto r = new UvRequest;
        r.op = UvOp.open;
        r.path = cfifo;
        r.flags = UV_FS_O_RDONLY;
        check(loop.submit(r) == UvSubmit.accepted, "fifo open submit");
    }
    else version (Windows)
    {
        import core.sys.windows.windows : CloseHandle, CreateNamedPipeA, DWORD, HANDLE,
            INVALID_HANDLE_VALUE, PIPE_ACCESS_OUTBOUND, PIPE_TYPE_BYTE, PIPE_WAIT, WriteFile;
        auto pipe = ("\\\\.\\pipe\\antuv-test-" ~ thisProcessID.to!string).toStringz;
        HANDLE server = CreateNamedPipeA(pipe, PIPE_ACCESS_OUTBOUND, PIPE_TYPE_BYTE | PIPE_WAIT,
            1, 4096, 4096, 0, null);
        check(server != INVALID_HANDLE_VALUE, "CreateNamedPipe");
        scope (exit) CloseHandle(server);
        auto loop = UvLoop.create(o);
        UvRequest client;
        client.op = UvOp.open;
        client.path = pipe;
        client.flags = UV_FS_O_RDONLY;
        check(readNow(loop, &client) && client.succeeded, "pipe open");
        auto r = new UvRequest;
        r.op = UvOp.read;
        r.file = cast(int) client.result;
        r.buffer = (new ubyte[16]).ptr;
        r.length = 16;
        check(loop.submit(r) == UvSubmit.accepted, "pipe read submit");
    }
    Thread.sleep(30.msecs);
    auto report = loop.close();
    version (linux) if (loop.ioUring)
    {
        // Through io_uring no thread blocks here: the kernel's open of a
        // FIFO did not wait for a writer (Linux 6.6), and libuv could cancel
        // it in the kernel if it did. Close has nothing to abandon.
        check(report.abandoned == 0 && report.loopClose == 0 && r.done
            && (r.result >= 0 || r.result == UV_ECANCELED),
            "close through io_uring: abandoned " ~ report.abandoned.to!string ~ ", loopClose "
            ~ report.loopClose.to!string ~ "; the open " ~ r.state.to!string ~ " with "
            ~ r.result.to!string);
        if (r.result >= 0) close(cast(int) r.result);
        pass("close through io_uring: an open of a FIFO with no writer blocks no thread");
        return;
    }
    check(report.abandoned == 1 && report.loopClose == UV_EBUSY, "close did not abandon the operation");
    check(r.state == UvRequestState.abandoned && r.result == UV_ECANCELED, "abandoned request state");
    version (linux)
    {
        immutable writer = open(cfifo, O_WRONLY);
        check(writer >= 0, "fifo writer");
        close(writer);
    }
    else version (Windows)
    {
        ubyte[16] data;
        DWORD written;
        check(WriteFile(server, data.ptr, data.length, &written, null) && written == data.length,
            "pipe writer");
    }
    pass("close abandons an operation libuv cannot cancel and leaves the loop allocated");
}

void runAbandonTests(string dir, string path)
{
    abandonReadFileInAllocator(path);
    abandonBlocked(dir);
}

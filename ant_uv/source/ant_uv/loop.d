/++
 + One libuv event loop on a dedicated thread beside the Ant Farm worker
 + pool. docs/design/event-loop.md is the design; this module owns the
 + contracts below.
 +
 + `UvLoop.create` spawns the loop thread, which pins itself (optionally),
 + creates the loop, warms libuv's auxiliary thread pool and places its
 + threads, then serves. Any thread submits a caller-owned `UvRequest` with
 + `UvLoop.submit`: the request travels on a bounded `SlotRing` the loop
 + thread alone consumes, and the loop issues it to libuv when it holds an
 + in-flight credit. Every accepted request reaches exactly one terminal
 + publication (`UvRequestState.done`, or `abandoned` when `close` gave up),
 + after which the loop never touches the record again except through the
 + delivery targets it snapshotted first: a `FiberGenerationTrigger`, a
 + `FiberEvent`, a callback on the loop thread, or a completion ring.
 +
 + Ownership rules:
 +
 + - A request is the submitter's until `submit` returns `accepted`, the
 +   loop's until it publishes, and the submitter's again after. `path` and
 +   `buffer` must stay valid and unmoved until publication; GC buffers must
 +   be rooted by the caller and should be `NO_SCAN`. libuv's auxiliary
 +   threads write into `buffer`; they never run D code that touches GC
 +   memory and are not registered with druntime.
 + - Exactly one party reclaims a published request: the thread that observed
 +   `done`, the completion callback, or the consumer of the completion ring.
 +   A request with a callback must not also name a completion ring.
 + - A trigger or event named by a request must be kept alive by its owner.
 + - Cancellation is not a release fence: a cancelled operation still
 +   publishes, with `UV_ECANCELED`, and only after libuv's terminal callback.
 + - A block the loop allocates for a `readFile` is freed exactly once: by the
 +   loop when the read fails, by its owner through `UvRequest.freeBuffer` or
 +   the `UvBuffer` that `UvRequest.takeBuffer` hands over, or by the job
 +   itself when `close` abandoned it. An abandoned `readFile` job runs on
 +   until its file operation returns, then frees the block it allocated and
 +   counts itself out of `UvLoop.abandonedJobs`; until that count is zero
 +   the job may call its allocator and write into a caller-provided
 +   `buffer`, so both must stay valid. Another abandoned operation gives no
 +   such signal: its buffer must be leaked.
 +
 + One `UvLoop` may be open per process at a time: libuv's auxiliary pool is
 + process-global, and its size is fixed by the first use anywhere in the
 + process.
 +/
module ant_uv.loop;

public import ant_uv.address;
public import ant_uv.aux_pool;
public import ant_uv.request;
public import ant_uv.socket;

import ant_fibers.scheduler : FiberGenerationTrigger;
import ant_uv.binding;
import antfarm.allocation : allocateAligned64, freeAligned64;
import antfarm.ring : RingElement, RingPush, SlotRing;
// Network memory (receive windows, socket handles, and libuv's own
// allocations): the C runtime, or the secure mimalloc instance when the
// build links it (AntfarmMimallocSecure).
import antfarm.secure_allocation : secureAllocatorLinked, secureCalloc, secureFree, secureMalloc,
    secureRealloc;
import core.atomic;
import core.stdc.stdlib : calloc, free, getenv, malloc, strtol;
import core.stdc.string : strlen;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds, usecs;
import threadpool.hybrid : monoNanos, scaleClock;
import threadpool.pin : PinOutcome, pinProcessor;
import threadpool.topology : ProcessorId;

// libuv's own allocations (handles' internal buffers, requests, getaddrinfo
// results, io_uring and threadpool bookkeeping) follow the network memory
// above: with the secure instance linked they go there as well. libuv takes
// its allocator process-wide and before its first allocation, so it is set
// while the C runtime starts, before any D code. Memory libuv allocated
// earlier (another library used it first) is still freed correctly:
// secureFree hands memory the secure instance does not own to the C runtime.
private __gshared bool libuvAllocatorSecure;

private extern (C) void* antUvSecureMalloc(size_t size) nothrow @nogc
{
    return secureMalloc(size);
}

private extern (C) void* antUvSecureRealloc(void* memory, size_t size) nothrow @nogc
{
    return secureRealloc(memory, size);
}

private extern (C) void* antUvSecureCalloc(size_t count, size_t size) nothrow @nogc
{
    return secureCalloc(count, size);
}

private extern (C) void antUvSecureFree(void* memory) nothrow @nogc
{
    secureFree(memory);
}

pragma(crt_constructor)
private extern (C) void antUvInstallSecureAllocator() nothrow @nogc
{
    if (!secureAllocatorLinked()) return;
    libuvAllocatorSecure = uv_replace_allocator(&antUvSecureMalloc, &antUvSecureRealloc,
        &antUvSecureCalloc, &antUvSecureFree) == 0;
}

/// True when libuv allocates from the secure mimalloc instance
/// (`antfarm.secure_allocation`, build option `AntfarmMimallocSecure`), as
/// ant_uv's receive windows, outboxes and socket handles then do. False in
/// other builds, where all of them use the C runtime.
bool uvAllocatorIsSecure() nothrow @nogc @trusted
{
    return libuvAllocatorSecure; // written once, before main
}

/// The "no processor" sentinel for `UvLoopOptions.cpu`.
enum ProcessorId noProcessor = ProcessorId(ushort.max, ushort.max);

/// What the application's step hook did in one loop iteration.
struct UvStepResult
{
    /// Something ran or was published: the loop polls without blocking.
    bool progress;
    /// Earliest `MonoTime` tick the hook needs to run again; `long.max` for
    /// none. The loop arms a timer for it before blocking.
    long deadlineTicks = long.max;
}

/// Everything `UvLoop.create` reads.
struct UvLoopOptions
{
    /// The CPU the loop thread pins itself to; `noProcessor` leaves its
    /// affinity as inherited from the creating thread.
    ProcessorId cpu = noProcessor;
    /// Request ring slots: a power of two, 2 to 2^20.
    uint ringCapacity = 1024;
    /// Operations in libuv at once, plus completions waiting for a full
    /// completion ring; 0 means `ringCapacity`. At most 65536.
    uint credits;
    /// The allocator for a `readFile` that names neither a `buffer` nor an
    /// `allocator`; unset means `ActorAllocator.cRuntime()`. Set it once to
    /// the application's switch between arenas and a general allocator such
    /// as mimalloc. The contract is `UvRequest.allocator`'s.
    ActorAllocator allocator;
    /// libuv's auxiliary pool size (`UV_THREADPOOL_SIZE`, 1 to 1024); 0
    /// keeps the environment's value or libuv's default of 4. Effective only
    /// if nothing in the process used the pool before.
    uint auxThreads;
    /// CPUs for libuv's auxiliary threads; empty means the creating
    /// thread's affinity, so the threads do not inherit the loop's pin.
    const(ProcessorId)[] auxCpus;
    /// Priority for libuv's auxiliary threads.
    UvAuxPriority auxPriority = UvAuxPriority.unchanged;
    /// Runs once on the loop thread before it serves, for example to build a
    /// `UvFibers`. If it throws, the loop fails and closes.
    void delegate() start;
    /// Runs on the loop thread once per iteration, between draining requests
    /// and polling libuv; must return promptly. If it throws, the loop fails,
    /// stops calling it and closes.
    UvStepResult delegate() step;
    /// Runs once on the loop thread after every request is settled and
    /// before the loop is closed, whenever `start` ran.
    void delegate() stop;
    /// How long `close` keeps serving before it cancels what is outstanding.
    Duration closeGrace = 5.seconds;
    /// How long `close` then waits for terminal callbacks before it
    /// abandons the rest. An abandoned `readFile` job frees its own block
    /// when it ends and counts itself out of `UvLoop.abandonedJobs`; zero
    /// here means accepting such jobs on every close that finds one running.
    Duration abandonAfter = 5.seconds;
    /// Linux: let libuv issue `open`, `close`, `read`, `write`, `stat` and
    /// `fstat` through io_uring (`UV_LOOP_USE_IO_URING_SQPOLL`, libuv 1.49
    /// or later) instead of its auxiliary pool. `create` sets
    /// `UV_USE_IO_URING=1` unless the environment sets it already; a value
    /// of 0 there keeps the pool. `create` also builds the ring, before the
    /// loop takes requests, so no request pays its setup. The kernel runs
    /// the operations on a polling thread of its own, which spins while the
    /// ring is busy and copies in turn what the pool's threads copy side by
    /// side; `readFile` stays a pool job for that reason. libuv falls back
    /// to the pool for an operation the ring cannot take. Ignored on other
    /// systems; `UvLoop.ioUring` reports whether it was configured.
    bool ioUring;
}

/// What `UvLoop.close` found.
struct UvCloseReport
{
    /// Requests published, cancelled ones included.
    ulong completed;
    /// Requests published with `UV_ECANCELED`.
    ulong cancelled;
    /// Requests published `abandoned`: their operations may still be
    /// running. `UvLoop.abandonedJobs` counts the `readFile` jobs among them
    /// that have not ended.
    ulong abandoned;
    /// Completion ring elements never pushed: the ring was closed, or the
    /// loop gave up waiting for room.
    ulong undelivered;
    /// `uv_loop_close`'s result: 0 when the loop was closed and freed;
    /// `UV_EBUSY` when it was left open because operations were abandoned.
    int loopClose;
    /// The loop thread's first failure, or null.
    Throwable failure;
}

/// Thrown by `UvLoop.create` for invalid options or a failed start, and by
/// `UvLoop.close` when the loop thread failed.
class UvLoopException : Exception
{
    /// The close report, when thrown by `close`.
    UvCloseReport report;

    /// Message and optional cause.
    this(string message, Throwable cause = null, string file = __FILE__,
        size_t line = __LINE__) pure nothrow @safe
    {
        super(message, file, line, cause);
    }
}

private shared int gLoopClaimed;

private enum ulong tagSubmit = 1;
private enum ulong tagCancel = 2;
private enum ulong gateClosed = 1UL << 63;
package enum uint noSlot = uint.max;
package enum int alreadyPublished = 1; // a start that published synchronously
private enum uint submitBatch = 64; // requests dequeued per loop iteration
private enum uint controlCapacity = 256; // control ring slots (cancellations)

private enum State : int { starting, open, failed, closed }
private enum ClosePhase : ubyte { open, grace, cancelling }

// Loop-thread bookkeeping for one in-flight operation. `uv` points at the
// operation's libuv storage, used as a uv_fs_t, a uv_timer_t or a uv_work_t.
// While a readFile job runs, the auxiliary thread owns the read fields
// (`file` through `allocator`); libuv's queue orders them both ways.
package struct OpSlot
{
    void* uv;
    void* owner; // the UvLoop
    uv_loop_t* uvLoop; // for the job's synchronous calls, which only store it
    UvRequest* request; // null once published
    ulong ticket;
    uint index;
    uint next = noSlot;
    bool inUse;
    bool handleOpen; // `uv` is an initialized timer handle: close before reuse
    bool cancelling;
    bool queueCancelled; // uv_cancel took the job before a thread did: its callback is posted
    shared bool stop; // a cancel the running job polls between steps
    shared uint phase; // JobPhase
    shared(uint)* abandonedJobs; // the loop's count, in memory that outlives the loop
    UvOp op;
    const(char)* path;
    int file = -1;
    long status;
    ulong fileSize;
    ulong filled;
    ubyte* buffer;
    size_t capacity;
    bool allocated; // `buffer` came from `allocator` at `alignment`
    size_t alignment;
    ActorAllocator allocator;
}

package struct PendingDelivery
{
    SlotRing!RingElement* ring;
    RingElement element;
    FiberGenerationTrigger trigger; // advanced once the element is on the ring
}

/// One libuv loop on its own thread. Create it with `create`, submit from
/// any thread, and `close` it from any thread but the loop's.
final class UvLoop
{
    /// Validate `options`, claim the process's one loop, spawn and pin the
    /// loop thread, create the loop, warm and place libuv's auxiliary pool,
    /// and return once the loop serves. Throws `UvLoopException` on invalid
    /// options, a second open loop, or a failed start.
    static UvLoop create(UvLoopOptions options = UvLoopOptions.init)
    {
        validate(options);
        if (!cas(&gLoopClaimed, 0, 1))
            throw new UvLoopException("ant_uv: a UvLoop is already open in this process "
                ~ "(libuv's auxiliary pool is process-global)");
        UvLoop loop;
        try
            loop = new UvLoop(options);
        catch (Throwable t)
        {
            atomicStore(gLoopClaimed, 0);
            throw t;
        }
        try
        {
            loop.thread_ = new Thread(&loop.threadMain);
            loop.thread_.isDaemon = false;
            loop.thread_.start();
        }
        catch (Throwable t)
        {
            // No loop thread: release what the constructor took.
            loop.releaseRings();
            atomicStore(gLoopClaimed, 0);
            throw t;
        }
        while (atomicLoad!(MemoryOrder.acq)(loop.state_) == State.starting)
            Thread.sleep(50.usecs);
        if (atomicLoad!(MemoryOrder.acq)(loop.state_) == State.failed)
        {
            loop.thread_.join();
            loop.releaseRings();
            atomicStore(gLoopClaimed, 0);
            auto cause = loop.startFailure_;
            throw new UvLoopException("ant_uv: the loop thread failed to start: "
                ~ (cause is null ? "unknown" : cause.msg), cause);
        }
        return loop;
    }

    /// Hand `request` to the loop. Any thread, including the loop's own;
    /// never blocks. On `accepted` the loop owns the request until it
    /// publishes; otherwise the caller keeps it. A request still owning a
    /// `readFile` allocation is `invalid` until `takeBuffer` or `freeBuffer`.
    /// `@system`: the loop keeps the pointer until publication. `@safe` code
    /// submits through `submitAndBlock`, a Fiber's `submitAndWait`, or a
    /// `UvOutbox`.
    UvSubmit submit(UvRequest* request) nothrow @nogc
    {
        if (request is null || !wellFormed(request)) return UvSubmit.invalid;
        immutable prior = atomicLoad!(MemoryOrder.acq)(request.state_);
        if (prior == UvRequestState.queued) return UvSubmit.invalid;
        if (atomicLoad!(MemoryOrder.acq)(closeRequested_) != 0) return UvSubmit.closed;
        request.result = 0;
        request.size = 0;
        atomicStore!(MemoryOrder.raw)(request.cancel_, 0);
        immutable ticket = atomicFetchAdd!(MemoryOrder.raw)(tickets_, 1UL) + 1;
        immutable previousTicket = request.ticket_;
        request.ticket_ = ticket;
        atomicStore!(MemoryOrder.raw)(request.state_, cast(uint) UvRequestState.queued);
        RingElement element;
        element.tag = tagSubmit;
        element.generation = ticket;
        element.pointer = cast(ulong) cast(size_t) request;
        immutable pushed = requests_.tryPush(element);
        if (pushed == RingPush.pushed)
        {
            wake();
            return UvSubmit.accepted;
        }
        request.ticket_ = previousTicket;
        atomicStore!(MemoryOrder.rel)(request.state_, prior);
        return pushed == RingPush.full ? UvSubmit.full : UvSubmit.closed;
    }

    /// Submit `request` and hold the calling thread in short sleeps until
    /// the loop publishes it, retrying while the request ring is full. The
    /// request is the caller's again when this returns, whatever it
    /// returns, so a request on the caller's stack is sound: this is how
    /// `@safe` code outside a Fiber submits, for example to open a socket
    /// or resolve a name during setup. The request may name an `event` or a
    /// `trigger` but not a `callback` or a `completions` ring, whose
    /// deliveries would follow the return (`invalid`). Any thread but the
    /// loop's, where it would wait for itself (`UvLoopException`).
    UvSubmit submitAndBlock(scope ref UvRequest request) @trusted
    {
        if (onLoopThread)
            throw new UvLoopException(
                "ant_uv: submitAndBlock on the loop thread would wait for itself");
        if (request.callback !is null || request.completions !is null) return UvSubmit.invalid;
        for (;;)
        {
            immutable r = submit(&request);
            if (r == UvSubmit.accepted) break;
            if (r != UvSubmit.full) return r;
            Thread.sleep(50.usecs);
        }
        while (!request.finished)
            Thread.sleep(50.usecs);
        return UvSubmit.accepted;
    }

    /// Ask the loop to cancel `request`'s latest submission. Any thread that
    /// owns the request's lifetime. A request not yet started is published
    /// with `UV_ECANCELED` without reaching libuv; a timer is stopped; file
    /// work libuv has not started is cancelled and file work it has started
    /// runs to completion (`readFile` stops at its next step). False when
    /// the control ring is full or closed: retry later. Idempotent.
    bool cancel(UvRequest* request) nothrow @nogc
    {
        if (request is null) return false;
        atomicStore!(MemoryOrder.rel)(request.cancel_, 1);
        RingElement element;
        element.tag = tagCancel;
        element.generation = request.ticket_;
        element.pointer = cast(ulong) cast(size_t) request;
        if (controls_.tryPush(element) != RingPush.pushed) return false;
        wake();
        return true;
    }

    /// Wake the loop thread out of `uv_run`. Any thread, including from a
    /// Farm callback; a no-op once the loop has closed.
    void wake() nothrow @nogc @trusted
    {
        immutable before = atomicFetchAdd!(MemoryOrder.acq_rel)(wakeGate_, 1UL);
        if ((before & gateClosed) == 0)
            uv_async_send(async_);
        atomicFetchSub!(MemoryOrder.acq_rel)(wakeGate_, 1UL);
    }

    /// Close: refuse new requests, keep serving for `closeGrace`, then
    /// cancel what is outstanding and wait `abandonAfter` for libuv's
    /// terminal callbacks, publish anything still running as `abandoned`,
    /// run the `stop` hook, close the loop and join its thread. A `readFile`
    /// job that finished during the wait but whose callback the loop had
    /// not yet run is collected rather than abandoned; one still running is
    /// counted in `abandonedJobs`. Any thread but the loop's; concurrent
    /// and repeated calls return the same report.
    /// Throws `UvLoopException`, carrying the report, when the loop thread
    /// failed.
    UvCloseReport close()
    {
        if (onLoopThread)
            throw new UvLoopException("ant_uv: UvLoop.close called on the loop thread");
        if (cas(&closeRequested_, 0, 1))
        {
            requests_.close();
            wake();
            thread_.join();
            atomicStore(gLoopClaimed, 0);
            atomicStore!(MemoryOrder.rel)(joined_, 1);
        }
        else
            while (atomicLoad!(MemoryOrder.acq)(joined_) == 0)
                Thread.sleep(100.usecs);
        auto report = UvCloseReport(atomicLoad(completed_), atomicLoad(cancelled_),
            atomicLoad(abandoned_), atomicLoad(undelivered_), loopClose_, failure_);
        if (failure_ !is null)
        {
            auto e = new UvLoopException("ant_uv: the loop thread failed: " ~ failure_.msg,
                failure_);
            e.report = report;
            throw e;
        }
        return report;
    }

    // Loop thread only, outside libuv callbacks (Fibers run from the step
    // hook, never inside uv_run): serve until `request` is published, asking
    // for its cancellation first. A cancelled loop-thread Fiber cannot park
    // and must not unwind while the loop owns a request on its stack.
    package void serveUntilPublished(UvRequest* request)
    {
        bool asked;
        while (!request.finished)
        {
            if (!asked) asked = cancel(request);
            bool progress = drainControls();
            if (retryPending()) progress = true;
            if (resumePaused(this)) progress = true;
            if (closePhase_ == ClosePhase.cancelling)
            {
                if (cancelQueued()) progress = true;
            }
            else if (drainRequests())
                progress = true;
            if (request.finished) break;
            runOnce(progress, MonoTime.currTime.ticks + toTicks(1.msecs));
        }
    }

    /// The loop whose thread is calling, or null on any other thread: how
    /// the `start`, `step` and `stop` hooks and loop-thread Fibers reach it.
    static @property UvLoop current() nothrow @nogc @safe
    {
        return tlsCurrent_;
    }

    /// True on the loop thread.
    @property bool onLoopThread() const nothrow @nogc @safe
    {
        return thread_ !is null && Thread.getThis() is thread_;
    }

    /// True until `close` begins or the loop fails.
    @property bool isOpen() const nothrow @nogc @safe
    {
        return atomicLoad!(MemoryOrder.acq)(state_) == State.open
            && atomicLoad!(MemoryOrder.acq)(closeRequested_) == 0
            && atomicLoad!(MemoryOrder.acq)(failed_) == 0;
    }

    /// True once the loop thread recorded a failure.
    @property bool failed() const nothrow @nogc @safe
    {
        return atomicLoad!(MemoryOrder.acq)(failed_) != 0;
    }

    /// Requests accepted so far (tickets issued, including refused pushes'
    /// discarded tickets).
    @property ulong submitted() const nothrow @nogc @safe { return atomicLoad(tickets_); }
    /// Requests published so far.
    @property ulong completed() const nothrow @nogc @safe { return atomicLoad(completed_); }
    /// Requests published with `UV_ECANCELED` so far.
    @property ulong cancelled() const nothrow @nogc @safe { return atomicLoad(cancelled_); }
    /// Most operations in libuv at once so far.
    @property ulong maxInFlight() const nothrow @nogc @safe { return atomicLoad(maxInFlight_); }
    /// Completions that waited for room in a completion ring so far.
    @property ulong deferredDeliveries() const nothrow @nogc @safe { return atomicLoad(deferred_); }
    /// The credit limit in effect.
    @property uint credits() const nothrow @nogc @safe { return slotCount_; }

    /// `readFile` jobs that `close` abandoned and that have not ended. Each
    /// may still call its allocator and write into its `buffer`; when it
    /// ends it frees the block it allocated and leaves this count. Zero
    /// after `close` means no abandoned job will touch an allocator again.
    /// Any thread, at any time; zero before `close`.
    @property uint abandonedJobs() const nothrow @nogc @trusted
    {
        auto cell = abandonedJobs_;
        return cell is null ? 0 : atomicLoad!(MemoryOrder.acq)(*cell);
    }
    /// libuv's auxiliary threads as placed by `create`.
    @property const(UvAuxThread)[] auxThreads() const nothrow @nogc @safe { return auxThreads_; }
    /// True when `UvLoopOptions.ioUring` took effect: Linux 5.10.186 or
    /// later, libuv accepted the option, and `UV_USE_IO_URING` is positive.
    /// The kernel may still refuse the ring, and libuv then uses its pool.
    @property bool ioUring() const nothrow @nogc @safe { return ioUring_; }

    /// The loop's clock: `MonoTime` in nanoseconds, the unit of every
    /// transport timestamp (`UvDatagram.arrivalNanos`, `UvRequest.stampAt`).
    /// Any thread; the caller's own `MonoTime` compares through it.
    static long nanos() nothrow @nogc @trusted
    {
        return monoNanos();
    }

    /// A socket's counters, meaningful between its open's and its close's
    /// publications; an id out of range reads as zeros.
    UvSocketStats socketStats(int socket) const nothrow @nogc @trusted
    {
        UvSocketStats r;
        if (socket < 0 || socket >= maxSockets || sockets_ is null) return r;
        auto s = &sockets_[socket];
        r.received = atomicLoad(s.stats.received);
        r.dropped = atomicLoad(s.stats.dropped);
        r.truncated = atomicLoad(s.stats.truncated);
        r.errors = atomicLoad(s.stats.errors);
        r.sent = atomicLoad(s.stats.sent);
        r.sendErrors = atomicLoad(s.stats.sendErrors);
        r.paused = atomicLoad(s.stats.paused);
        return r;
    }

    /// ditto
    alias udpStats = socketStats;

    /// One line: libuv version, loop CPU, ring, credits, file I/O path,
    /// auxiliary threads.
    string summary() const
    {
        import std.format : format;
        auto v = uv_version_string();
        string aux;
        foreach (i, ref t; auxThreads_)
            aux ~= format("%s%s:%s%s", i == 0 ? "" : " ", t.threadId, formatCpus(t.cpus),
                t.error == 0 ? "" : format("(error %s)", t.error));
        return format("UvLoop: libuv %s, loop thread %s, ring %s, credits %s, file operations through %s, "
            ~ "%s auxiliary thread(s) priority %s [%s]",
            v[0 .. strlen(v)],
            options_.cpu == noProcessor ? "unpinned" : format("%s:%s", options_.cpu.group, options_.cpu.lp),
            requests_.capacity, slotCount_, ioUring_ ? "io_uring" : "the pool", auxThreads_.length,
            auxThreads_.length == 0 ? 0 : auxThreads_[0].priority, aux);
    }

package:
    UvLoopOptions options_;
    uv_loop_t* loop_;
    Socket* sockets_; // maxSockets entries, allocated before the loop opens
    uint socketsClosing_;
    uint pausedStreams_; // streams whose reading stopped on an exhausted window
    RingCommit[maxRingCommits] ringCommits_;
    shared(uint)* abandonedJobs_; // leaked with the slots when a job is abandoned

    static long toTicks(Duration d) nothrow @nogc
    {
        if (d == Duration.max) return long.max / 2;
        return scaleClock(d.total!"hnsecs", 10_000_000, MonoTime.ticksPerSecond);
    }

    // libuv calls the request's callback from uv_run only, so naming the slot
    // once the call accepted the request is early enough.
    static int armed(OpSlot* slot, int rc) nothrow @nogc
    {
        if (rc >= 0) uv_req_set_data(cast(uv_req_t*) slot.uv, slot);
        return rc;
    }

    static uv_buf_t makeBuf(ubyte* base, size_t length) nothrow @nogc
    {
        uv_buf_t buf;
        buf.base = cast(char*) base;
        buf.len = cast(typeof(buf.len)) length;
        return buf;
    }

    // Release now, or after the timer handle's close callback.
    void finishSlot(OpSlot* slot) nothrow @nogc
    {
        if (slot.handleOpen)
            uv_close(cast(uv_handle_t*) slot.uv, &onOpClosed);
        else
            releaseSlot(slot);
    }

    void releaseSlot(OpSlot* slot) nothrow @nogc
    {
        assert(slot.inUse);
        slot.inUse = false;
        slot.handleOpen = false;
        slot.request = null;
        slot.next = freeHead_;
        freeHead_ = slot.index;
        --slotsInUse_;
    }

    // Publication: snapshot the delivery targets, write the outputs, release
    // the state (the last access to the record), then deliver.
    void publish(UvRequest* request, long result, ulong size,
        UvRequestState terminal = UvRequestState.done) nothrow @nogc
    {
        auto trigger = request.trigger;
        auto event = request.event;
        auto callback = request.callback;
        auto context = request.context;
        auto ring = request.completions;
        immutable user = request.user;
        immutable ticket = request.ticket_;
        immutable op = request.op;
        request.result = result;
        request.size = size;
        bump(completed_);
        if (result == UV_ECANCELED) bump(cancelled_);
        if (terminal == UvRequestState.abandoned) bump(abandoned_);
        atomicStore!(MemoryOrder.rel)(request.state_, cast(uint) terminal);
        if (trigger !is null) trigger.advance();
        if (event !is null) event.set();
        if (callback !is null) callback(request, context);
        if (ring !is null)
        {
            RingElement e;
            e.tag = user;
            e.generation = ticket;
            e.pointer = cast(ulong) cast(size_t) request;
            e.payload[0] = cast(ulong) result;
            e.payload[1] = size;
            e.payload[2] = op;
            e.payload[3] = terminal;
            deliver(ring, e);
        }
    }

    // True when the element is on the ring or queued to reach it; false
    // when it never will (a closed ring, or no room to queue it). A trigger
    // is advanced once the element is on the ring.
    bool deliver(SlotRing!RingElement* ring, ref RingElement e,
        FiberGenerationTrigger trigger = null) nothrow @nogc
    {
        if (pendingCount_ == 0)
        {
            immutable r = ring.tryPush(e);
            if (r == RingPush.pushed)
            {
                if (trigger !is null) trigger.advance();
                return true;
            }
            if (r == RingPush.closed)
            {
                bump(undelivered_);
                return false;
            }
        }
        // Full, or older deliveries wait: keep order, hold credit, retry.
        if (pendingCount_ == pendingCap_)
        {
            bump(undelivered_);
            return false;
        }
        pending_[(pendingHead_ + pendingCount_) % pendingCap_] = PendingDelivery(ring, e, trigger);
        ++pendingCount_;
        bump(deferred_);
        return true;
    }

private:
    static UvLoop tlsCurrent_; // thread-local: set on the loop thread only
    Thread thread_;
    SlotRing!RingElement* requests_;
    SlotRing!RingElement* controls_;
    shared ulong tickets_;
    shared ulong wakeGate_ = gateClosed; // count of wakers in progress, plus gateClosed
    shared int state_;
    shared int closeRequested_;
    shared int joined_;
    shared int failed_;
    Throwable startFailure_;
    Throwable failure_;
    shared ulong completed_, cancelled_, abandoned_, undelivered_, maxInFlight_, deferred_;
    int loopClose_;
    UvAuxThread[] auxThreads_;

    // Loop thread only.
    uv_async_t* async_;
    uv_timer_t* stepTimer_;
    bool stepTimerOpen_, asyncOpen_;
    OpSlot* slots_;
    uint slotCount_;
    uint freeHead_ = noSlot;
    uint slotsInUse_;
    void* slotMemory_;
    size_t slotStride_;
    PendingDelivery* pending_;
    size_t pendingCap_, pendingHead_, pendingCount_;
    bool ioUring_; // set before the loop opens; read anywhere after
    ClosePhase closePhase_;
    long phaseDeadline_;
    bool loopAbandoned_;
    InheritedAffinity inheritedAffinity_;

    this(UvLoopOptions options)
    {
        options_ = options;
        options_.auxCpus = options.auxCpus.dup;
        slotCount_ = options.credits == 0 ? options.ringCapacity : options.credits;
        requests_ = SlotRing!RingElement.create(options.ringCapacity);
        controls_ = SlotRing!RingElement.create(controlCapacity);
        if (requests_ is null || controls_ is null)
        {
            releaseRings();
            throw new UvLoopException("ant_uv: ring allocation failed");
        }
    }

    ~this()
    {
        releaseRings();
        // Abandoned jobs still subtract from the cell: leave it to them.
        if (abandonedJobs_ !is null && !loopAbandoned_) free(cast(void*) abandonedJobs_);
        abandonedJobs_ = null;
    }

    void releaseRings() nothrow @nogc
    {
        if (requests_ !is null) requests_.destroy();
        if (controls_ !is null) controls_.destroy();
        requests_ = null;
        controls_ = null;
    }

    static void validate(ref const UvLoopOptions o)
    {
        import std.format : format;
        alias Ring = SlotRing!RingElement;
        if (!Ring.validCapacity(o.ringCapacity))
            throw new UvLoopException(format("ant_uv: ringCapacity %s is not a power of two in 2 .. 2^20",
                o.ringCapacity));
        if (o.credits > 65_536)
            throw new UvLoopException(format("ant_uv: credits %s exceeds 65536", o.credits));
        if (!o.allocator.valid && (o.allocator.allocate !is null || o.allocator.deallocate !is null))
            throw new UvLoopException("ant_uv: allocator has only one of its halves set");
        if (o.auxThreads > 1024)
            throw new UvLoopException(format("ant_uv: auxThreads %s exceeds libuv's 1024", o.auxThreads));
        if (o.closeGrace < Duration.zero || o.abandonAfter < Duration.zero)
            throw new UvLoopException("ant_uv: closeGrace and abandonAfter must not be negative");
        validateAuxCpus(o.auxCpus);
    }

    // ---- the loop thread ----------------------------------------------------

    void threadMain()
    {
        tlsCurrent_ = this;
        scope (exit) tlsCurrent_ = null;
        try
            initialize();
        catch (Throwable t)
        {
            startFailure_ = t;
            atomicStore!(MemoryOrder.rel)(state_, State.failed);
            return;
        }
        atomicStore!(MemoryOrder.rel)(state_, State.open);
        bool stepEnabled = options_.step !is null;
        bool started;
        if (options_.start !is null)
        {
            started = true;
            try
                options_.start();
            catch (Throwable t)
            {
                recordFailure(t);
                stepEnabled = false;
                beginCancelling(MonoTime.currTime.ticks);
            }
        }
        for (;;)
        {
            try
            {
                serve(stepEnabled);
                break;
            }
            catch (Throwable t)
            {
                recordFailure(t);
                stepEnabled = false;
                if (closePhase_ != ClosePhase.cancelling)
                    beginCancelling(MonoTime.currTime.ticks);
            }
        }
        if (started && options_.stop !is null)
        {
            try
                options_.stop();
            catch (Throwable t)
                recordFailure(t);
        }
        teardown();
        atomicStore!(MemoryOrder.rel)(state_, State.closed);
    }

    void recordFailure(Throwable t) nothrow
    {
        if (failure_ is null) failure_ = t;
        atomicStore!(MemoryOrder.rel)(failed_, 1);
        requests_.close();
    }

    void serve(bool stepEnabled)
    {
        for (;;)
        {
            bool progress = drainControls();
            if (retryPending()) progress = true;
            if (resumePaused(this)) progress = true;
            immutable now = MonoTime.currTime.ticks;
            if (closePhase_ == ClosePhase.open && atomicLoad!(MemoryOrder.acq)(closeRequested_) != 0)
            {
                closePhase_ = ClosePhase.grace;
                phaseDeadline_ = now + toTicks(options_.closeGrace);
            }
            if (closePhase_ == ClosePhase.cancelling)
            {
                if (cancelQueued()) progress = true;
            }
            else if (drainRequests())
                progress = true;
            long deadline = long.max;
            if (stepEnabled)
            {
                auto r = options_.step();
                if (r.progress) progress = true;
                deadline = r.deadlineTicks;
            }
            if (closePhase_ != ClosePhase.open)
            {
                if (settled()) return;
                if (now >= phaseDeadline_)
                {
                    if (closePhase_ == ClosePhase.grace)
                        beginCancelling(now);
                    else
                    {
                        abandonOutstanding();
                        return;
                    }
                    progress = true;
                }
                if (phaseDeadline_ < deadline) deadline = phaseDeadline_;
            }
            if (pendingCount_ != 0 || pausedStreams_ != 0)
            {
                // A completion ring's consumer frees room, and a chunk's
                // holder releases it, without telling the loop: retry on a
                // short timer rather than only on wakes.
                immutable retry = now + toTicks(pausedPollMs.msecs);
                if (retry < deadline) deadline = retry;
            }
            runOnce(progress, deadline);
        }
    }

    bool settled() nothrow @nogc
    {
        return requests_.drained && slotsInUse_ == 0 && pendingCount_ == 0 && socketsClosing_ == 0;
    }

    void runOnce(bool progress, long deadline) nothrow @nogc
    {
        if (progress)
        {
            uv_run(loop_, uv_run_mode.UV_RUN_NOWAIT);
            return;
        }
        if (deadline != long.max)
        {
            immutable now = MonoTime.currTime.ticks;
            if (deadline <= now)
            {
                uv_run(loop_, uv_run_mode.UV_RUN_NOWAIT);
                return;
            }
            // UV_RUN_ONCE has no timeout: a timer bounds the poll.
            immutable ms = scaleClock(deadline - now, MonoTime.ticksPerSecond, 1000) + 1;
            uv_update_time(loop_);
            uv_timer_start(stepTimer_, &noopCallback!(uv_timer_t), cast(ulong) ms, 0);
            uv_run(loop_, uv_run_mode.UV_RUN_ONCE);
            uv_timer_stop(stepTimer_);
            return;
        }
        uv_run(loop_, uv_run_mode.UV_RUN_ONCE);
    }

    bool drainControls() nothrow @nogc
    {
        bool any;
        RingElement e;
        while (controls_.tryPop(e))
        {
            any = true;
            if (e.tag == tagCancel)
                applyCancel(cast(UvRequest*) cast(size_t) e.pointer, e.generation);
        }
        return any;
    }

    bool haveCredit() nothrow @nogc
    {
        return freeHead_ != noSlot && slotsInUse_ + pendingCount_ < slotCount_;
    }

    bool drainRequests() nothrow @nogc
    {
        uint taken;
        RingElement e;
        while (taken < submitBatch && haveCredit() && requests_.tryPop(e))
        {
            ++taken;
            start(cast(UvRequest*) cast(size_t) e.pointer, e.generation);
        }
        return taken != 0;
    }

    // Close or failure: everything still queued is published cancelled
    // without reaching libuv.
    bool cancelQueued() nothrow @nogc
    {
        bool any;
        RingElement e;
        while (requests_.tryPop(e))
        {
            any = true;
            publish(cast(UvRequest*) cast(size_t) e.pointer, UV_ECANCELED, 0);
        }
        return any;
    }

    void beginCancelling(long now) nothrow @nogc
    {
        closePhase_ = ClosePhase.cancelling;
        requests_.close();
        phaseDeadline_ = now + toTicks(options_.abandonAfter);
        cancelQueued();
        foreach (i; 0 .. slotCount_)
            if (slots_[i].inUse && slots_[i].request !is null)
                cancelSlot(&slots_[i]);
    }

    // Close gave up waiting. A readFile job still running is abandoned: it
    // frees its own block when it ends and counts itself out of
    // `abandonedJobs`. One that already ended, or that uv_cancel took before
    // any thread did, has its callback posted: that one is collected here,
    // a completion rather than an abandonment.
    void abandonOutstanding() nothrow @nogc
    {
        foreach (i; 0 .. slotCount_)
        {
            auto slot = &slots_[i];
            if (!slot.inUse) continue;
            if (slot.op == UvOp.readFile && collectReadJob(this, slot)) continue;
            loopAbandoned_ = true; // libuv still holds this slot's memory
            if (slot.request is null) continue;
            auto request = slot.request;
            slot.request = null;
            publish(request, UV_ECANCELED, 0, UvRequestState.abandoned);
        }
        foreach (i; 0 .. maxSockets)
        {
            auto s = &sockets_[i];
            if (!s.inUse || s.closeRequest is null) continue;
            loopAbandoned_ = true; // libuv still holds the handle
            auto request = s.closeRequest;
            s.closeRequest = null;
            publish(request, UV_ECANCELED, 0, UvRequestState.abandoned);
        }
        atomicStore(undelivered_, atomicLoad(undelivered_) + pendingCount_);
        pendingCount_ = 0;
    }

    // ---- starting operations --------------------------------------------------

    void start(UvRequest* request, ulong ticket) nothrow @nogc
    {
        if (atomicLoad!(MemoryOrder.acq)(request.cancel_) != 0
            || closePhase_ == ClosePhase.cancelling)
        {
            publish(request, UV_ECANCELED, 0);
            return;
        }
        if (request.op == UvOp.nop)
        {
            publish(request, 0, 0);
            return;
        }
        // Socket setup and teardown publish from the loop thread without a
        // slot; connects, writes and shutdowns are operations like any other.
        switch (request.op)
        {
        case UvOp.udpOpen:
            openUdp(this, request);
            return;
        case UvOp.udpClose:
            closeSocket(this, request, false);
            return;
        case UvOp.tcpListen:
            listenTcp(this, request);
            return;
        case UvOp.tcpStart:
            startTcp(this, request);
            return;
        case UvOp.tcpClose:
            closeSocket(this, request, true);
            return;
        default:
            break;
        }
        auto slot = takeSlot();
        slot.request = request;
        slot.ticket = ticket;
        slot.op = request.op;
        slot.cancelling = false;
        slot.queueCancelled = false;
        atomicStore!(MemoryOrder.raw)(slot.stop, false);
        atomicStore!(MemoryOrder.raw)(slot.phase, cast(uint) JobPhase.running);
        slot.path = null;
        slot.file = -1;
        slot.status = 0;
        slot.fileSize = 0;
        slot.filled = 0;
        slot.buffer = null;
        slot.capacity = 0;
        slot.allocated = false;
        auto fs = cast(uv_fs_t*) slot.uv;
        enum fsCb = &reqTrampoline!(uv_fs_t, "fsDone");
        int rc;
        final switch (request.op)
        {
        case UvOp.nop:
            assert(0);
        case UvOp.timer:
            rc = startTimer(slot, request.timeoutMs);
            break;
        case UvOp.open:
            rc = armed(slot, uv_fs_open(loop_, fs, request.path, request.flags, request.mode, fsCb));
            break;
        case UvOp.close:
            rc = armed(slot, uv_fs_close(loop_, fs, request.file, fsCb));
            break;
        case UvOp.read:
        {
            auto buf = makeBuf(request.buffer, request.length);
            rc = armed(slot, uv_fs_read(loop_, fs, request.file, &buf, 1, request.offset, fsCb));
            break;
        }
        case UvOp.write:
        {
            auto buf = makeBuf(request.buffer, request.length);
            rc = armed(slot, uv_fs_write(loop_, fs, request.file, &buf, 1, request.offset, fsCb));
            break;
        }
        case UvOp.stat:
            rc = armed(slot, uv_fs_stat(loop_, fs, request.path, fsCb));
            break;
        case UvOp.fstat:
            rc = armed(slot, uv_fs_fstat(loop_, fs, request.file, fsCb));
            break;
        case UvOp.readFile:
            rc = startReadJob(this, slot, request);
            break;
        case UvOp.udpOpen, UvOp.udpClose, UvOp.tcpListen, UvOp.tcpStart, UvOp.tcpClose:
            assert(0);
        case UvOp.udpSend:
            rc = sendUdp(this, slot, request);
            if (rc == alreadyPublished) return;
            break;
        case UvOp.resolve:
            rc = startResolve(this, slot, request);
            break;
        case UvOp.tcpConnect:
            rc = connectTcp(this, slot, request);
            break;
        case UvOp.tcpWrite:
            rc = writeTcp(this, slot, request);
            if (rc == alreadyPublished) return;
            break;
        case UvOp.tcpShutdown:
            rc = shutdownTcp(this, slot, request);
            break;
        }
        if (rc < 0)
        {
            // Refused synchronously: no callback will follow.
            slot.request = null;
            finishSlot(slot);
            publish(request, rc, 0);
        }
    }

    int startTimer(OpSlot* slot, ulong timeoutMs) nothrow @nogc
    {
        auto timer = cast(uv_timer_t*) slot.uv;
        immutable rc = uv_timer_init(loop_, timer);
        if (rc < 0) return rc;
        slot.handleOpen = true;
        uv_handle_set_data(cast(uv_handle_t*) timer, slot);
        uv_update_time(loop_);
        return uv_timer_start(timer, &onOpTimer, timeoutMs, 0);
    }

    OpSlot* takeSlot() nothrow @nogc
    {
        assert(freeHead_ != noSlot);
        auto slot = &slots_[freeHead_];
        freeHead_ = slot.next;
        slot.next = noSlot;
        slot.inUse = true;
        ++slotsInUse_;
        if (slotsInUse_ > atomicLoad!(MemoryOrder.raw)(maxInFlight_))
            atomicStore!(MemoryOrder.raw)(maxInFlight_, cast(ulong) slotsInUse_);
        return slot;
    }

    // ---- cancellation ---------------------------------------------------------

    void applyCancel(UvRequest* request, ulong ticket) nothrow @nogc
    {
        // Match by address and ticket without touching the record: a
        // request that is not in flight was either not yet dequeued (its
        // flag is checked then) or already published and maybe reclaimed.
        foreach (i; 0 .. slotCount_)
        {
            auto slot = &slots_[i];
            if (slot.inUse && slot.request is request && slot.ticket == ticket)
            {
                cancelSlot(slot);
                return;
            }
        }
    }

    void cancelSlot(OpSlot* slot) nothrow @nogc
    {
        if (slot.cancelling) return;
        slot.cancelling = true;
        if (slot.op == UvOp.timer)
        {
            uv_timer_stop(cast(uv_timer_t*) slot.uv);
            timerDone(slot, UV_ECANCELED);
            return;
        }
        if (slot.op == UvOp.tcpConnect)
        {
            // Closing the handle ends the connect with UV_ECANCELED.
            auto s = socketAt(this, slot.file);
            if (s !is null && !s.closing) beginSocketClose(this, s);
            return;
        }
        // Only work libuv has not started can be cancelled; started work
        // completes, and a readFile job stops at its next step, which it
        // learns from `stop`.
        if (slot.op == UvOp.readFile) atomicStore!(MemoryOrder.rel)(slot.stop, true);
        // 0: the request was still queued and its callback is now posted
        // with UV_ECANCELED. UV_EBUSY: a thread has it, or the ring does.
        slot.queueCancelled = uv_cancel(cast(uv_req_t*) slot.uv) == 0;
    }

    // ---- completions --------------------------------------------------------

    void timerDone(OpSlot* slot, long result) nothrow @nogc
    {
        auto request = slot.request;
        slot.request = null;
        finishSlot(slot);
        if (request !is null) publish(request, result, 0);
    }

    void fsDone(OpSlot* slot) nothrow @nogc
    {
        auto req = cast(uv_fs_t*) slot.uv;
        immutable result = cast(long) uv_fs_get_result(req);
        ulong statSize;
        if (result >= 0 && (slot.op == UvOp.stat || slot.op == UvOp.fstat))
            statSize = uv_fs_get_statbuf(req).st_size;
        uv_fs_req_cleanup(req);
        auto request = slot.request;
        slot.request = null;
        releaseSlot(slot);
        if (request !is null) publish(request, result, statSize);
    }

    bool retryPending() nothrow @nogc
    {
        bool progress;
        while (pendingCount_ != 0)
        {
            auto p = &pending_[pendingHead_];
            immutable r = p.ring.tryPush(p.element);
            if (r == RingPush.full) break;
            if (r == RingPush.closed) bump(undelivered_);
            else if (p.trigger !is null) p.trigger.advance();
            pendingHead_ = (pendingHead_ + 1) % pendingCap_;
            --pendingCount_;
            progress = true;
        }
        return progress;
    }

    static void bump(ref shared ulong counter) nothrow @nogc
    {
        atomicStore!(MemoryOrder.raw)(counter, atomicLoad!(MemoryOrder.raw)(counter) + 1);
    }

    // ---- start and teardown ---------------------------------------------------

    void initialize()
    {
        import std.format : format;
        captureInheritedAffinity(inheritedAffinity_);
        if (options_.cpu != noProcessor)
        {
            immutable outcome = pinProcessor(options_.cpu);
            if (outcome != PinOutcome.pinned)
                throw new UvLoopException(format("ant_uv: pinning the loop thread to %s:%s failed: %s",
                    options_.cpu.group, options_.cpu.lp, outcome));
        }
        if (uv_version() < UV_MINIMUM_VERSION)
            throw new UvLoopException(format("ant_uv: libuv %#x is older than 1.19", uv_version()));
        if (options_.auxThreads != 0)
        {
            char[16] text;
            import core.stdc.stdio : snprintf;
            snprintf(text.ptr, text.length, "%u", options_.auxThreads);
            uv_os_setenv("UV_THREADPOOL_SIZE", text.ptr);
        }
        loop_ = cast(uv_loop_t*) malloc(uv_loop_size());
        if (loop_ is null) throw new UvLoopException("ant_uv: loop allocation failed");
        immutable rc = uv_loop_init(loop_);
        if (rc < 0)
        {
            free(loop_);
            loop_ = null;
            throw uvFailure("uv_loop_init", rc);
        }
        bool done;
        scope (exit) if (!done) abortInitialization();
        uv_loop_set_data(loop_, cast(void*) this);
        version (linux) if (options_.ioUring && ioUringKernel())
        {
            // libuv reads the variable once, when it first builds the ring,
            // and treats unset as off; an explicit value is the user's.
            if (getenv("UV_USE_IO_URING") is null) uv_os_setenv("UV_USE_IO_URING", "1");
            auto env = getenv("UV_USE_IO_URING");
            ioUring_ = env !is null && strtol(env, null, 10) > 0
                && uv_loop_configure(loop_, uv_loop_option.UV_LOOP_USE_IO_URING_SQPOLL) == 0;
        }
        allocateSlots();
        auxThreads_ = warmAuxPool(loop_, options_.auxThreads, options_.auxCpus,
            options_.auxPriority, inheritedAffinity_);
        version (linux) if (ioUring_) buildIoUring();
        stepTimer_ = cast(uv_timer_t*) malloc(uv_handle_size(uv_handle_type.UV_TIMER));
        if (stepTimer_ is null) throw new UvLoopException("ant_uv: timer allocation failed");
        immutable trc = uv_timer_init(loop_, stepTimer_);
        if (trc < 0) throw uvFailure("uv_timer_init", trc);
        stepTimerOpen_ = true;
        async_ = cast(uv_async_t*) malloc(uv_handle_size(uv_handle_type.UV_ASYNC));
        if (async_ is null) throw new UvLoopException("ant_uv: async allocation failed");
        immutable arc = uv_async_init(loop_, async_, &noopCallback!(uv_async_t));
        if (arc < 0) throw uvFailure("uv_async_init", arc);
        asyncOpen_ = true;
        atomicStore!(MemoryOrder.rel)(wakeGate_, 0UL);
        done = true;
    }

    // libuv builds its ring inside the first file operation that could use
    // it. Build it here, before the loop takes requests, with an fstat of no
    // descriptor: EBADF through the ring, or through the pool where the
    // kernel refused the ring. No request then pays for the polling thread
    // and the ring's mappings. Under ThreadSanitizer, a ring built later
    // could also map a descriptor number that a readFile job had just closed,
    // which reads as a race: libuv closes descriptors and creates the ring
    // with raw system calls, which TSan does not see.
    version (linux) void buildIoUring()
    {
        auto fs = cast(uv_fs_t*) calloc(1, uv_req_size(uv_req_type.UV_FS));
        if (fs is null) throw new UvLoopException("ant_uv: io_uring warm-up allocation failed");
        scope (exit) free(fs);
        // Nothing else is active yet, so the run returns after the fstat.
        if (uv_fs_fstat(loop_, fs, -1, &noopCallback!(uv_fs_t)) == 0)
            uv_run(loop_, uv_run_mode.UV_RUN_DEFAULT);
        uv_fs_req_cleanup(fs);
    }

    // libuv builds its polling ring only on 5.10.186 or later; earlier
    // kernels' polling thread could spin at full CPU.
    version (linux) static bool ioUringKernel() nothrow @nogc
    {
        import core.stdc.stdio : sscanf;
        import core.sys.posix.sys.utsname : uname, utsname;
        utsname u;
        int major, minor, patch;
        if (uname(&u) != 0 || sscanf(u.release.ptr, "%d.%d.%d", &major, &minor, &patch) < 2)
            return false;
        return major > 5 || (major == 5 && (minor > 10 || (minor == 10 && patch >= 186)));
    }

    static UvLoopException uvFailure(string call, int rc)
    {
        import std.format : format;
        auto name = uv_err_name(rc);
        return new UvLoopException(format("ant_uv: %s failed: %s", call,
            name is null ? "unknown" : name[0 .. strlen(name)].idup));
    }

    void allocateSlots()
    {
        import std.algorithm.comparison : max;
        immutable fsSize = uv_req_size(uv_req_type.UV_FS);
        immutable timerSize = uv_handle_size(uv_handle_type.UV_TIMER);
        immutable workSize = uv_req_size(uv_req_type.UV_WORK);
        immutable sendSize = uv_req_size(uv_req_type.UV_UDP_SEND);
        immutable resolveSize = uv_req_size(uv_req_type.UV_GETADDRINFO);
        immutable connectSize = uv_req_size(uv_req_type.UV_CONNECT);
        immutable writeSize = uv_req_size(uv_req_type.UV_WRITE);
        immutable shutdownSize = uv_req_size(uv_req_type.UV_SHUTDOWN);
        if (fsSize > jobFsBytes)
            throw new UvLoopException("ant_uv: this libuv's uv_fs_t is larger than a readFile job reserves");
        slotStride_ = (max(fsSize, timerSize, workSize, sendSize, resolveSize, connectSize, writeSize,
            shutdownSize) + 63) & ~cast(size_t) 63;
        slotMemory_ = allocateAligned64(slotStride_ * slotCount_);
        slots_ = cast(OpSlot*) calloc(slotCount_, OpSlot.sizeof);
        pendingCap_ = slotCount_ + options_.ringCapacity;
        pending_ = cast(PendingDelivery*) calloc(pendingCap_, PendingDelivery.sizeof);
        sockets_ = cast(Socket*) calloc(maxSockets, Socket.sizeof);
        if (abandonedJobs_ is null) abandonedJobs_ = cast(shared(uint)*) calloc(1, uint.sizeof);
        if (slotMemory_ is null || slots_ is null || pending_ is null || sockets_ is null
            || abandonedJobs_ is null)
            throw new UvLoopException("ant_uv: slot allocation failed");
        foreach (i; 0 .. slotCount_)
        {
            auto slot = &slots_[i];
            *slot = OpSlot.init;
            slot.uv = cast(ubyte*) slotMemory_ + i * slotStride_;
            slot.owner = cast(void*) this;
            slot.uvLoop = loop_;
            slot.abandonedJobs = abandonedJobs_;
            slot.index = i;
            slot.next = i + 1 < slotCount_ ? i + 1 : noSlot;
        }
        freeHead_ = 0;
    }

    void abortInitialization() nothrow
    {
        if (stepTimerOpen_) uv_close(cast(uv_handle_t*) stepTimer_, null);
        if (asyncOpen_) uv_close(cast(uv_handle_t*) async_, null);
        uv_run(loop_, uv_run_mode.UV_RUN_DEFAULT);
        uv_loop_close(loop_);
        freeLoopMemory();
    }

    void freeLoopMemory() nothrow @nogc
    {
        free(loop_);
        loop_ = null;
        free(stepTimer_);
        stepTimer_ = null;
        free(async_);
        async_ = null;
        freeAligned64(slotMemory_);
        slotMemory_ = null;
        free(slots_);
        slots_ = null;
        free(pending_);
        pending_ = null;
        free(sockets_);
        sockets_ = null;
    }

    void closeWakeGate() nothrow @nogc
    {
        atomicOp!"|="(wakeGate_, gateClosed);
        while ((atomicLoad!(MemoryOrder.acq)(wakeGate_) & ~gateClosed) != 0)
            core.atomic.pause();
    }

    void teardown() nothrow
    {
        closeWakeGate();
        controls_.close();
        RingElement e;
        while (controls_.tryPop(e)) {}
        if (loopAbandoned_)
        {
            // libuv may still write into slot memory and post to the loop:
            // leave the loop, its handles and the slots allocated.
            loopClose_ = UV_EBUSY;
            return;
        }
        closeAllSockets(this); // sockets the application left open; their windows outlive them
        uv_close(cast(uv_handle_t*) async_, null);
        uv_close(cast(uv_handle_t*) stepTimer_, null);
        uv_run(loop_, uv_run_mode.UV_RUN_DEFAULT);
        int rc = uv_loop_close(loop_);
        if (rc == UV_EBUSY)
        {
            uv_walk(loop_, &closeAnyHandle, null);
            uv_run(loop_, uv_run_mode.UV_RUN_DEFAULT);
            rc = uv_loop_close(loop_);
        }
        loopClose_ = rc;
        if (rc == 0) freeLoopMemory();
    }
}

// ---- libuv callbacks: C linkage, nothrow, @nogc ----------------------------

private UvLoop ownerOf(OpSlot* slot) nothrow @nogc
{
    return cast(UvLoop) slot.owner;
}

package extern (C) void noopCallback(First, Rest...)(First*, Rest) nothrow @nogc
{
}

package extern (C) void reqTrampoline(Req, alias handler, Args...)(Req* req, Args args)
    nothrow @nogc
{
    auto slot = cast(OpSlot*) uv_req_get_data(cast(uv_req_t*) req);
    static if (is(typeof(handler) == string))
        __traits(getMember, ownerOf(slot), handler)(slot, args);
    else
        handler(ownerOf(slot), slot, args);
}

private extern (C) void onOpTimer(uv_timer_t* timer) nothrow @nogc
{
    auto slot = cast(OpSlot*) uv_handle_get_data(cast(uv_handle_t*) timer);
    ownerOf(slot).timerDone(slot, 0);
}

private extern (C) void onOpClosed(uv_handle_t* handle) nothrow @nogc
{
    auto slot = cast(OpSlot*) uv_handle_get_data(handle);
    ownerOf(slot).releaseSlot(slot);
}

private extern (C) void closeAnyHandle(uv_handle_t* handle, void*) nothrow @nogc
{
    if (!uv_is_closing(handle)) uv_close(handle, null);
}

/++
 + libuv auxiliary threadpool warmup (affinity/priority placement) and
 + whole-file `readFile` job execution for `ant_uv`.
 +/
module ant_uv.aux_pool;

import ant_uv.binding;
import ant_uv.loop : noopCallback, OpSlot, reqTrampoline, UvLoop, UvLoopException;
import ant_uv.request : ActorAllocator, UvAuxPriority, UvBuffer, UvRequest;
import core.atomic;
import core.stdc.stdlib : calloc, free, getenv, strtol;
import core.thread : Thread;
import core.time : MonoTime, msecs, usecs;
import threadpool.topology : ProcessorId;

version (linux)
{
    import core.stdc.errno : errno;
    import core.sys.linux.sched : cpu_set_t, CPU_ISSET, CPU_SET, sched_getaffinity,
        sched_setaffinity;
    import core.sys.posix.sys.resource : getpriority, PRIO_PROCESS, setpriority;

    private extern (C) int gettid() nothrow @nogc;
    package alias InheritedAffinity = cpu_set_t;
}
else version (Windows)
{
    import core.sys.windows.windows : GetCurrentThread, GetCurrentThreadId, GetLastError,
        GetThreadPriority, SetThreadPriority, THREAD_PRIORITY_BELOW_NORMAL,
        THREAD_PRIORITY_LOWEST;
    import threadpool.sys.win_bindings : GetThreadGroupAffinity, GROUP_AFFINITY,
        SetThreadGroupAffinity;

    package alias InheritedAffinity = GROUP_AFFINITY;
}
else
{
    package struct InheritedAffinity {}
}

/// One of libuv's auxiliary threads as placed and read back by `UvLoop.create`.
struct UvAuxThread
{
    /// OS thread id (Linux tid, Windows thread id).
    ulong threadId;
    /// Its affinity, read back after placement.
    const(ProcessorId)[] cpus;
    /// Its nice value (Linux) or thread priority (Windows), read back.
    int priority;
    /// The requested affinity was applied.
    bool placed;
    /// OS error of the placement calls; 0 when none failed.
    int error;
}

// A readFile job's handoff with the loop thread, in `OpSlot.phase`. The job
// moves `running` to `done` at its end; `abandonOutstanding` moves `running`
// to `abandoned`. Whoever moves it owns the block from then on.
package enum JobPhase : uint { running, done, abandoned }

// A readFile job's uv_fs_t lives on the auxiliary thread's stack.
package enum size_t jobFsBytes = 1024;
package enum size_t readChunk = size_t(1) << 30; // a Windows uv_buf_t length is 32-bit

package __gshared uint gAuxPoolSize; // set by the first warm-up in the process

// One placement record per auxiliary thread, written by that thread.
package struct AuxRecord
{
    ulong threadId;
    int priority;
    int error;
    bool placed;
    version (linux) cpu_set_t mask;
    else version (Windows) GROUP_AFFINITY affinity;
}

package struct AuxWarmup
{
    shared uint arrived;
    uint expected;
    long deadlineTicks;
    bool applyAffinity;
    UvAuxPriority priority;
    version (linux) cpu_set_t mask;
    else version (Windows) GROUP_AFFINITY affinity;
    AuxRecord* records;
}

// ---- auxiliary pool placement and warmup -----------------------------------

package void validateAuxCpus(const(ProcessorId)[] auxCpus)
{
    version (Windows)
    {
        foreach (id; auxCpus)
            if (id.group != auxCpus[0].group || id.lp >= 64)
                throw new UvLoopException("ant_uv: auxCpus must lie in one processor group");
    }
    else version (linux)
    {
        import std.format : format;
        foreach (id; auxCpus)
            if (id.group != 0 || id.lp >= cpu_set_t.sizeof * 8)
                throw new UvLoopException(format("ant_uv: auxCpus entry %s:%s is not a Linux CPU",
                    id.group, id.lp));
    }
}

package void captureInheritedAffinity(ref InheritedAffinity target) nothrow @nogc
{
    version (linux)
        sched_getaffinity(0, cpu_set_t.sizeof, &target);
    else version (Windows)
        GetThreadGroupAffinity(GetCurrentThread(), &target);
}

package UvAuxThread[] warmAuxPool(uv_loop_t* uvLoop, uint auxThreads,
    const(ProcessorId)[] auxCpus, UvAuxPriority auxPriority,
    ref const InheritedAffinity inherited)
{
    uint expected = gAuxPoolSize;
    if (expected == 0)
    {
        expected = auxThreads;
        if (expected == 0)
        {
            auto env = getenv("UV_THREADPOOL_SIZE");
            expected = env is null ? 4 : cast(uint) strtol(env, null, 10);
        }
        if (expected == 0) expected = 1;
        if (expected > 1024) expected = 1024;
    }
    auto warm = cast(AuxWarmup*) calloc(1, AuxWarmup.sizeof);
    auto records = cast(AuxRecord*) calloc(expected, AuxRecord.sizeof);
    auto works = cast(ubyte*) calloc(expected, uv_req_size(uv_req_type.UV_WORK));
    scope (exit)
    {
        free(warm);
        free(records);
        free(works);
    }
    if (warm is null || records is null || works is null)
        throw new UvLoopException("ant_uv: auxiliary warm-up allocation failed");
    warm.expected = expected;
    warm.records = records;
    warm.priority = auxPriority;
    warm.deadlineTicks = MonoTime.currTime.ticks + UvLoop.toTicks(250.msecs);
    warm.applyAffinity = true;
    version (linux)
    {
        if (auxCpus.length != 0)
            foreach (id; auxCpus)
                CPU_SET(id.lp, &warm.mask);
        else
            warm.mask = inherited;
    }
    else version (Windows)
    {
        if (auxCpus.length != 0)
        {
            warm.affinity.Group = auxCpus[0].group;
            foreach (id; auxCpus)
                warm.affinity.Mask |= cast(typeof(warm.affinity.Mask)) 1 << id.lp;
        }
        else
            warm.affinity = inherited;
    }
    else
        warm.applyAffinity = false;
    immutable workSize = uv_req_size(uv_req_type.UV_WORK);
    uint queued;
    foreach (i; 0 .. expected)
    {
        auto work = cast(uv_work_t*)(works + i * workSize);
        uv_req_set_data(cast(uv_req_t*) work, warm);
        if (uv_queue_work(uvLoop, work, &auxWarmupWork, &noopCallback!(uv_work_t, int)) == 0)
            ++queued;
    }
    // Only these requests are active: the loop returns when all are done.
    uv_run(uvLoop, uv_run_mode.UV_RUN_DEFAULT);
    immutable arrived = atomicLoad!(MemoryOrder.acq)(warm.arrived);
    UvAuxThread[] result;
    foreach (i; 0 .. (arrived < expected ? arrived : expected))
    {
        auto r = &records[i];
        bool duplicate;
        foreach (ref t; result)
            if (t.threadId == r.threadId) duplicate = true;
        if (duplicate) continue;
        UvAuxThread t;
        t.threadId = r.threadId;
        t.priority = r.priority;
        t.placed = r.placed;
        t.error = r.error;
        version (linux)
        {
            ProcessorId[] cpus;
            foreach (cpu; 0 .. cpu_set_t.sizeof * 8)
                if (CPU_ISSET(cpu, &r.mask)) cpus ~= ProcessorId(0, cast(ushort) cpu);
            t.cpus = cpus;
        }
        else version (Windows)
        {
            ProcessorId[] cpus;
            foreach (lp; 0 .. 64)
                if ((r.affinity.Mask >> lp) & 1) cpus ~= ProcessorId(r.affinity.Group, cast(ushort) lp);
            t.cpus = cpus;
        }
        result ~= t;
    }
    if (gAuxPoolSize == 0) gAuxPoolSize = cast(uint) result.length;
    if (queued != expected)
        throw new UvLoopException("ant_uv: queueing the auxiliary warm-up failed");
    return result;
}

package string formatCpus(const(ProcessorId)[] ids)
{
    import std.algorithm.sorting : sort;
    import threadpool.topology : formatCpuList;
    auto sorted = ids.dup;
    sort(sorted);
    return formatCpuList(sorted);
}

// Runs on one of libuv's auxiliary threads: no druntime registration, so
// only atomics and OS calls. Every thread places and records itself, then
// holds until all expected threads arrived (or the deadline), so each work
// item lands on a distinct thread.
private extern (C) void auxWarmupWork(uv_work_t* work) nothrow @nogc
{
    auto warm = cast(AuxWarmup*) uv_req_get_data(cast(uv_req_t*) work);
    immutable index = atomicFetchAdd!(MemoryOrder.acq_rel)(warm.arrived, 1u);
    if (index < warm.expected)
        placeAuxThread(warm, &warm.records[index]);
    while (atomicLoad!(MemoryOrder.acq)(warm.arrived) < warm.expected
        && MonoTime.currTime.ticks < warm.deadlineTicks)
        Thread.sleep(20.usecs);
}

private void placeAuxThread(AuxWarmup* warm, AuxRecord* record) nothrow @nogc
{
    version (linux)
    {
        immutable tid = gettid();
        record.threadId = cast(ulong) tid;
        if (warm.applyAffinity)
        {
            if (sched_setaffinity(0, cpu_set_t.sizeof, &warm.mask) == 0)
                record.placed = true;
            else
                record.error = errno;
        }
        if (warm.priority != UvAuxPriority.unchanged)
        {
            errno = 0;
            immutable current = getpriority(PRIO_PROCESS, cast(uint) tid);
            int target = warm.priority == UvAuxPriority.lowest ? 19 : current + 5;
            if (target > 19) target = 19;
            if (setpriority(PRIO_PROCESS, cast(uint) tid, target) != 0 && record.error == 0)
                record.error = errno;
        }
        sched_getaffinity(0, cpu_set_t.sizeof, &record.mask);
        errno = 0;
        record.priority = getpriority(PRIO_PROCESS, cast(uint) tid);
    }
    else version (Windows)
    {
        auto self = GetCurrentThread();
        record.threadId = GetCurrentThreadId();
        if (warm.applyAffinity)
        {
            if (SetThreadGroupAffinity(self, &warm.affinity, null))
                record.placed = true;
            else
                record.error = cast(int) GetLastError();
        }
        if (warm.priority != UvAuxPriority.unchanged)
        {
            immutable target = warm.priority == UvAuxPriority.lowest
                ? THREAD_PRIORITY_LOWEST : THREAD_PRIORITY_BELOW_NORMAL;
            if (!SetThreadPriority(self, target) && record.error == 0)
                record.error = cast(int) GetLastError();
        }
        GetThreadGroupAffinity(self, &record.affinity);
        record.priority = GetThreadPriority(self);
    }
}

// ---- whole-file readFile jobs ----------------------------------------------

// A readFile: copy what the job reads into the slot and queue it.
package int startReadJob(UvLoop loop, OpSlot* slot, UvRequest* request) nothrow @nogc
{
    slot.path = request.path;
    if (request.buffer !is null)
    {
        slot.buffer = request.buffer;
        slot.capacity = request.length;
    }
    else
    {
        slot.allocator = request.allocator.valid ? request.allocator
            : loop.options_.allocator.valid ? loop.options_.allocator : ActorAllocator.cRuntime();
        slot.alignment = request.alignment;
    }
    // The job may run before uv_queue_work returns: name the slot first.
    uv_req_set_data(cast(uv_req_t*) slot.uv, slot);
    return uv_queue_work(loop.loop_, cast(uv_work_t*) slot.uv, &onReadJob,
        &reqTrampoline!(uv_work_t, readJobDone, int));
}

// Runs on one of libuv's auxiliary threads.
private extern (C) void onReadJob(uv_work_t* work) nothrow @nogc
{
    runReadJob(cast(OpSlot*) uv_req_get_data(cast(uv_req_t*) work));
}

// A readFile on one of libuv's auxiliary threads, which druntime does
// not know: only libuv's synchronous calls (they store the loop and never
// touch it), the allocator, and atomics. The read, then the handoff.
package void runReadJob(OpSlot* slot) nothrow @nogc
{
    readJobSteps(slot);
    // A job that ends first is the loop thread's: its after-work callback
    // hands the block over or frees it. A job that close abandoned has no
    // callback coming: it frees the block itself and counts itself out,
    // so the allocator's owner can learn when the job is over.
    if (cas(&slot.phase, cast(uint) JobPhase.running, cast(uint) JobPhase.done)) return;
    if (slot.allocated)
    {
        slot.allocator.deallocate(slot.allocator.context, slot.buffer, slot.capacity,
            slot.alignment);
        slot.allocated = false;
    }
    atomicFetchSub!(MemoryOrder.acq_rel)(*slot.abandonedJobs, 1u);
}

private void readJobSteps(OpSlot* slot) nothrow @nogc
{
    align(16) ubyte[jobFsBytes] storage = void;
    auto fs = cast(uv_fs_t*) storage.ptr;
    auto loop = slot.uvLoop;
    bool stopped() { return atomicLoad!(MemoryOrder.acq)(slot.stop); }
    void closeFile(long status)
    {
        slot.status = status;
        uv_fs_close(loop, fs, slot.file, null);
        uv_fs_req_cleanup(fs);
        slot.file = -1;
    }

    // A cancel can land before the job runs, so `path` is read only once
    // the job knows it was not cancelled.
    if (stopped())
    {
        slot.status = UV_ECANCELED;
        return;
    }
    immutable fd = uv_fs_open(loop, fs, slot.path, UV_FS_O_RDONLY, 0, null);
    uv_fs_req_cleanup(fs);
    if (fd < 0)
    {
        slot.status = fd;
        return;
    }
    slot.file = fd;
    if (stopped()) return closeFile(UV_ECANCELED);
    immutable rc = uv_fs_fstat(loop, fs, slot.file, null);
    immutable st = *uv_fs_get_statbuf(fs);
    uv_fs_req_cleanup(fs);
    if (rc < 0) return closeFile(rc);
    // A directory opens on both platforms, then reports a size Linux
    // would fail to read and Windows reports as 0: refuse it here,
    // before anything is allocated or read, with size 0 everywhere.
    if ((st.st_mode & UV_S_IFMT) == UV_S_IFDIR) return closeFile(UV_EISDIR);
    slot.fileSize = st.st_size;
    // The fstat may have waited past a cancel: do not allocate for it.
    if (stopped()) return closeFile(UV_ECANCELED);
    if (slot.buffer is null && st.st_size != 0) // an empty file allocates nothing
    {
        if (st.st_size > size_t.max) return closeFile(UV_ENOMEM);
        auto p = cast(ubyte*) slot.allocator.allocate(slot.allocator.context,
            cast(size_t) st.st_size, slot.alignment);
        if (p is null) return closeFile(UV_ENOMEM);
        slot.buffer = p;
        slot.capacity = cast(size_t) st.st_size;
        slot.allocated = true;
    }
    while (slot.filled < slot.capacity)
    {
        if (stopped()) return closeFile(UV_ECANCELED);
        auto remaining = slot.capacity - cast(size_t) slot.filled;
        if (remaining > readChunk) remaining = readChunk;
        auto buf = UvLoop.makeBuf(slot.buffer + cast(size_t) slot.filled, remaining);
        immutable n = uv_fs_read(loop, fs, slot.file, &buf, 1, cast(long) slot.filled, null);
        uv_fs_req_cleanup(fs);
        if (n < 0) return closeFile(n);
        if (n == 0) break;
        slot.filled += n;
    }
    closeFile(cast(long) slot.filled);
}

// libuv's after-work callback for a readFile job, on the loop thread.
// UV_ECANCELED means the job never ran: nothing is open or allocated.
package void readJobDone(UvLoop loop, OpSlot* slot, int status) nothrow @nogc
{
    finishReadFile(loop, slot, status == UV_ECANCELED ? UV_ECANCELED : slot.status);
}

// A readFile's publication, on the loop thread: hand the block over, or
// free it when the read failed after allocating.
package void finishReadFile(UvLoop loop, OpSlot* slot, long status) nothrow @nogc
{
    auto request = slot.request;
    immutable size = slot.fileSize;
    if (status >= 0 && slot.allocated && request !is null)
    {
        request.buffer = slot.buffer;
        request.length = cast(size_t) slot.filled;
        request.owned_ = UvBuffer(slot.buffer, cast(size_t) slot.filled, slot.capacity,
            slot.alignment, slot.allocator);
    }
    else if (slot.allocated)
        slot.allocator.deallocate(slot.allocator.context, slot.buffer, slot.capacity,
            slot.alignment);
    slot.allocated = false;
    slot.request = null;
    loop.releaseSlot(slot);
    if (request !is null) loop.publish(request, status, size);
}

// True when the job's callback ran and released the slot; false when the
// job is still running and is now abandoned.
package bool collectReadJob(UvLoop loop, OpSlot* slot) nothrow @nogc
{
    if (!slot.queueCancelled)
    {
        // Count before the move: a job that finds itself abandoned
        // subtracts, and must never see zero.
        atomicFetchAdd!(MemoryOrder.acq_rel)(*loop.abandonedJobs_, 1u);
        if (cas(&slot.phase, cast(uint) JobPhase.running, cast(uint) JobPhase.abandoned))
            return false;
        atomicFetchSub!(MemoryOrder.acq_rel)(*loop.abandonedJobs_, 1u);
    }
    // The job returned, or never ran: libuv posts its callback within
    // microseconds of that. Run the loop until the callback has run.
    while (slot.inUse)
    {
        uv_run(loop.loop_, uv_run_mode.UV_RUN_NOWAIT);
        if (slot.inUse) core.atomic.pause();
    }
    return true;
}

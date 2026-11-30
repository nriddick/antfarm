module loop_test;

import ant_uv;
import ant_uv.binding;
import antfarm.ring;
import core.atomic;
import core.stdc.config : c_long;
import core.stdc.errno : errno;
import core.stdc.stdio : printf;
import core.thread : Thread;
import core.time;
import std.conv : to;
import std.string : toStringz;
import threadpool.topology : ProcessorId;
import uv_common;

version (linux)
{
    import core.sys.posix.sys.resource : getpriority, PRIO_PROCESS;
}
else version (Windows)
{
    import core.sys.windows.windows : THREAD_PRIORITY_BELOW_NORMAL;
}

extern (C) size_t antuv_c_sizeof_buf();
extern (C) size_t antuv_c_offsetof_buf_base();
extern (C) size_t antuv_c_offsetof_buf_len();
extern (C) size_t antuv_c_sizeof_buf_len();
extern (C) size_t antuv_c_offsetof_stat_size();
extern (C) size_t antuv_c_sizeof_stat();
extern (C) c_long antuv_c_constant(int which); // C long: 32-bit on Windows

void layout()
{
    check(antuv_c_sizeof_buf() == uv_buf_t.sizeof, "uv_buf_t size");
    check(antuv_c_offsetof_buf_base() == uv_buf_t.base.offsetof, "uv_buf_t.base offset");
    check(antuv_c_offsetof_buf_len() == uv_buf_t.len.offsetof, "uv_buf_t.len offset");
    check(antuv_c_sizeof_buf_len() == uv_buf_t.len.sizeof, "uv_buf_t.len width");
    check(antuv_c_offsetof_stat_size() == uv_stat_t.st_size.offsetof, "uv_stat_t.st_size offset");
    check(antuv_c_sizeof_stat() == uv_stat_t.sizeof, "uv_stat_t size");
    immutable long[] expected = [
        uv_handle_type.UV_ASYNC, uv_handle_type.UV_TIMER, uv_req_type.UV_FS, uv_req_type.UV_WORK,
        uv_run_mode.UV_RUN_DEFAULT, uv_run_mode.UV_RUN_ONCE, uv_run_mode.UV_RUN_NOWAIT,
        UV_ECANCELED, UV_ENOMEM, UV_EINVAL, UV_EBUSY, UV_EBADF, UV_EOF,
        UV_FS_O_RDONLY, UV_FS_O_WRONLY, UV_FS_O_RDWR, UV_FS_O_APPEND, UV_FS_O_CREAT,
        UV_FS_O_TRUNC, UV_FS_O_EXCL];
    foreach (i, value; expected)
        check(antuv_c_constant(cast(int) i) == value, "constant " ~ i.to!string ~ " differs from uv.h");
    check(antuv_c_constant(21) == uv_handle_type.UV_CHECK, "UV_CHECK");
    check(antuv_c_constant(22) == uv_handle_type.UV_SIGNAL, "UV_SIGNAL");
    check(antuv_c_constant(23) == uv_req_type.UV_RANDOM, "UV_RANDOM");
    check(antuv_c_constant(24) == UV_EISDIR, "UV_EISDIR");
    check(antuv_c_constant(25) == UV_S_IFMT && antuv_c_constant(26) == UV_S_IFDIR,
        "st_mode's S_IFMT and S_IFDIR");
    immutable sqpoll = antuv_c_constant(27); // -1: a uv.h older than 1.49
    check(sqpoll == -1 || sqpoll == uv_loop_option.UV_LOOP_USE_IO_URING_SQPOLL,
        "UV_LOOP_USE_IO_URING_SQPOLL");
    immutable long[] udpExpected = [UV_EAGAIN, UV_ENOBUFS, UV_EADDRINUSE, UV_EMFILE,
        uv_handle_type.UV_UDP, uv_req_type.UV_UDP_SEND, uv_req_type.UV_GETADDRINFO,
        UV_UDP_IPV6ONLY, UV_UDP_PARTIAL, UV_UDP_REUSEADDR, uv_membership.UV_JOIN_GROUP,
        sockaddr_in.sizeof, sockaddr_in6.sizeof, sockaddr_in6.sin6_addr.offsetof,
        sockaddr_in6.sin6_scope_id.offsetof, addrinfo.ai_addr.offsetof, addrinfo.ai_next.offsetof,
        AF_INET, AF_INET6];
    foreach (i, value; udpExpected)
        check(antuv_c_constant(cast(int)(28 + i)) == value,
            "UDP constant " ~ (28 + i).to!string ~ " differs from the C headers");
    immutable long[] tcpExpected = [uv_handle_type.UV_TCP, uv_handle_type.UV_STREAM,
        uv_req_type.UV_CONNECT, uv_req_type.UV_WRITE, uv_req_type.UV_SHUTDOWN, UV_ECONNREFUSED,
        UV_ECONNRESET, UV_ENOTCONN, UV_EPIPE, UV_ECONNABORTED, cast(long) UV_TCP_IPV6ONLY];
    foreach (i, value; tcpExpected)
        check(antuv_c_constant(cast(int)(47 + i)) == value,
            "TCP constant " ~ (47 + i).to!string ~ " differs from the C headers");
    check(antuv_c_constant(20) >= UV_MINIMUM_VERSION && uv_version() >= UV_MINIMUM_VERSION,
        "libuv older than 1.19");
    printf("  uv.h %#lx, library %#x\n", antuv_c_constant(20), uv_version());
    pass("binding layout and constants match uv.h");
}

// First loop in the process: it creates libuv's auxiliary pool, so the
// pool size, CPUs and priority set here are exact.
void lifecycleAndPlacement(ProcessorId[] cpus)
{
    UvLoopOptions o = testOptions();
    immutable pin = cpus.length >= 2;
    if (pin) o.cpu = cpus[1];
    o.auxThreads = 3;
    o.auxCpus = [cpus[$ - 1]];
    o.auxPriority = UvAuxPriority.belowNormal;
    ProcessorId[] loopCpus;
    shared bool started, stopped;
    o.start = () {
        loopCpus = threadCpus();
        check(UvLoop.current !is null && UvLoop.current.onLoopThread, "current loop on its thread");
        atomicStore(started, true);
    };
    o.stop = () { atomicStore(stopped, true); };
    // Linux raises the threads' nice value by five; Windows sets
    // THREAD_PRIORITY_BELOW_NORMAL.
    version (linux)
    {
        errno = 0;
        immutable baseNice = getpriority(PRIO_PROCESS, 0);
        immutable wantPriority = baseNice + 5 > 19 ? 19 : baseNice + 5;
    }
    else version (Windows)
        immutable wantPriority = THREAD_PRIORITY_BELOW_NORMAL;
    auto loop = UvLoop.create(o);
    check(UvLoop.current is null && !loop.onLoopThread, "current is null off the loop thread");
    version (linux)
        check(loop.ioUring == gIoUring, gIoUring ? "io_uring requested but not configured "
            ~ "(needs libuv 1.49 and Linux 5.10.186)" : "io_uring configured unasked");
    else
        check(!loop.ioUring, "io_uring outside Linux");
    check(waitUntil(() => atomicLoad(started)), "start hook did not run");
    auto summary = loop.summary();
    printf("  %.*s\n", cast(int) summary.length, summary.ptr);
    auto aux = loop.auxThreads;
    check(aux.length == 3, "three auxiliary threads");
    foreach (ref t; aux)
    {
        check(t.placed && t.error == 0, "auxiliary placement failed");
        check(t.cpus == [cpus[$ - 1]], "auxiliary thread not on the requested CPU");
        check(t.priority == wantPriority, "auxiliary priority not lowered");
    }
    check(loop.isOpen && !loop.failed, "loop not open");
    auto report = loop.close();
    check(report.completed == 0 && report.loopClose == 0 && report.failure is null, "close report");
    check(atomicLoad(stopped) && !loop.isOpen, "stop hook did not run");
    if (pin) check(loopCpus == [cpus[1]], "loop thread not pinned");
    auto again = loop.close();
    check(again.loopClose == 0, "second close");
    pass("lifecycle, loop pin, auxiliary pool size, CPUs and priority");
}

// With UvLoopOptions.ioUring, create builds libuv's ring before the loop
// takes requests, so the kernel's polling thread runs before the first
// request. Left to itself, libuv builds the ring inside that request.
version (linux) void ioUringRingAtCreate()
{
    // An earlier loop's polling thread exits shortly after its close.
    check(waitUntil(() => pollingThreads() == 0), "an earlier ring's polling thread lingers");
    auto loop = UvLoop.create(testOptions());
    check(loop.ioUring, "io_uring not configured");
    // The thread takes its name when it first runs: allow it a moment.
    if (waitUntil(() => pollingThreads() != 0, 1.seconds))
    {
        check(loop.close().loopClose == 0, "ring close report");
        pass("create builds the io_uring ring before the first request");
        return;
    }
    // No polling thread yet: a request tells a refused ring, where libuv
    // uses the pool, from one that nothing has built.
    auto r = UvRequest.stat("/");
    check(readNow(loop, &r) && r.succeeded, "stat through the loop");
    check(!waitUntil(() => pollingThreads() != 0, 200.msecs),
        "the first request built the ring, not create");
    check(loop.close().loopClose == 0, "ring close report");
    printf("SKIP io_uring ring at create: the kernel refused the ring\n");
}

void delegate() nopProducer(UvLoop loop, UvRequest[] mine)
{
    return () {
        foreach (ref r; mine)
            for (;;)
            {
                immutable s = loop.submit(&r);
                if (s == UvSubmit.accepted) break;
                check(s == UvSubmit.full, "nop submit refused");
                Thread.yield();
            }
    };
}

// Nops from four threads through a small completion ring: every request is
// delivered once, after its publication, in its producer's order.
void nopOrdering()
{
    enum producers = 4, perProducer = 5000;
    auto completions = Ring.create(64);
    auto loop = UvLoop.create(testOptions());
    auto records = new UvRequest[](producers * perProducer);
    foreach (i, ref r; records)
    {
        r.op = UvOp.nop;
        r.user = i;
        r.completions = completions;
    }
    Thread[producers] threads;
    foreach (p; 0 .. producers)
        threads[p] = spawn(nopProducer(loop, records[p * perProducer .. (p + 1) * perProducer]));
    auto seen = new ubyte[](records.length);
    size_t[producers] next;
    size_t received;
    RingElement e;
    immutable deadline = MonoTime.currTime + 20.seconds;
    while (received < records.length)
    {
        if (!completions.tryPop(e))
        {
            check(MonoTime.currTime < deadline, "nop completions stalled");
            Thread.yield();
            continue;
        }
        immutable index = cast(size_t) e.tag;
        check(index < records.length && e.pointer == cast(ulong) &records[index], "element names its request");
        check(seen[index] == 0, "duplicate completion");
        seen[index] = 1;
        immutable p = index / perProducer;
        check(index == p * perProducer + next[p], "producer order broken");
        ++next[p];
        check(e.payload[0] == 0 && e.payload[3] == UvRequestState.done && records[index].done,
            "delivered before publication");
        ++received;
    }
    foreach (t; threads) t.join();
    immutable deferred = loop.deferredDeliveries;
    auto report = loop.close();
    check(report.completed == records.length && report.undelivered == 0, "nop close report");
    completions.destroy();
    printf("  %zu nops, %llu deliveries waited for room\n", received, deferred);
    pass("nop completion order and ring delivery");
}

struct TimerState
{
    MonoTime[] submitted;
    shared(long)[] elapsed;
    shared int count;
}

void onTimerDone(UvRequest* r, void* context) nothrow @nogc
{
    auto state = cast(TimerState*) context;
    immutable i = cast(size_t) r.user;
    atomicStore(state.elapsed[i], (MonoTime.currTime - state.submitted[i]).total!"hnsecs");
    atomicOp!"+="(state.count, 1);
}

void timers()
{
    enum n = 40;
    auto loop = UvLoop.create(testOptions());
    auto state = new TimerState;
    state.submitted = new MonoTime[n];
    state.elapsed = new shared(long)[n];
    auto records = new UvRequest[n];
    foreach (i, ref r; records)
    {
        r.op = UvOp.timer;
        r.timeoutMs = 1 + (i * 7) % 40;
        r.user = i;
        r.callback = &onTimerDone;
        r.context = state;
        state.submitted[i] = MonoTime.currTime;
        check(loop.submit(&r) == UvSubmit.accepted, "timer submit");
    }
    check(waitUntil(() => atomicLoad(state.count) == n), "timers did not fire");
    // libuv's loop time is whole milliseconds, and on Linux it reads
    // CLOCK_MONOTONIC_COARSE when that ticks every millisecond or faster.
    // Measured from a precise time taken at submit, a timer can therefore
    // fire up to a tick plus a millisecond early (1.39 ms in libuv alone on
    // a 1000 Hz kernel), so the bound is 2 ms.
    foreach (i, ref r; records)
    {
        check(r.done && r.result == 0, "timer result");
        check(atomicLoad(state.elapsed[i]) >= (cast(long) r.timeoutMs - 2) * 10_000, "timer fired early");
    }
    loop.close();
    pass("timers fire after their timeout");
}

void completionRetention()
{
    auto ring = Ring.create(2);
    auto loop = UvLoop.create(testOptions());
    auto records = new UvRequest[100];
    foreach (i, ref r; records)
    {
        r.op = UvOp.nop;
        r.user = i;
        r.completions = ring;
        check(loop.submit(&r) == UvSubmit.accepted, "nop submit");
    }
    check(waitUntil(() => loop.completed == records.length), "nops not published");
    Thread.sleep(5.msecs);
    check(loop.deferredDeliveries >= records.length - 2, "deliveries were not retained");
    size_t received;
    RingElement e;
    immutable deadline = MonoTime.currTime + 10.seconds;
    while (received < records.length)
    {
        if (!ring.tryPop(e))
        {
            check(MonoTime.currTime < deadline, "retained deliveries stalled");
            Thread.sleep(100.usecs);
            continue;
        }
        check(e.tag == received, "retained deliveries out of order");
        ++received;
    }
    auto report = loop.close();
    check(report.undelivered == 0, "a retained delivery was dropped");
    ring.destroy();
    pass("a full completion ring holds deliveries until it has room");
}

void delegate() timerProducer(UvLoop loop, UvRequest[] mine)
{
    return () {
        foreach (ref r; mine)
        {
            r.op = UvOp.timer;
            r.timeoutMs = 1;
            while (loop.submit(&r) != UvSubmit.accepted) Thread.yield();
        }
    };
}

void creditFlood()
{
    enum producers = 4, perProducer = 250;
    UvLoopOptions o = testOptions();
    o.credits = 8;
    o.ringCapacity = 32;
    auto loop = UvLoop.create(o);
    auto records = new UvRequest[producers * perProducer];
    Thread[producers] threads;
    foreach (p; 0 .. producers)
        threads[p] = spawn(timerProducer(loop, records[p * perProducer .. (p + 1) * perProducer]));
    foreach (t; threads) t.join();
    check(waitUntil(() => allFinished(records), 30.seconds), "flood did not finish");
    foreach (ref r; records) check(r.done && r.result == 0, "flood timer result");
    check(loop.maxInFlight <= 8 && loop.maxInFlight >= 2, "credit limit not respected");
    printf("  most in flight %llu of 8 credits\n", loop.maxInFlight);
    loop.close();
    pass("credits bound operations in libuv under a flood");
}

void fullRingAndValidation()
{
    UvLoopOptions o = testOptions();
    o.ringCapacity = 4;
    o.credits = 1;
    o.closeGrace = 10.msecs;
    auto loop = UvLoop.create(o);
    auto records = new UvRequest[6];
    foreach (ref r; records)
    {
        r.op = UvOp.timer;
        r.timeoutMs = 10_000;
    }
    check(loop.submit(&records[0]) == UvSubmit.accepted, "first timer");
    check(waitUntil(() => loop.maxInFlight == 1), "first timer not started");
    foreach (i; 1 .. 5)
        check(loop.submit(&records[i]) == UvSubmit.accepted, "ring slot");
    check(loop.submit(&records[5]) == UvSubmit.full && records[5].state == UvRequestState.idle,
        "full ring did not refuse");
    check(loop.submit(&records[1]) == UvSubmit.invalid, "double submit accepted");
    auto ring = Ring.create(2);
    UvRequest bad;
    bad.op = UvOp.open;
    check(loop.submit(&bad) == UvSubmit.invalid, "open without a path");
    bad.op = UvOp.read;
    check(loop.submit(&bad) == UvSubmit.invalid, "read without a file");
    bad.op = UvOp.nop;
    bad.callback = &noopCallback;
    bad.completions = ring;
    check(loop.submit(&bad) == UvSubmit.invalid, "callback and completion ring together");
    check(loop.submit(null) == UvSubmit.invalid, "null request");
    auto report = loop.close();
    check(report.cancelled == 5, "close did not cancel the queued timers");
    foreach (i; 0 .. 5)
        check(records[i].done && records[i].result == UV_ECANCELED, "queued timer not cancelled");
    check(records[5].state == UvRequestState.idle, "refused request touched");
    check(loop.submit(&records[5]) == UvSubmit.closed, "submit after close");
    ring.destroy();
    pass("a full ring refuses and keeps the request; malformed requests are invalid");
}

void cancellation(string path)
{
    UvLoopOptions o = testOptions();
    o.credits = 2;
    o.ringCapacity = 64;
    auto loop = UvLoop.create(o);
    // Two timers take the credits; twenty wait in the ring behind them.
    auto timers = new UvRequest[22];
    foreach (ref r; timers)
    {
        r.op = UvOp.timer;
        r.timeoutMs = 10_000;
        check(loop.submit(&r) == UvSubmit.accepted, "timer submit");
    }
    check(waitUntil(() => loop.maxInFlight == 2), "timers not started");
    immutable started = MonoTime.currTime;
    foreach (ref r; timers) check(loop.cancel(&r), "cancel refused");
    check(waitUntil(() => allFinished(timers)), "cancelled timers not published");
    check(MonoTime.currTime - started < 2.seconds, "cancellation waited for the timers");
    foreach (ref r; timers) check(r.done && r.result == UV_ECANCELED, "timer not cancelled");
    auto timerReport = loop.close();
    check(timerReport.cancelled == 22, "timer cancel count");
    // File work cancelled right after submission, on a ring that holds the
    // whole batch behind two credits: whatever libuv had not started is
    // cancelled, the rest completes, and every request publishes.
    o.ringCapacity = 256;
    loop = UvLoop.create(o);
    auto stats = new UvRequest[200];
    auto cpath = path.toStringz;
    foreach (ref r; stats)
    {
        r.op = UvOp.stat;
        r.path = cpath;
        check(loop.submit(&r) == UvSubmit.accepted, "stat submit");
    }
    foreach (ref r; stats) check(loop.cancel(&r), "stat cancel refused");
    check(waitUntil(() => allFinished(stats)), "cancelled stats not published");
    size_t cancelled, completed;
    foreach (ref r; stats)
    {
        check(r.done, "stat not done");
        if (r.result == UV_ECANCELED) ++cancelled;
        else
        {
            check(r.result == 0 && r.size == 4096, "stat result");
            ++completed;
        }
    }
    check(cancelled > 0, "no stat was cancelled");
    auto report = loop.close();
    check(report.cancelled == cancelled, "cancel count");
    printf("  stats: %zu cancelled, %zu completed\n", cancelled, completed);
    pass("cancellation before and during libuv work");
}

void closeInFlight()
{
    UvLoopOptions o = testOptions();
    o.closeGrace = 20.msecs;
    auto loop = UvLoop.create(o);
    auto records = new UvRequest[10];
    foreach (ref r; records)
    {
        r.op = UvOp.timer;
        r.timeoutMs = 10_000;
        check(loop.submit(&r) == UvSubmit.accepted, "timer submit");
    }
    check(waitUntil(() => loop.maxInFlight == 10), "timers not started");
    immutable started = MonoTime.currTime;
    auto report = loop.close();
    check(MonoTime.currTime - started < 2.seconds, "close waited for the timers");
    check(report.cancelled == 10 && report.abandoned == 0 && report.loopClose == 0, "close report");
    foreach (ref r; records) check(r.done && r.result == UV_ECANCELED, "timer not cancelled by close");
    pass("close cancels work in flight after its grace period");
}

void stepFailure()
{
    UvLoopOptions o = testOptions();
    shared int calls;
    o.step = () {
        if (atomicOp!"+="(calls, 1) == 2) throw new Exception("step failure probe");
        return UvStepResult.init;
    };
    auto loop = UvLoop.create(o);
    auto records = new UvRequest[3];
    foreach (ref r; records)
    {
        r.op = UvOp.timer;
        r.timeoutMs = 10_000;
        immutable s = loop.submit(&r);
        check(s == UvSubmit.accepted || s == UvSubmit.closed, "submit during failure");
        if (s == UvSubmit.closed) r.result = UV_ECANCELED; // refused: count it as cancelled
    }
    check(waitUntil(() => loop.failed), "step failure not recorded");
    check(waitUntil(() {
        foreach (ref r; records)
            if (r.state == UvRequestState.queued) return false;
        return true;
    }), "requests not settled after the failure");
    bool threw;
    try
        loop.close();
    catch (UvLoopException e)
    {
        threw = true;
        check(e.report.failure !is null && e.report.failure.msg == "step failure probe",
            "failure not reported");
        check(e.report.loopClose == 0, "failed loop not closed");
    }
    check(threw, "close did not throw after a failure");
    foreach (ref r; records)
        check(r.result == UV_ECANCELED, "request not cancelled by the failure");
    pass("a throwing step hook fails the loop, cancels its work and surfaces at close");
}

void runLoopTests(ProcessorId[] cpus, string statPath)
{
    layout();
    lifecycleAndPlacement(cpus);
    version (linux) if (gIoUring) ioUringRingAtCreate();
    nopOrdering();
    timers();
    completionRetention();
    creditFlood();
    fullRingAndValidation();
    cancellation(statPath);
    closeInFlight();
    stepFailure();
}

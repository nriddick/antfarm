/++
 + ant_uv test suite driver.
 +
 + Runs the layout, loop, files/fibers, network (UDP/TCP/@safe), and
 + abandonment suites, optionally filtered by one or more CLI group names:
 +   loop | files | net | abandon | all
 +
 + With ANTUV_TEST_IO_URING=1 every loop uses io_uring, and create must have
 + built the ring. Built with `AntfarmMimallocV3` and the real mimalloc
 + library, it also reads into mimalloc v3; with `AntfarmMimallocSecure` and
 + the secure archive, receive windows, outboxes, socket handles and libuv's
 + allocations are in the secure instance. Linux and Windows.
 +/
module uv_test;

// Under ThreadSanitizer the collector never runs. druntime stops the world
// with a signal, and TSan holds an asynchronous signal until its thread next
// calls an interceptor or an instrumented atomic. A thread spinning on the
// GC's own lock (uninstrumented, and it only pauses and yields) or parked in
// a raw futex never does, so a collection that begins while any thread is in
// such a state waits for it forever. The suite's heap is small; the plain
// lanes cover collection. Parallel marking is off for the same reason.
version (TSan)
    extern(C) __gshared string[] rt_options = ["gcopt=parallel:0 disable:1"];

import abandon_test : runAbandonTests;
import core.stdc.stdio : fprintf, printf, stderr;
import core.time : MonoTime;
import files_test : runFilesTests;
import loop_test : runLoopTests;
import net_test : networkMemory, runNetTests;
import std.conv : to;
import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.process : environment, thisProcessID;
import uv_common : check, gIoUring, pattern, threadCpus;

int main(string[] args)
{
    immutable started = MonoTime.currTime;
    bool runLoop, runFiles, runNet, runAbandon;
    if (args.length <= 1)
    {
        runLoop = runFiles = runNet = runAbandon = true;
    }
    else
    {
        foreach (arg; args[1 .. $])
        {
            switch (arg)
            {
                case "all":
                    runLoop = runFiles = runNet = runAbandon = true;
                    break;
                case "loop":
                    runLoop = true;
                    break;
                case "files":
                    runFiles = true;
                    break;
                case "net":
                    runNet = true;
                    break;
                case "abandon":
                    runAbandon = true;
                    break;
                default:
                    fprintf(stderr, "Usage: %.*s [loop|files|net|abandon|all]...\n",
                        cast(int) args[0].length, args[0].ptr);
                    return 2;
            }
        }
    }

    gIoUring = environment.get("ANTUV_TEST_IO_URING", "") == "1";
    if (gIoUring) printf("readFile through io_uring (ANTUV_TEST_IO_URING=1)\n");

    auto dir = buildPath(tempDir, "antuv-test-" ~ thisProcessID.to!string);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto cpus = threadCpus();
    check(cpus.length != 0, "no CPUs in the affinity mask");

    immutable size_t[] sizes = [0, 1, 7, 4095, 4096, 4097, 65_536, 65_537, (1 << 20) + 13];
    string[] paths;
    ubyte[][] contents;
    foreach (i; 0 .. 18)
    {
        auto path = buildPath(dir, "file" ~ i.to!string);
        auto bytes = pattern(i, sizes[i % sizes.length]);
        write(path, bytes);
        paths ~= path;
        contents ~= bytes;
    }
    auto statPath = buildPath(dir, "stat");
    write(statPath, pattern(99, 4096));

    if (runLoop) runLoopTests(cpus, statPath);
    if (runFiles) runFilesTests(dir, paths, contents, statPath);
    if (runNet) runNetTests();
    if (runAbandon) runAbandonTests(dir, paths[8]);
    if (runNet || (runLoop && runFiles && runAbandon)) networkMemory();

    printf("ALL UV TESTS PASSED (%lld ms)\n", (MonoTime.currTime - started).total!"msecs");
    return 0;
}

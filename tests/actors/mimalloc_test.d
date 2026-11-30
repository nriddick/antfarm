/++
 + mimalloc v3 actor allocator adapter tests: local ABI stub contract and
 + pinned real-library cross-thread free lane.
 +/
module mimalloc_test;

import actors_common;
import antfarm;
import antfarm.actors;
version (AntfarmMimallocV3)
    import antfarm.actors.mimalloc : mimallocV3ActorAllocator;
import core.atomic;
import core.stdc.stdio : fflush, printf, stdout;
import core.stdc.stdlib : free, malloc;
import core.thread : Thread;

version (AntfarmMimallocV3)
{
    private align(128) struct MimallocAlignedState
    {
        ulong marker;
    }

    private void mimallocAlignedActor(
            scope ref ActorBorrow!MimallocAlignedState actor,
            scope ref ActorContext) nothrow @nogc @system
    {
        ++actor.value.marker;
    }
}

version (AntfarmMimallocStub)
{
    private struct MimallocRecord
    {
        void* memory;
        size_t bytes;
        size_t alignment;
    }

    private __gshared MimallocRecord[16] g_miAllocations;
    private __gshared MimallocRecord[16] g_miDeallocations;
    private __gshared size_t g_miAllocationCount;
    private __gshared size_t g_miDeallocationCount;

    extern (C) void* mi_malloc_aligned(size_t bytes, size_t alignment)
        nothrow @nogc @system
    {
        if (alignment == 0 || (alignment & (alignment - 1)) != 0
                || bytes > size_t.max - alignment - (void*).sizeof)
            return null;
        immutable effectiveAlignment = alignment < (void*).alignof
            ? (void*).alignof : alignment;
        auto raw = malloc(bytes + effectiveAlignment + (void*).sizeof);
        if (raw is null) return null;
        immutable address = (cast(size_t) raw + (void*).sizeof
            + effectiveAlignment - 1) & ~(effectiveAlignment - 1);
        auto memory = cast(void*) address;
        (cast(void**) memory)[-1] = raw;
        immutable index = g_miAllocationCount++;
        if (index < g_miAllocations.length)
            g_miAllocations[index] = MimallocRecord(
                memory, bytes, alignment);
        return memory;
    }

    extern (C) void mi_free_size_aligned(void* memory, size_t bytes,
            size_t alignment) nothrow @nogc @system
    {
        immutable index = g_miDeallocationCount++;
        if (index < g_miDeallocations.length)
            g_miDeallocations[index] = MimallocRecord(
                memory, bytes, alignment);
        if (memory !is null)
            free((cast(void**) memory)[-1]);
    }

    void testMimallocV3AdapterContract()
    {
        g_miAllocationCount = 0;
        g_miDeallocationCount = 0;
        auto policy = mimallocV3ActorAllocator();
        check(policy.valid, "mimalloc v3 actor policy");
        auto rig = new ActorRig(3, 1, 1, false, false, policy,
            "mimalloc v3 rig allocation");
        auto owner = rig.createActor!(MimallocAlignedState,
            mimallocAlignedActor)(MimallocAlignedState(7),
                "mimalloc v3 actor allocation");
        check(owner.requestRetire() == ActorRetireResult.requested
                && owner.retired,
            "mimalloc v3 idle retirement");
        check(owner.reclaim() == ActorReclaimResult.reclaimed,
            "mimalloc v3 actor reclaim");
        rig.close();

        check(g_miAllocationCount == 3 && g_miDeallocationCount == 3,
            "mimalloc v3 adapter covers runtime, slots, and state");
        bool sawOverAlignedState;
        foreach (allocation; g_miAllocations[0 .. g_miAllocationCount])
        {
            check(allocation.memory !is null && allocation.bytes != 0,
                "mimalloc v3 receives a nonempty allocation");
            check((cast(size_t) allocation.memory
                    & (allocation.alignment - 1)) == 0,
                "mimalloc v3 allocation alignment");
            sawOverAlignedState = sawOverAlignedState
                || (allocation.bytes == MimallocAlignedState.sizeof
                    && allocation.alignment == MimallocAlignedState.alignof);
            bool matched;
            foreach (deallocation;
                    g_miDeallocations[0 .. g_miDeallocationCount])
                matched = matched
                    || (deallocation.memory == allocation.memory
                        && deallocation.bytes == allocation.bytes
                        && deallocation.alignment == allocation.alignment);
            check(matched,
                "mimalloc v3 sized free preserves pointer, size, alignment");
        }
        check(sawOverAlignedState,
            "mimalloc v3 policy supports actor state aligned beyond 64 bytes");
        printf("mimalloc v3 actor adapter contract OK\n");
        fflush(stdout);
    }
}

version (AntfarmMimallocReal)
{
    private enum int pinnedMimallocVersion = 30_700;
    private enum size_t crossThreadActorCount = 512;
    private enum size_t crossThreadReclaimerCount = 8;
    private enum size_t crossThreadRounds = 16;

    extern (C) int mi_version() nothrow @nogc @system;

    private class MimallocReclaimJob
    {
        ActorOwner!MimallocAlignedState* owners;
        size_t first;
        size_t pastLast;
        shared(size_t)* reclaimed;
        shared(long)* failures;

        this(ActorOwner!MimallocAlignedState* actorOwners,
                size_t begin, size_t end, shared(size_t)* reclaimedCount,
                shared(long)* failureCount)
        {
            owners = actorOwners;
            first = begin;
            pastLast = end;
            reclaimed = reclaimedCount;
            failures = failureCount;
        }

        void run()
        {
            foreach (i; first .. pastLast)
            {
                if (owners[i].reclaim() == ActorReclaimResult.reclaimed)
                    atomicFetchAdd!(MemoryOrder.rel)(*reclaimed, 1UL);
                else
                    atomicFetchAdd!(MemoryOrder.rel)(*failures, 1L);
            }
        }
    }

    private class MimallocDestroyJob
    {
        ActorRuntime* runtime;
        shared int done;

        this(ActorRuntime* actorRuntime)
        {
            runtime = actorRuntime;
        }

        void run()
        {
            runtime.destroy();
            runtime = null;
            atomicStore!(MemoryOrder.rel)(done, 1);
        }
    }

    void testPinnedMimallocCrossThreadFree()
    {
        check(mi_version() == pinnedMimallocVersion,
            "real actor lane linked pinned mimalloc v3.7.0");
        auto farm = AntFarm.create(2, 4, 1, 0, 0, 1, 256);
        check(farm !is null, "real mimalloc Farm allocation");
        scope (exit) farm.destroy();
        auto policy = mimallocV3ActorAllocator();
        check(policy.valid, "real mimalloc actor policy");

        ActorOwner!MimallocAlignedState[crossThreadActorCount] owners;
        foreach (round; 0 .. crossThreadRounds)
        {
            // Runtime, stable slots, and every 128-byte-aligned state are
            // allocated by this main thread.
            auto runtime = ActorRuntime.create(
                farm, crossThreadActorCount, policy);
            check(runtime !is null, "real mimalloc runtime allocation");
            foreach (i; 0 .. crossThreadActorCount)
            {
                owners[i] = runtime.createActor!(MimallocAlignedState,
                    mimallocAlignedActor)(MimallocAlignedState(round + i));
                check(owners[i].valid,
                    "real mimalloc cross-thread actor allocation");
                check(owners[i].requestRetire()
                        == ActorRetireResult.requested
                        && owners[i].retired,
                    "real mimalloc cross-thread idle retirement");
            }

            shared size_t reclaimed;
            shared long failures;
            MimallocReclaimJob[crossThreadReclaimerCount] jobs;
            Thread[crossThreadReclaimerCount] threads;
            foreach (worker; 0 .. crossThreadReclaimerCount)
            {
                immutable first = worker * crossThreadActorCount
                    / crossThreadReclaimerCount;
                immutable pastLast = (worker + 1) * crossThreadActorCount
                    / crossThreadReclaimerCount;
                jobs[worker] = new MimallocReclaimJob(owners.ptr,
                    first, pastLast, &reclaimed, &failures);
                threads[worker] = new Thread(&jobs[worker].run);
                threads[worker].start();
            }
            foreach (thread; threads) thread.join();
            check(atomicLoad!(MemoryOrder.acq)(reclaimed)
                    == crossThreadActorCount
                    && atomicLoad!(MemoryOrder.acq)(failures) == 0,
                "foreign threads reclaimed every mimalloc actor state");
            check(runtime.live == 0 && runtime.ready == 0,
                "real mimalloc runtime quiescent before foreign destroy");

            // A ninth foreign thread frees the slot array and runtime object,
            // so all three ActorAllocator allocation categories cross threads.
            auto destroyJob = new MimallocDestroyJob(runtime);
            auto destroyThread = new Thread(&destroyJob.run);
            destroyThread.start();
            destroyThread.join();
            check(atomicLoad!(MemoryOrder.acq)(destroyJob.done) == 1,
                "foreign thread destroyed mimalloc actor runtime");
        }

        printf("pinned mimalloc v3.7.0 cross-thread free: %llu states OK\n",
            cast(ulong) crossThreadRounds * crossThreadActorCount);
        fflush(stdout);
    }
}

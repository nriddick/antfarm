module ant_fibers.scheduler_unit;

import antfarm;
import ant_fibers.cacheline : cacheLineSize;
import ant_fibers.scheduler;
import core.atomic;
import core.memory : GC;

version (unittest)
{
    unittest
    {
        // Waiter self-unlink and whole-signal claim on one deliberately
        // crowded bucket; claims skip waits another waker already ended.
        enum count = 100_000;
        auto farm = AntFarm.create(2, 8, 1, 0, 0, 1, 4096,
                                   DEFAULT_SMALL_TABLE_THRESHOLD, false);
        scope (exit) farm.destroy();
        auto domain = new FiberDomain(farm);
        auto waits = new WaitSet;
        FiberTask[] tasks;
        tasks.reserve(count);
        foreach (i; 0 .. count)
        {
            auto task = new FiberTask;
            assert((cast(size_t) task.state % cacheLineSize) == 0);
            assert((cast(size_t) &task.state.control % cacheLineSize) == 0);
            assert((cast(size_t) &task.state.join % cacheLineSize) == 0);
            assert((cast(size_t) &task.state.managedJoin % cacheLineSize) == 0);
            assert((cast(size_t) &task.state.managedJoin.targetWord % cacheLineSize) == 0);
            task.domain = domain;
            task.waitSignal = 7;
            task.storeControl(controlWordFor(Phase.running));
            immutable armed = waits.linkArmed(task);
            assert(armed == ((1UL << waitCauseBits) | WaitCause.armed));
            tasks ~= task;
        }
        foreach (i; 0 .. count)
            if (i % 4 == 0)
            {
                // Woken elsewhere (say, a timeout), then unlinks itself.
                assert(tasks[i].claimCurrentWait(WaitCause.timedOut));
                waits.unlink(tasks[i]);
                assert(tasks[i].waitOwner is null);
            }
            else if (i % 4 == 1)
                // Claimed elsewhere but not yet resumed: still linked.
                assert(tasks[i].claimCurrentWait(WaitCause.cancelled));
        assert(domain.waiting == count / 2);
        size_t claimed;
        auto chain = waits.claimAll(7, claimed);
        assert(claimed == count / 2 && domain.waiting == 0);
        size_t seen;
        for (auto task = chain; task !is null; task = task.waitNext)
        {
            assert(task is tasks[(seen / 2) * 4 + 2 + seen % 2], "oldest first");
            assert(task.waitCause == WaitCause.signalled && task.waitOwner is null);
            ++seen;
        }
        assert(seen == claimed);
        foreach (task; tasks)
        {
            assert(task.waitOwner is null);
            waits.unlink(task); // late self-unlink after a claim is a no-op
        }
        assert(waits.claimAll(7, claimed) is null && claimed == 0);
    }

    unittest
    {
        // PARK/WAKE fetch_add composition: exactly one publisher either order.
        shared ulong word;
        auto old = atomicFetchAdd(word, ctrlPark);
        assert(ctrlField(old, ctrlWake) == 0);
        old = atomicFetchAdd(word, ctrlWake);
        assert(ctrlField(old, ctrlPark) == 1);
        atomicStore(word, 0UL);
        old = atomicFetchAdd(word, ctrlWake);
        assert(ctrlField(old, ctrlPark) == 0);
        old = atomicFetchAdd(word, ctrlPark);
        assert(ctrlField(old, ctrlWake) == 1);
        assert(phaseOf(atomicLoad(word)) == Phase.ready);

        atomicStore(word, 0UL);
        old = atomicFetchAdd(word, ctrlCancel);
        assert((old & ctrlEnterMask) == 0);
        old = atomicFetchAdd(word, ctrlEnter);
        assert((old & ctrlCancelMask) != 0 && (old & ctrlEnterMask) == 0);
        atomicStore(word, 0UL);
        old = atomicFetchAdd(word, ctrlEnter);
        assert((old & ctrlCancelMask) == 0);
        old = atomicFetchAdd(word, ctrlCancel);
        assert((old & ctrlEnterMask) != 0);
        assert(phaseOf(atomicLoad(word)) == Phase.ready);

        // Counted cancellation and terminal entry are ordered by their
        // returned old words. A late add remains counted but cannot change the
        // terminal cutoff snapshot.
        atomicStore(word, controlWordFor(Phase.running) | ctrlEnter);
        auto terminalOld = atomicFetchAdd(word,
            controlWordFor(Phase.terminating)
                - controlWordFor(Phase.running));
        old = atomicFetchAdd(word, ctrlCancel);
        assert(phaseOf(old) == Phase.terminating);
        assert((terminalOld & ctrlCancelMask) == 0);

        atomicStore(word, controlWordFor(Phase.running) | ctrlEnter);
        old = atomicFetchAdd(word, ctrlCancel);
        assert(phaseOf(old) == Phase.running);
        terminalOld = atomicFetchAdd(word,
            controlWordFor(Phase.terminating)
                - controlWordFor(Phase.running));
        assert(ctrlField(terminalOld, ctrlCancel) == 1);
    }

    unittest
    {
        // Heap order and arbitrary O(log N) cancellation, including stable
        // sequence ordering for equal deadlines.
        enum count = 100_000;
        auto timers = new TimerSet;
        FiberTask[] tasks;
        tasks.reserve(count);
        foreach_reverse (i; 0 .. count)
        {
            auto task = new FiberTask;
            task.payloadWord = i;
            tasks ~= task;
            timers.insert(task, cast(long)(i % 257), i, 0);
        }
        foreach (task; tasks)
            if ((task.payloadWord % 3) == 0)
            {
                auto removed = timers.remove(task);
                assert(removed);
            }
        long lastDeadline = long.min;
        ulong lastSequence;
        FiberTask task;
        size_t popped;
        ulong unusedWord;
        while (timers.takeExpired(long.max, task, unusedWord))
        {
            immutable deadline = cast(long)(task.payloadWord % 257);
            immutable sequence = task.payloadWord;
            assert(deadline > lastDeadline
                || (deadline == lastDeadline && sequence > lastSequence));
            lastDeadline = deadline;
            lastSequence = sequence;
            assert(task.timerIndex == size_t.max);
            ++popped;
        }
        assert(popped == count - (count + 2) / 3);
        long unused;
        auto hasDeadline = timers.nextDeadline(unused);
        assert(!hasDeadline);
    }

    unittest
    {
        // The pump's counted drain applies queued requests without
        // allocating on the worker.
        auto farm = AntFarm.create(2, 8, 1, 0, 0, 1, 4096,
                                   DEFAULT_SMALL_TABLE_THRESHOLD, false);
        scope (exit) farm.destroy();
        auto domain = new FiberDomain(farm);
        auto token = farm.registerProducer(Tier.small);
        scope (exit) farm.unregisterProducer(token);
        ConsumerView view;
        subscribeOrThrow(view, farm);
        scope (exit) view.unsubscribe();
        auto first = domain.spawnHandle({});
        auto second = domain.spawnHandle({});
        assert(domain.requestCancel(first) == CancellationSubmission.queued);
        assert(domain.requestCancel(first) == CancellationSubmission.queued);
        assert(domain.requestCancel(second) == CancellationSubmission.queued);
        immutable before = GC.allocatedInCurrentThread;
        immutable applied = domain.drainCancellationRequestsCounted();
        assert(GC.allocatedInCurrentThread == before);
        assert(applied == 3 && domain.pendingCancellationRequests == 0);
        assert(domain.drainCancellationRequestsCounted() == 0);
        drainUntilEmpty(domain, token, view);
        // Retired, not yet reused: the handles still read their generation.
        assert(first.poll().status == FiberJoinStatus.cancelled);
        assert(second.poll().status == FiberJoinStatus.cancelled);
    }

    unittest
    {
        // Removal keeps the backing blocks. A timer insert after a removal and
        // a spawn after a root release append in place; a shrunk slice would
        // copy the whole heap or roots array into a new block every time.
        auto timers = new TimerSet;
        auto sleepers = new FiberTask[64];
        foreach (i, ref t; sleepers)
        {
            t = new FiberTask;
            timers.insert(t, i, i, 0);
        }
        auto heap = timers.storage.ptr;
        foreach (i, t; sleepers[0 .. 32])
        {
            assert(timers.remove(t));
            timers.insert(t, 100 + i, 100 + i, 0);
        }
        assert(timers.storage.ptr is heap);
        FiberTask expired;
        ulong expiredWord;
        while (timers.takeExpired(long.max, expired, expiredWord)) {}
        assert(timers.earliest == long.max);
        assert(timers.storage.ptr is heap);
        foreach (t; timers.storage) assert(t.task is null);

        auto farm = AntFarm.create(2, 8, 1, 0, 0, 1, 4096,
                                   DEFAULT_SMALL_TABLE_THRESHOLD, false);
        scope (exit) farm.destroy();
        auto domain = new FiberDomain(farm);
        auto token = farm.registerProducer(Tier.small);
        scope (exit) farm.unregisterProducer(token);
        ConsumerView view;
        subscribeOrThrow(view, farm);
        scope (exit) view.unsubscribe();
        // Run without retiring (flush and consume only): terminal tasks
        // stay rooted until `retire`.
        void run()
        {
            while (!domain.drained)
            {
                domain.flush(token);
                view.consumeNext();
            }
        }
        foreach (i; 0 .. 64) domain.spawn({});
        run();
        assert(domain.roots.length == 64);
        auto rootsBlock = domain.roots.ptr;
        foreach (i; 0 .. 32)
        {
            assert(domain.retire(1) == 1);
            domain.spawn({});
            run();
        }
        assert(domain.roots.length == 64);
        assert(domain.roots.ptr is rootsBlock);
        assert(domain.retire() == 64 && domain.roots.length == 0);
    }
}

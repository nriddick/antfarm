module test_rig;

import antfarm;
import ant_fibers;
import core.atomic : MemoryOrder, atomicFetchAdd, atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;

/// What `onCompletion` saw for one retired task. The handler copies what a
/// test inspects while the task is still valid; `retire` recycles the task
/// when the handler returns, so `task` is kept for identity comparison only.
struct Retired
{
    FiberTask task;
    TaskHandle handle;
    FiberOutcome outcome;
    Throwable exception;
    CancellationDisposition cancellationDisposition;
}

/// Collects the tasks and lifecycle records a domain retires, in order.
final class RetireLog
{
    Retired[] completions;
    FiberLifecycleEvent[] records;

    FiberDomainOptions options(size_t recordRetention = defaultRecordRetention)
    {
        FiberDomainOptions result;
        result.recordRetention = recordRetention;
        result.onCompletion = (FiberTask task) {
            completions ~= Retired(task, task.handle, task.outcome,
                task.exception, task.cancellationDisposition);
        };
        result.onRecord = (FiberLifecycleEvent event) { records ~= event; };
        return result;
    }

    /// `domain.retire(maximum)`, returning the completions it delivered.
    Retired[] retire(FiberDomain domain, size_t maximum = size_t.max)
    {
        immutable recycled = domain.retire(maximum);
        auto taken = takeCompleted();
        assert(taken.length == recycled);
        return taken;
    }

    Retired[] takeCompleted()
    {
        auto taken = completions;
        completions = null;
        return taken;
    }

    FiberLifecycleEvent[] takeRecords()
    {
        auto taken = records;
        records = null;
        return taken;
    }
}

/// Single-Farm test fixture bundling `AntFarm`, `FiberDomain`, optional
/// `RetireLog`, producer `Token`, and `ConsumerView` with deterministic
/// stepping and draining helpers.
struct Rig
{
    @disable this(this);

    AntFarm* farm;
    FiberDomain domain;
    RetireLog log;
    Token token;
    ConsumerView view;
    private bool hasToken;
    private bool hasView;

    void open(FiberDomainOptions options = FiberDomainOptions.init,
              uint ringMiB = 2,
              uint consumers = 1,
              uint producers = 1,
              ulong quotaSmall = 4096,
              bool subscribe = true,
              bool registerToken = true)
    {
        farm = AntFarm.create(ringMiB, 8, consumers, 0, 0, producers,
                              quotaSmall, DEFAULT_SMALL_TABLE_THRESHOLD, false);
        domain = new FiberDomain(farm, options);
        if (registerToken)
        {
            token = farm.registerProducer(Tier.small);
            hasToken = true;
        }
        if (subscribe)
        {
            subscribeOrThrow(view, farm);
            hasView = true;
        }
    }

    void openLogged(size_t recordRetention = defaultRecordRetention,
                    uint ringMiB = 2,
                    uint consumers = 1,
                    uint producers = 1,
                    ulong quotaSmall = 4096,
                    bool subscribe = true)
    {
        log = new RetireLog;
        open(log.options(recordRetention), ringMiB, consumers, producers,
             quotaSmall, subscribe, true);
    }

    void close()
    {
        if (domain !is null
            && (domain.options.retirement == FiberRetirement.serviceThreads
                || domain.isDirectorThread))
            domain.retire();
        if (hasView)
        {
            view.unsubscribe();
            hasView = false;
        }
        if (hasToken)
        {
            farm.unregisterProducer(token);
            hasToken = false;
        }
        if (farm !is null)
        {
            farm.destroy();
            farm = null;
        }
        domain = null;
    }

    /// Flush one activation and consume one table, asserting both succeeded.
    void stepOne()
    {
        assert(domain.flush(token) == 1);
        assert(view.consumeNext());
    }

    /// Flush the oldest activation and consume until `expected` has run once.
    void runOne(FiberTask expected, Duration timeout = 2.seconds)
    {
        immutable before = expected.resumeCount;
        immutable deadline = MonoTime.currTime + timeout;
        size_t flushed;
        while (flushed == 0 && MonoTime.currTime < deadline)
            flushed = domain.flush(token, 1);
        assert(flushed == 1, "test rig could not publish activation");
        while (expected.resumeCount == before && MonoTime.currTime < deadline)
        {
            view.consumeNext();
            Thread.yield();
        }
        assert(expected.resumeCount == before + 1,
            "test rig did not dispatch the expected fiber");
    }

    /// Flush and consume until every task in `tasks` has terminated.
    void runToEnd(FiberTask[] tasks...)
    {
        immutable deadline = MonoTime.currTime + 2.seconds;
        bool done;
        while (!done && MonoTime.currTime < deadline)
        {
            domain.flush(token);
            view.consumeNext();
            done = true;
            foreach (task; tasks)
                done = done && task.terminated;
            if (!done) Thread.yield();
        }
        assert(done, "test rig fibers did not terminate");
    }

    /// Poll timers and generation triggers, flush, and consume until
    /// `domain.drained` without retiring anything.
    void drain(size_t batch = 1, Duration timeout = 5.seconds)
    {
        immutable deadline = MonoTime.currTime + timeout;
        while (!domain.drained && MonoTime.currTime < deadline)
        {
            domain.pollTimers();
            domain.pollGenerationTriggers();
            domain.flush(token, batch);
            if (!view.consumeNext()) Thread.yield();
        }
        assert(domain.drained, "test rig fibers did not finish");
        assert(domain.waiting == 0 && domain.ready == 0);
    }

    /// Poll timers and generation triggers, flush, and consume until `waitFor`
    /// fibers are waiting (when non-zero) or `domain.drained`, without retiring.
    void drainUntil(size_t waitFor = 0, Duration timeout = 5.seconds)
    {
        immutable deadline = MonoTime.currTime + timeout;
        while (MonoTime.currTime < deadline)
        {
            domain.pollTimers();
            domain.pollGenerationTriggers();
            domain.flush(token);
            view.consumeNext();
            if (waitFor == 0)
            {
                if (domain.drained) return;
            }
            else if (domain.waiting >= waitFor || domain.drained)
                return;
            Thread.yield();
        }
        assert(false, "fiber drain stalled");
    }
}

/// Spawns `count` threads consuming `farm` until `stop()` is called.
struct ConsumerGroup
{
    @disable this(this);

    private Thread[] threads;
    private shared int stopFlag;
    private shared uint readyCount;

    void start(AntFarm* farm, size_t count, bool waitSubscribed = false)
    {
        atomicStore!(MemoryOrder.rel)(stopFlag, 0);
        atomicStore!(MemoryOrder.rel)(readyCount, 0u);
        threads.length = count;
        foreach (ref t; threads)
        {
            t = new Thread({
                ConsumerView view;
                subscribeOrThrow(view, farm);
                atomicFetchAdd(readyCount, 1u);
                scope (exit) view.unsubscribe();
                while (atomicLoad!(MemoryOrder.acq)(stopFlag) == 0)
                    if (!view.consumeNext()) Thread.yield();
                while (view.consumeNext()) {}
            });
            t.start();
        }
        if (waitSubscribed)
            while (atomicLoad!(MemoryOrder.acq)(readyCount) != count)
                Thread.yield();
    }

    void stop()
    {
        if (threads.length == 0) return;
        atomicStore!(MemoryOrder.rel)(stopFlag, 1);
        foreach (t; threads) t.join();
        threads = null;
    }
}

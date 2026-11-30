module core_smoke;

import ant_fibers;
import antfarm;
import core.atomic;
import core.thread : Fiber, Thread;
import core.time : msecs;
import test_rig : Rig;

private shared int steps;
private shared int barePayloadRuns;
private shared int functionSpawnRuns;

private void functionSpawnBody()
{
    atomicFetchAdd(functionSpawnRuns, 1);
    FiberDomain.yieldReady();
    atomicFetchAdd(functionSpawnRuns, 1);
}

private extern(C) void barePayloadCallback(const(ulong)* bodyPtr, size_t bodyWords) nothrow @nogc @system
{
    auto body = bodyPtr[0 .. bodyWords];
    assert(body.length == 1 && body[0] == 0xA17F_A4FUL);
    atomicFetchAdd(barePayloadRuns, 1);
}

private final class GenerationProducer
{
    FiberGenerationTrigger trigger;
    shared(uint)* ready;
    shared(uint)* released;

    this(FiberGenerationTrigger trigger, shared(uint)* ready, shared(uint)* released)
    {
        this.trigger = trigger;
        this.ready = ready;
        this.released = released;
    }

    void run()
    {
        atomicFetchAdd(*ready, 1u);
        while (atomicLoad!(MemoryOrder.acq)(*released) == 0) Thread.yield();
        trigger.advance();
    }
}

/// The function-pointer spawn form and `drainUntilEmpty` on a one-lane domain:
/// the drain retires on the Director, and the next spawn reuses the pooled task
/// under the default and a wider flush batch.
void uxHelpersSmoke()
{
    Rig rig;
    rig.open();
    scope (exit) rig.close();
    auto domain = rig.domain;
    assert(domain.laneCount == 1);

    atomicStore(functionSpawnRuns, 0);
    auto first = domain.spawn(&functionSpawnBody);
    // drainUntilEmpty retires on the Director: `first` is recycled by the
    // time it returns and is used below for identity only.
    drainUntilEmpty(domain, rig.token, rig.view);
    assert(atomicLoad(functionSpawnRuns) == 2);
    assert(!domain.retirementPending && domain.pooled == 1);

    auto recycled = domain.spawn(&functionSpawnBody);
    assert(recycled is first);
    drainUntilEmpty(domain, rig.token, rig.view, 256, avgCostForChunk(32));
    assert(atomicLoad(functionSpawnRuns) == 4);
    assert(!domain.retirementPending && domain.pooled == 1);
}

void manualSmoke()
{
    Rig rig;
    rig.openLogged();
    scope (exit) rig.close();
    auto domain = rig.domain;

    atomicStore(steps, 0);
    auto task = domain.spawn({
        atomicFetchAdd(steps, 1);
        FiberDomain.await(42);
        atomicFetchAdd(steps, 1);
        FiberDomain.yieldReady();
        atomicFetchAdd(steps, 1);
    });

    rig.stepOne();
    assert(atomicLoad(steps) == 1 && domain.waiting == 1);
    assert(domain.signal(42) == 1);
    rig.stepOne();
    assert(atomicLoad(steps) == 2 && domain.ready == 1);
    rig.stepOne();
    assert(atomicLoad(steps) == 3 && task.terminated);
    assert(task.outcome == FiberOutcome.completed && task.exception is null);
    assert(domain.pendingCompletions == 1);
    auto completed = rig.log.retire(domain);
    assert(completed.length == 1 && completed[0].task is task);
    assert(completed[0].outcome == FiberOutcome.completed
        && completed[0].exception is null);
}

void fiberParitySmoke()
{
    Rig rig;
    rig.open();
    scope (exit) rig.close();
    auto domain = rig.domain;

    shared int cleaned;
    domain.spawn({
        scope (exit) atomicFetchAdd(cleaned, 1);
    });
    rig.drainUntil();
    assert(atomicLoad(cleaned) == 1);
    assert(domain.retire() == 1);

    domain.spawn({
        scope (exit) atomicFetchAdd(cleaned, 1);
        FiberDomain.yieldReady();
    });
    rig.drainUntil();
    assert(atomicLoad(cleaned) == 2);
    assert(domain.retire() == 1);

    auto waiting = domain.spawn({
        scope (exit) atomicFetchAdd(cleaned, 1);
        FiberDomain.await(0xCE);
    });
    rig.drainUntil(1);
    assert(domain.waiting == 1);
    domain.directorCancel(waiting);
    rig.drainUntil();
    assert(atomicLoad(cleaned) == 3);
    assert(waiting.outcome == FiberOutcome.cancelled);
    assert(domain.retire() == 1);

    auto failed = domain.spawn({
        scope (exit) atomicFetchAdd(cleaned, 1);
        throw new Exception("parity failure");
    });
    rig.drainUntil();
    assert(atomicLoad(cleaned) == 4);
    assert(failed.outcome == FiberOutcome.failed
        && failed.exception !is null
        && failed.exception.msg == "parity failure");
    assert(domain.retire() == 1);

    auto nested = domain.spawn({
        FiberDomain.yieldReady();
        FiberDomain.await(0xAE);
        FiberDomain.sleepFor(msecs(1));
    });
    rig.drainUntil(1);
    assert(domain.waiting == 1);
    domain.signal(0xAE);
    rig.drainUntil();
    assert(nested.terminated && nested.outcome == FiberOutcome.completed);
    assert(domain.retire() == 1);

    auto first = domain.spawn({});
    rig.drainUntil();
    assert(domain.retire() == 1);
    shared int recycledRuns;
    auto recycled = domain.spawn({
        FiberDomain.yieldReady();
        atomicFetchAdd(recycledRuns, 1);
    });
    assert(recycled is first);
    rig.drainUntil();
    assert(atomicLoad(recycledRuns) == 1);
    assert(domain.retire() == 1);

    auto raw = domain.spawn({ Fiber.yield(); });
    rig.drainUntil();
    assert(raw.outcome == FiberOutcome.failed);
    assert(raw.exception !is null
        && raw.exception.msg == "ant_fibers: Fiber.yield without scheduler suspend");
    assert(domain.retire() == 1);
}

void defaultBatchSmoke()
{
    enum count = 40;
    Rig rig;
    rig.open();
    scope (exit) rig.close();
    auto domain = rig.domain;

    foreach (_; 0 .. count) domain.spawn({});
    assert(domain.flush(rig.token) == 32);
    assert(domain.flush(rig.token) == count - 32);
    foreach (_; 0 .. 100_000)
    {
        rig.view.consumeNext();
        if (domain.drained) break;
    }
    assert(domain.drained);
    assert(domain.pendingCompletions == count && domain.retire() == count);
}

void recycleSmoke()
{
    Rig rig;
    rig.openLogged();
    scope (exit) rig.close();
    auto domain = rig.domain;

    shared int runs;
    auto task = domain.spawn({ atomicFetchAdd(runs, 1); });
    auto firstHandle = task.handle;
    assert(firstHandle.current && firstHandle.generation != 0);
    rig.stepOne();
    assert(task.terminated && task.outcome == FiberOutcome.completed);
    FiberOutcome observedOutcome;
    assert(firstHandle.tryOutcome(observedOutcome)
        && observedOutcome == FiberOutcome.completed);
    auto done = rig.log.retire(domain);
    assert(done.length == 1 && done[0].task is task);
    assert(domain.pooled == 1);
    // Retired but not yet reused: the handle still reads its generation.
    assert(firstHandle.tryOutcome(observedOutcome)
        && observedOutcome == FiberOutcome.completed);

    // The pool hands the same object back with fresh scheduling state.
    auto recycled = domain.spawn({ atomicFetchAdd(runs, 1); });
    auto secondHandle = recycled.handle;
    assert(recycled is task);
    assert(secondHandle.generation != firstHandle.generation);
    assert(secondHandle.diagnosticId != firstHandle.diagnosticId);
    assert(!firstHandle.current && secondHandle.current);
    assert(!domain.directorCancel(firstHandle));
    assert(domain.pooled == 0);
    assert(!recycled.terminated && recycled.outcome == FiberOutcome.pending);
    assert(recycled.exception is null && !recycled.cancellationRequested);
    rig.stepOne();
    assert(recycled.terminated && recycled.outcome == FiberOutcome.completed);
    assert(atomicLoad(runs) == 2);
    assert(domain.drained);
    done = rig.log.retire(domain);
    assert(done.length == 1 && done[0].task is recycled);

    // A valid newer cancellation is a generation tag, not a resettable bool.
    // A stale request cannot overwrite/clear it after another reuse.
    auto cancelledTask = domain.spawn({ atomicFetchAdd(runs, 1); });
    auto thirdHandle = cancelledTask.handle;
    assert(domain.directorCancel(thirdHandle));
    assert(!domain.directorCancel(secondHandle));
    assert(cancelledTask.cancellationRequested);
    rig.stepOne();
    assert(cancelledTask.outcome == FiberOutcome.cancelled);
    assert(atomicLoad(runs) == 2); // cancellation won before user-body entry
    done = rig.log.retire(domain);
    assert(done.length == 1 && done[0].task is cancelledTask
        && done[0].outcome == FiberOutcome.cancelled);
}

void mixedPayloadSmoke()
{
    enum count = 96;
    Rig rig;
    rig.openLogged();
    scope (exit) rig.close();
    auto domain = rig.domain;

    atomicStore(barePayloadRuns, 0);
    shared int fiberRuns;
    FiberTask[] tasks;
    foreach (_; 0 .. count)
        tasks ~= domain.spawn({
            atomicFetchAdd(fiberRuns, 1);
            FiberDomain.yieldReady();
            atomicFetchAdd(fiberRuns, 1);
        });

    Callback header = &barePayloadCallback;
    ulong[count] bodies = 0xA17F_A4FUL;
    PayloadEntry[count] bare;
    foreach (i; 0 .. count)
        bare[i] = PayloadEntry(header, bodies[i .. i + 1]);

    size_t bareOffset;
    foreach (_; 0 .. 200_000)
    {
        if (bareOffset < bare.length)
            bareOffset += rig.farm.write(bare[bareOffset .. $], rig.token, DEFAULT_AVG_COST);
        if (domain.ready != 0)
            domain.flush(rig.token, 17, DEFAULT_AVG_COST);
        rig.view.consumeNext();
        if (bareOffset == count && domain.drained
            && atomicLoad(barePayloadRuns) == count)
            break;
        Thread.yield();
    }
    assert(bareOffset == count);
    assert(atomicLoad(barePayloadRuns) == count);
    assert(atomicLoad(fiberRuns) == count * 2);
    assert(domain.drained);
    auto completed = rig.log.retire(domain);
    assert(completed.length == count);
    foreach (retired; completed)
        assert(retired.outcome == FiberOutcome.completed);
}

void sharedDomainLaneSmoke()
{
    auto farmA = AntFarm.create(2, 8, 1, 0, 0, 1, 4096,
                                DEFAULT_SMALL_TABLE_THRESHOLD, false);
    scope (exit) farmA.destroy();
    auto farmB = AntFarm.create(2, 8, 1, 0, 0, 1, 4096,
                                DEFAULT_SMALL_TABLE_THRESHOLD, false);
    scope (exit) farmB.destroy();
    // Two ready lanes on two Farms share one domain: waits, signals and joins
    // are domain-wide, while readiness lands on the spawning lane.
    auto domain = new FiberDomain;
    auto laneA = new FiberReadyLane(farmA);
    auto laneB = new FiberReadyLane(farmB);
    domain.attachReadyLane(laneA);
    domain.attachReadyLane(laneB);
    assert(domain.laneCount == 2);
    auto tokenA = farmA.registerProducer(Tier.small);
    auto tokenB = farmB.registerProducer(Tier.small);
    scope (exit)
    {
        farmA.unregisterProducer(tokenA);
        farmB.unregisterProducer(tokenB);
    }
    ConsumerView viewA;
    ConsumerView viewB;
    subscribeOrThrow(viewA, farmA);
    subscribeOrThrow(viewB, farmB);
    scope (exit)
    {
        viewA.unsubscribe();
        viewB.unsubscribe();
    }

    FiberJoinResult joined;
    auto target = domain.spawnOn(laneA, { FiberDomain.await(0xD04A); });
    auto joiner = domain.spawnOn(laneB, { joined = target.handle.joinFiber(); });
    assert(laneA.ready == 1 && laneB.ready == 1 && domain.ready == 2);

    assert(laneA.flush(tokenA) == 1 && laneA.published == 1);
    assert(viewA.consumeNext());
    assert(domain.waiting == 1 && laneA.ready == 0 && laneB.ready == 1);
    assert(laneA.published == 0);
    assert(laneB.flush(tokenB) == 1);
    assert(viewB.consumeNext());
    assert(domain.waiting == 2 && laneA.ready == 0 && laneB.ready == 0);

    // The signal readies the target on its own lane only.
    assert(domain.signal(0xD04A) == 1);
    assert(laneA.ready == 1 && laneB.ready == 0);
    assert(laneA.flush(tokenA) == 1);
    assert(viewA.consumeNext());
    // The target's completion readies the cross-lane joiner on lane B.
    assert(target.terminated && laneA.ready == 0 && laneB.ready == 1);
    assert(laneB.flush(tokenB) == 1);
    assert(viewB.consumeNext());
    assert(joiner.terminated && domain.drained);
    assert(joined.status == FiberJoinStatus.completed
        && joined.task == target.handle);
    assert(laneA.published == 0 && laneB.published == 0);

    assert(domain.retire() == 2);
}

void generationTriggerSmoke()
{
    Rig rig;
    rig.open();
    scope (exit) rig.close();
    auto domain = rig.domain;

    auto generations = new FiberGenerationTrigger(domain);
    shared uint generationsSeen;
    domain.spawn({
        generations.waitNext();
        atomicFetchAdd(generationsSeen, 1u);
        generations.waitNext();
        atomicFetchAdd(generationsSeen, 1u);
    });
    rig.drainUntil(1);
    generations.advance();
    rig.drainUntil(1);
    assert(atomicLoad(generationsSeen) == 1);
    generations.advance();
    rig.drainUntil();
    assert(atomicLoad(generationsSeen) == 2 && generations.completed == 2);
    assert(domain.retire() == 1);

    // Advances may coalesce before the consumer Fiber begins waiting.
    auto prepostedGenerations = new FiberGenerationTrigger(domain);
    prepostedGenerations.advance();
    prepostedGenerations.advance();
    atomicStore(generationsSeen, 0u);
    domain.spawn({
        prepostedGenerations.waitNext();
        prepostedGenerations.waitNext();
        atomicFetchAdd(generationsSeen, 2u);
    });
    rig.drainUntil();
    assert(atomicLoad(generationsSeen) == 2
        && prepostedGenerations.completed == 2);
    assert(domain.retire() == 1);

    // Distinct completion callbacks may publish into the deferred MPSC stack
    // concurrently. Force a burst of producers so a failed head CAS must
    // reload the comparison value before retrying.
    enum triggerCount = 64;
    FiberGenerationTrigger[triggerCount] concurrentGenerations;
    Thread[] triggerProducers;
    shared uint triggerProducersReady;
    shared uint releaseTriggerProducers;
    foreach (i; 0 .. triggerCount)
    {
        concurrentGenerations[i] = new FiberGenerationTrigger(domain);
        auto job = new GenerationProducer(concurrentGenerations[i],
            &triggerProducersReady, &releaseTriggerProducers);
        triggerProducers ~= new Thread(&job.run);
        triggerProducers[$ - 1].start();
    }
    while (atomicLoad!(MemoryOrder.acq)(triggerProducersReady) != triggerCount)
        Thread.yield();
    atomicStore!(MemoryOrder.rel)(releaseTriggerProducers, 1u);
    foreach (producer; triggerProducers)
        producer.join();
    assert(domain.pollGenerationTriggers() == triggerCount);
    foreach (trigger; concurrentGenerations)
        assert(trigger.completed == 1);

    // Cancellation removes a waiter but retains the trigger's empty bucket;
    // a later serialized consumer can register on that same key again.
    auto cancelledGenerations = new FiberGenerationTrigger(domain);
    auto cancelledWaiter = domain.spawn({ cancelledGenerations.waitNext(); });
    rig.drainUntil(1);
    assert(domain.directorCancel(cancelledWaiter));
    rig.drainUntil();
    assert(cancelledWaiter.outcome == FiberOutcome.cancelled);
    assert(domain.retire() == 1);
    atomicStore(generationsSeen, 0u);
    domain.spawn({
        cancelledGenerations.waitNext();
        atomicFetchAdd(generationsSeen, 1u);
    });
    rig.drainUntil(1);
    cancelledGenerations.advance();
    rig.drainUntil();
    assert(atomicLoad(generationsSeen) == 1);
    assert(domain.retire() == 1);
}

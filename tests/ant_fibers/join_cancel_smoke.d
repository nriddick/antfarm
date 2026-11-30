module join_cancel_smoke;

import ant_fibers;
import antfarm;
import core.atomic;
import core.thread : Thread;
import core.time : hours, msecs;
import test_rig : RetireLog, Rig;

void externalJoinSmoke()
{
    Rig rig;
    rig.openLogged();
    scope (exit) rig.close();
    auto domain = rig.domain;

    auto task = domain.spawn({});
    auto handle = task.handle;
    assert(handle.poll().status == FiberJoinStatus.pending);
    assert(handle.join(msecs(1)).status == FiberJoinStatus.timedOut);

    shared int joinStarted;
    shared int joinFinished;
    shared int joinedStatus;
    auto joiner = new Thread({
        atomicStore(joinStarted, 1);
        auto joined = handle.join();
        atomicStore(joinedStatus, cast(int) joined.status);
        atomicStore(joinFinished, 1);
    });
    joiner.start();
    while (atomicLoad(joinStarted) == 0) Thread.yield();
    Thread.sleep(msecs(2));
    assert(atomicLoad(joinFinished) == 0);

    rig.stepOne();
    assert(domain.drained);
    // retire closes old-generation waiter admission and cannot reset the
    // manual-reset event until an already registered joiner has awakened.
    auto completed = rig.log.retire(domain);
    assert(completed.length == 1 && completed[0].task is task);
    joiner.join();
    assert(atomicLoad(joinFinished) == 1);
    assert(atomicLoad(joinedStatus) == FiberJoinStatus.completed);

    TaskHandle selfHandle;
    shared int managedJoinStatus;
    auto recycled = domain.spawn({
        atomicStore(managedJoinStatus, cast(int) selfHandle.join().status);
    });
    selfHandle = recycled.handle;
    assert(recycled is task);
    assert(handle.poll().status == FiberJoinStatus.staleHandle);
    assert(handle.join().status == FiberJoinStatus.staleHandle);
    rig.stepOne();
    assert(domain.drained);
    assert(atomicLoad(managedJoinStatus) == FiberJoinStatus.wouldBlock);
    auto joined = recycled.handle.join();
    assert(joined.terminal && joined.status == FiberJoinStatus.completed);
    assert(joined.outcome == FiberOutcome.completed && joined.failure is null);
    completed = rig.log.retire(domain);
    assert(completed.length == 1 && completed[0].task is recycled);
}

void fiberJoinSmoke()
{
    Rig rig;
    rig.openLogged();
    scope (exit) rig.close();
    auto domain = rig.domain;

    FiberJoinResult joined;
    auto target = domain.spawn({ FiberDomain.await(0x4A01); });
    auto targetHandle = target.handle;
    auto joiner = domain.spawn({ joined = targetHandle.joinFiber(); });
    assert(domain.flush(rig.token) == 2);
    assert(rig.view.consumeNext());
    rig.view.consumeNext();
    assert(domain.waiting == 2 && !joiner.terminated);

    assert(domain.signal(0x4A01) == 1);
    rig.stepOne();
    assert(target.terminated && domain.ready == 1);
    rig.stepOne();
    assert(joiner.terminated && domain.drained);
    assert(joined.status == FiberJoinStatus.completed && joined.terminal);
    assert(rig.log.retire(domain).length == 2);

    FiberJoinResult timedJoin;
    auto timedTarget = domain.spawn({ FiberDomain.await(0x4A02); });
    auto timedHandle = timedTarget.handle;
    auto timedJoiner = domain.spawn({
        timedJoin = timedHandle.joinFiber(msecs(1));
    });
    assert(domain.flush(rig.token) == 2);
    assert(rig.view.consumeNext());
    rig.view.consumeNext();
    assert(domain.waiting == 2 && !timedJoiner.terminated);
    Thread.sleep(msecs(2));
    assert(domain.pollTimers() == 1);
    rig.stepOne();
    assert(timedJoiner.terminated);
    assert(timedJoin.status == FiberJoinStatus.timedOut);
    assert(domain.signal(0x4A02) == 1);
    rig.stepOne();
    assert(timedTarget.terminated && domain.drained);
    assert(rig.log.retire(domain).length == 2);

    FiberJoinResult timerCancelledJoin;
    auto earlyTarget = domain.spawn({ FiberDomain.await(0x4A04); });
    auto earlyHandle = earlyTarget.handle;
    auto earlyJoiner = domain.spawn({
        timerCancelledJoin = earlyHandle.joinFiber(msecs(100));
    });
    assert(domain.flush(rig.token) == 2);
    assert(rig.view.consumeNext());
    rig.view.consumeNext();
    assert(domain.waiting == 2 && !earlyJoiner.terminated);
    assert(domain.signal(0x4A04) == 1);
    rig.stepOne();
    assert(earlyTarget.terminated && domain.ready == 1);
    rig.stepOne();
    assert(earlyJoiner.terminated && domain.drained);
    assert(timerCancelledJoin.status == FiberJoinStatus.completed);
    long unusedDeadline;
    assert(!domain.nextTimerDeadline(unusedDeadline));
    assert(rig.log.retire(domain).length == 2);

    shared int joinCleanup;
    auto cancelTarget = domain.spawn({ FiberDomain.await(0x4A03); });
    auto cancelHandle = cancelTarget.handle;
    auto cancelledJoiner = domain.spawn({
        scope (exit) atomicFetchAdd(joinCleanup, 1);
        cast(void) cancelHandle.joinFiber();
    });
    assert(domain.flush(rig.token) == 2);
    assert(rig.view.consumeNext());
    rig.view.consumeNext();
    assert(domain.waiting == 2 && !cancelledJoiner.terminated);
    assert(domain.directorCancelDetailed(cancelledJoiner.handle)
        == CancellationResult.requestedWaiting);
    rig.stepOne();
    assert(cancelledJoiner.terminated);
    assert(cancelledJoiner.outcome == FiberOutcome.cancelled);
    assert(atomicLoad(joinCleanup) == 1);
    assert(domain.signal(0x4A03) == 1);
    rig.stepOne();
    assert(cancelTarget.terminated && domain.drained);
    assert(rig.log.retire(domain).length == 2);

    TaskHandle selfHandle;
    FiberJoinStatus selfStatus;
    auto self = domain.spawn({ selfStatus = selfHandle.joinFiber().status; });
    selfHandle = self.handle;
    rig.stepOne();
    assert(self.terminated && domain.drained);
    assert(selfStatus == FiberJoinStatus.wouldBlock);
    auto retired = rig.log.retire(domain);
    assert(retired.length == 1 && retired[0].task is self);

    auto otherLog = new RetireLog;
    auto otherDomain = new FiberDomain(rig.farm, otherLog.options);
    auto foreignTarget = otherDomain.spawn({});
    auto foreignHandle = foreignTarget.handle;
    FiberJoinStatus foreignStatus;
    auto foreignProbe = domain.spawn({
        foreignStatus = foreignHandle.joinFiber().status;
    });
    rig.stepOne();
    assert(foreignProbe.terminated && domain.drained);
    assert(foreignStatus == FiberJoinStatus.wrongDomain);
    retired = rig.log.retire(domain);
    assert(retired.length == 1 && retired[0].task is foreignProbe);

    assert(otherDomain.directorCancelDetailed(foreignHandle)
        == CancellationResult.wonBeforeEntry);
    assert(otherDomain.flush(rig.token) == 1);
    assert(rig.view.consumeNext());
    assert(foreignTarget.terminated && otherDomain.drained);
    retired = otherLog.retire(otherDomain);
    assert(retired.length == 1 && retired[0].task is foreignTarget);
}

void cancellationOwnershipSmoke()
{
    Rig rig;
    rig.openLogged();
    scope (exit) rig.close();
    auto domain = rig.domain;
    auto log = rig.log;

    // Under the default `director` retirement only the constructing thread
    // may retire.
    shared int nonDirectorRejected;
    auto intruder = new Thread({
        try domain.retire();
        catch (Exception)
            atomicStore(nonDirectorRejected, 1);
    });
    intruder.start();
    intruder.join();
    assert(atomicLoad(nonDirectorRejected) == 1);

    size_t cancellationRecords()
    {
        size_t n;
        foreach (record; log.takeRecords())
            if (record.kind == FiberLifecycleKind.cancellation) ++n;
        return n;
    }

    // drainUntilEmpty retires: results come from the completion log, and
    // handles are captured before the drain recycles their tasks.
    CancellationResult localResult;
    auto local = domain.spawn({
        localResult = FiberDomain.cancelCurrent();
        FiberDomain.yieldReady();
    });
    drainUntilEmpty(domain, rig.token, rig.view);
    assert(localResult == CancellationResult.requestedRunning);
    auto done = log.takeCompleted();
    assert(done.length == 1 && done[0].task is local);
    assert(done[0].outcome == FiberOutcome.cancelled
        && done[0].cancellationDisposition == CancellationDisposition.acknowledged);
    assert(cancellationRecords() == 1);

    auto remote = domain.spawn({});
    auto remoteHandle = remote.handle;
    assert(domain.requestCancel(remoteHandle) == CancellationSubmission.queued);
    assert(domain.requestCancel(remoteHandle) == CancellationSubmission.queued);
    auto applications = domain.drainCancellationRequests();
    assert(applications.length == 2);
    assert(applications[0].result == CancellationResult.wonBeforeEntry);
    assert(applications[1].result == CancellationResult.alreadyRequested);
    drainUntilEmpty(domain, rig.token, rig.view);
    done = log.takeCompleted();
    assert(done.length == 1 && done[0].handle == remoteHandle
        && done[0].outcome == FiberOutcome.cancelled);
    assert(cancellationRecords() == 1);

    // Two worker-style drainers and the Director can contend for one batch.
    // Queue more duplicates than the 8-bit CANCEL field can represent: only
    // one external application may win, with all later requests coalescing.
    auto concurrent = domain.spawn({});
    foreach (_; 0 .. 512)
        assert(domain.requestCancel(concurrent.handle)
            == CancellationSubmission.queued);
    shared int go;
    CancellationApplication[] left, right;
    auto firstDrainer = new Thread({
        while (atomicLoad(go) == 0) Thread.yield();
        left = domain.drainCancellationRequests();
    });
    auto secondDrainer = new Thread({
        while (atomicLoad(go) == 0) Thread.yield();
        right = domain.drainCancellationRequests();
    });
    firstDrainer.start();
    secondDrainer.start();
    atomicStore(go, 1);
    auto direct = domain.directorCancelDetailed(concurrent.handle);
    firstDrainer.join();
    secondDrainer.join();
    assert(left.length + right.length == 512);
    size_t winners = direct == CancellationResult.wonBeforeEntry ? 1 : 0;
    assert(direct == CancellationResult.wonBeforeEntry
        || direct == CancellationResult.alreadyRequested);
    foreach (batch; [left, right])
        foreach (application; batch)
        {
            assert(application.task == concurrent.handle);
            if (application.result == CancellationResult.wonBeforeEntry)
                ++winners;
            else assert(application.result == CancellationResult.alreadyRequested);
        }
    assert(winners == 1 && domain.pendingCancellationRequests == 0);
    drainUntilEmpty(domain, rig.token, rig.view);
    done = log.takeCompleted();
    assert(done.length == 1 && done[0].task is concurrent
        && done[0].outcome == FiberOutcome.cancelled);
    assert(cancellationRecords() == 1);

    auto replacement = domain.spawn({});
    assert(replacement is remote);
    assert(domain.requestCancel(remoteHandle)
        == CancellationSubmission.staleHandle);
    drainUntilEmpty(domain, rig.token, rig.view);
    done = log.takeCompleted();
    assert(done.length == 1 && done[0].task is replacement
        && done[0].outcome == FiberOutcome.completed
        && done[0].cancellationDisposition == CancellationDisposition.none);
    log.takeRecords();

    // drainUntil does not retire, so `terminal` stays valid until retire.
    // A request for a terminal, unretired generation applies as
    // alreadyTerminal and leaves its outcome alone.
    auto terminal = domain.spawn({});
    auto terminalHandle = terminal.handle;
    rig.drainUntil();
    assert(domain.requestCancel(terminalHandle)
        == CancellationSubmission.queued);
    applications = domain.drainCancellationRequests();
    assert(applications.length == 1
        && applications[0].result == CancellationResult.alreadyTerminal);
    assert(terminal.outcome == FiberOutcome.completed
        && terminal.cancellationDisposition == CancellationDisposition.none);
    // A queued request no longer blocks retirement (release refused it):
    // retire applies it before the generation can be reused.
    assert(domain.requestCancel(terminalHandle)
        == CancellationSubmission.queued);
    done = log.retire(domain);
    assert(domain.pendingCancellationRequests == 0);
    assert(done.length == 1 && done[0].task is terminal
        && done[0].outcome == FiberOutcome.completed
        && done[0].cancellationDisposition == CancellationDisposition.none);
}

void cancellationSemanticsSmoke()
{
    Rig rig;
    rig.openLogged();
    scope (exit) rig.close();
    auto domain = rig.domain;

    shared int entered;
    auto preEntry = domain.spawn({ atomicFetchAdd(entered, 1); });
    assert(domain.directorCancelDetailed(preEntry.handle)
        == CancellationResult.wonBeforeEntry);
    rig.stepOne();
    assert(preEntry.outcome == FiberOutcome.cancelled);
    assert(preEntry.cancellationDisposition
        == CancellationDisposition.acknowledged);
    assert(atomicLoad(entered) == 0);
    assert(domain.directorCancelDetailed(preEntry.handle)
        == CancellationResult.alreadyTerminal);
    auto done = rig.log.retire(domain);
    assert(done.length == 1 && done[0].task is preEntry);
    // A HOLD Fiber rejected before entry is replaced safely on pool reuse.
    auto replacement = domain.spawn({ atomicFetchAdd(entered, 1); });
    assert(replacement is preEntry);
    rig.stepOne();
    assert(replacement.outcome == FiberOutcome.completed);
    assert(replacement.cancellationDisposition == CancellationDisposition.none);
    assert(atomicLoad(entered) == 1);
    done = rig.log.retire(domain);
    assert(done.length == 1 && done[0].task is replacement);

    auto ready = domain.spawn({ FiberDomain.yieldReady(); });
    rig.stepOne();
    assert(domain.directorCancelDetailed(ready.handle)
        == CancellationResult.requestedReady);
    rig.stepOne();
    assert(ready.outcome == FiberOutcome.cancelled);
    assert(ready.cancellationDisposition
        == CancellationDisposition.acknowledged);
    done = rig.log.retire(domain);
    assert(done.length == 1 && done[0].task is ready);

    shared int runningEntered;
    auto running = domain.spawn({
        atomicStore!(MemoryOrder.rel)(runningEntered, 1);
        while (!FiberDomain.currentCancellationRequested()) Thread.yield();
    });
    assert(domain.flush(rig.token) == 1);
    Throwable consumerFailure;
    auto farm = rig.farm;
    auto consumer = new Thread({
        try
        {
            ConsumerView runningView;
            subscribeOrThrow(runningView, farm);
            scope (exit) runningView.unsubscribe();
            while (!running.terminated)
                if (!runningView.consumeNext()) Thread.yield();
        }
        catch (Throwable failure)
            consumerFailure = failure;
    });
    consumer.start();
    while (atomicLoad!(MemoryOrder.acq)(runningEntered) == 0) Thread.yield();
    assert(domain.directorCancelDetailed(running.handle)
        == CancellationResult.requestedRunning);
    consumer.join();
    if (consumerFailure !is null) throw consumerFailure;
    assert(running.outcome == FiberOutcome.cancelled);
    assert(running.cancellationDisposition
        == CancellationDisposition.resultAbrogated);
    done = rig.log.retire(domain);
    assert(done.length == 1 && done[0].task is running);
    while (rig.view.consumeNext()) {}

    auto cleanupFailure = domain.spawn({
        scope (failure) throw new Exception("cleanup failure");
        FiberDomain.await(0xCA11);
    });
    rig.stepOne();
    assert(domain.directorCancelDetailed(cleanupFailure.handle)
        == CancellationResult.requestedWaiting);
    rig.stepOne();
    assert(cleanupFailure.cancellationRequested);
    assert(cleanupFailure.outcome == FiberOutcome.failed);
    assert(cleanupFailure.cancellationDisposition
        == CancellationDisposition.cleanupFailed);
    assert(cleanupFailure.exception !is null
        && cleanupFailure.exception.msg == "cleanup failure");
    done = rig.log.retire(domain);
    assert(done.length == 1 && done[0].task is cleanupFailure);
    assert(done[0].exception !is null
        && done[0].exception.msg == "cleanup failure"
        && done[0].cancellationDisposition
            == CancellationDisposition.cleanupFailed);
}

void sharedSignalAndTimerCancellationSmoke()
{
    enum count = 64;
    Rig rig;
    rig.open();
    scope (exit) rig.close();
    auto domain = rig.domain;

    shared int resumed;
    FiberTask[] tasks;
    foreach (_; 0 .. count)
        tasks ~= domain.spawn({
            FiberDomain.await(1234);
            atomicFetchAdd(resumed, 1);
        });
    auto timer = domain.spawn({ FiberDomain.sleepFor(hours(1)); });

    while (domain.ready != 0)
    {
        domain.flush(rig.token);
        rig.view.consumeNext();
    }
    while (domain.waiting != count + 1)
        rig.view.consumeNext();

    foreach (i; 0 .. count / 2)
        assert(domain.directorCancel(tasks[i]));
    assert(domain.directorCancelDetailed(timer.handle)
        == CancellationResult.requestedWaiting);
    assert(domain.signal(1234) == count / 2);

    foreach (_; 0 .. 200_000)
    {
        if (domain.ready != 0) domain.flush(rig.token);
        rig.view.consumeNext();
        if (domain.drained) break;
        Thread.yield();
    }
    assert(domain.drained && domain.waiting == 0);
    assert(atomicLoad(resumed) == count / 2);
    long unusedDeadline;
    assert(!domain.nextTimerDeadline(unusedDeadline));
    assert(timer.outcome == FiberOutcome.cancelled);
    assert(timer.cancellationDisposition
        == CancellationDisposition.acknowledged);
    assert(domain.retire() == count + 1);
}

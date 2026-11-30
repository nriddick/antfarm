module lifecycle_smoke;

import ant_fibers;
import test_rig : Rig;

void lifecycleEventSmoke()
{
    Rig rig;
    rig.openLogged();
    scope (exit) rig.close();
    auto domain = rig.domain;
    auto log = rig.log;

    auto completedTask = domain.spawn({});
    auto completedHandle = completedTask.handle;
    assert(domain.pendingRecords == 1 && domain.reservedRecords == 4);
    // Nothing is terminal yet, so retire delivers only the admitted record.
    assert(domain.retire() == 0);
    auto events = log.takeRecords();
    assert(events.length == 1);
    assert(events[0].kind == FiberLifecycleKind.admitted);
    assert(events[0].task == completedHandle);
    // Sequences are assigned at emission, from 1 in each domain.
    assert(events[0].sequence == 1);
    rig.stepOne();
    // Termination returned the two unused reservations; the terminal record
    // holds the last one until it is retired, ahead of the completion.
    assert(domain.pendingRecords == 1 && domain.pendingCompletions == 1);
    assert(domain.reservedRecords == 1);
    auto completions = log.retire(domain);
    assert(completions.length == 1 && completions[0].task is completedTask);
    events = log.takeRecords();
    assert(events.length == 1);
    assert(events[0].kind == FiberLifecycleKind.terminal);
    assert(events[0].outcome == FiberOutcome.completed);
    assert(events[0].task == completedHandle && events[0].sequence == 2);
    assert(domain.reservedRecords == 0);

    auto failed = domain.spawn({
        scope (failure) throw new Exception("event cleanup failure");
        FiberDomain.await(0xE7E7);
    });
    auto oldHandle = failed.handle;
    rig.stepOne();
    assert(domain.directorCancelDetailed(failed.handle)
        == CancellationResult.requestedWaiting);
    rig.stepOne();
    assert(failed.outcome == FiberOutcome.failed);
    // Records no longer root their task: retire(1) retires one record, then
    // recycles `failed` while its cancellation, terminal and failure records
    // are still queued.
    assert(domain.pendingRecords == 4 && domain.pendingCompletions == 1);
    completions = log.retire(domain, 1);
    assert(completions.length == 1 && completions[0].task is failed);
    assert(domain.pendingRecords == 3 && domain.pendingCompletions == 0);
    assert(domain.pooled == 1);

    auto reused = domain.spawn({});
    assert(reused is failed && !oldHandle.current);
    // The old generation's remaining records, then the reuse's admission.
    assert(domain.retire() == 0);
    events = log.takeRecords();
    assert(events.length == 5);
    assert(events[0].kind == FiberLifecycleKind.admitted);
    assert(events[1].kind == FiberLifecycleKind.cancellation);
    assert(events[1].cancellation == CancellationResult.requestedWaiting);
    assert(events[1].cancellationDisposition
        == CancellationDisposition.pending);
    assert(events[2].kind == FiberLifecycleKind.terminal);
    assert(events[2].outcome == FiberOutcome.failed);
    assert(events[2].cancellationDisposition
        == CancellationDisposition.cleanupFailed);
    assert(events[3].kind == FiberLifecycleKind.failure);
    assert(events[3].failure !is null
        && events[3].failure.msg == "event cleanup failure");
    assert(events[3].cancellationDisposition
        == CancellationDisposition.cleanupFailed);
    foreach (i; 0 .. 4)
        assert(events[i].task == oldHandle);
    assert(events[4].kind == FiberLifecycleKind.admitted
        && events[4].task == reused.handle);
    assert(events[0].sequence == 3);
    foreach (i; 1 .. events.length)
        assert(events[i].sequence == events[i - 1].sequence + 1);
    // A record outlives its recycled task: the handle it carries is stale,
    // but its outcome and failure are its own.
    assert(!events[3].task.current);
    auto retainedFailure = events[3].failure;
    // Drain the reused generation fully to leave no explicit domain root.
    rig.stepOne();
    completions = log.retire(domain);
    events = log.takeRecords();
    assert(completions.length == 1 && completions[0].task is reused);
    assert(events.length == 1 && events[0].kind == FiberLifecycleKind.terminal);
    assert(retainedFailure.msg == "event cleanup failure");

    auto fatalTask = domain.spawn({ throw new Error("fatal event"); });
    rig.stepOne(); // Error never unwinds through the Farm callback
    assert(domain.fatal);
    assert(domain.fatalException !is null
        && domain.fatalException.msg == "fatal event");
    bool admissionRejected;
    try domain.spawn({});
    catch (Exception) admissionRejected = true;
    assert(admissionRejected);
    completions = log.retire(domain);
    events = log.takeRecords();
    assert(completions.length == 1 && completions[0].task is fatalTask);
    assert(cast(Error) completions[0].exception !is null);
    assert(events.length == 3);
    assert(events[0].kind == FiberLifecycleKind.admitted);
    assert(events[1].kind == FiberLifecycleKind.terminal);
    assert(events[2].kind == FiberLifecycleKind.failure);
    assert(cast(Error) events[2].failure !is null);
    assert(domain.reservedRecords == 0 && domain.pendingRecords == 0);
}

void lifecycleRetentionSmoke()
{
    Rig rig;
    rig.openLogged(8);
    scope (exit) rig.close();
    auto domain = rig.domain;
    auto log = rig.log;

    // Retention is construction-time configuration of at least 4 records.
    bool invalidLimit;
    try cast(void) new FiberDomain(rig.farm, log.options(3));
    catch (Exception) invalidLimit = true;
    assert(invalidLimit);
    assert(domain.options.recordRetention == 8);

    auto first = domain.spawn({});
    auto second = domain.spawn({});
    assert(domain.reservedRecords == 8 && domain.pendingRecords == 2);
    bool rejected;
    try domain.spawn({});
    catch (FiberLifecycleBackpressure failure)
    {
        rejected = true;
        assert(failure.limit == 8 && failure.reserved == 8);
    }
    assert(rejected);

    assert(domain.flush(rig.token, 1) == 1);
    assert(rig.view.consumeNext() && first.terminated);
    assert(domain.reservedRecords == 6 && domain.pendingRecords == 3);

    // retire(1) retires one record and then one terminal task: `first` is
    // recycled while its terminal record is still queued.
    auto retired = log.retire(domain, 1);
    assert(retired.length == 1 && retired[0].task is first);
    auto one = log.takeRecords();
    assert(one.length == 1 && one[0].kind == FiberLifecycleKind.admitted);
    assert(domain.reservedRecords == 5 && domain.pendingRecords == 2);
    rejected = false;
    try domain.spawn({});
    catch (FiberLifecycleBackpressure) rejected = true;
    assert(rejected);

    assert(domain.retire(1) == 0);
    auto two = log.takeRecords();
    assert(two.length == 1 && two[0].kind == FiberLifecycleKind.admitted);
    assert(two[0].sequence == one[0].sequence + 1);
    assert(domain.reservedRecords == 4 && domain.pendingRecords == 1);
    // The refused spawns left the pool alone: `first`'s storage is reused.
    auto third = domain.spawn({});
    assert(third is first);
    assert(domain.reservedRecords == 8);

    assert(domain.flush(rig.token) == 2);
    assert(rig.view.consumeNext());
    rig.view.consumeNext();
    assert(second.terminated && third.terminated && domain.drained);
    assert(domain.reservedRecords == 4);
    // Each retire(2) retires up to two records, then up to two tasks.
    size_t recycled = retired.length;
    while (domain.pendingRecords != 0)
        recycled += log.retire(domain, 2).length;
    auto remainder = log.takeRecords();
    assert(remainder.length == 4 && domain.reservedRecords == 0);
    assert(remainder[0].sequence == two[0].sequence + 1);
    foreach (i; 1 .. remainder.length)
        assert(remainder[i].sequence == remainder[i - 1].sequence + 1);
    assert(recycled == 3 && domain.pendingCompletions == 0);

    // A throwing record handler leaves that record, and every later one,
    // queued with the same sequence numbers; that call recycles no task.
    size_t calls;
    bool failRecords = true;
    ulong failedSequence;
    FiberLifecycleKind failedKind;
    FiberLifecycleEvent[] handled;
    FiberTask[] handledTasks;
    FiberDomainOptions handlerOptions;
    handlerOptions.recordRetention = 8;
    handlerOptions.onRecord = (FiberLifecycleEvent event)
    {
        ++calls;
        if (failRecords)
        {
            failedSequence = event.sequence;
            failedKind = event.kind;
            throw new Exception("handler retry");
        }
        handled ~= event;
    };
    handlerOptions.onCompletion = (FiberTask task) { handledTasks ~= task; };
    auto handlerDomain = new FiberDomain(rig.farm, handlerOptions);
    auto handledTask = handlerDomain.spawn({});
    assert(handlerDomain.flush(rig.token) == 1);
    assert(rig.view.consumeNext() && handledTask.terminated && handlerDomain.drained);
    assert(handlerDomain.pendingRecords == 2
        && handlerDomain.reservedRecords == 2
        && handlerDomain.pendingCompletions == 1);

    bool handlerFailed;
    try handlerDomain.retire(1);
    catch (Exception failure)
        handlerFailed = failure.msg == "handler retry";
    assert(handlerFailed && calls == 1);
    assert(handlerDomain.pendingRecords == 2
        && handlerDomain.reservedRecords == 2);
    assert(handlerDomain.pendingCompletions == 1 && handledTasks.length == 0);

    // The retry sees the same record. retire counts tasks: one record, then
    // the one terminal task.
    failRecords = false;
    assert(handlerDomain.retire(1) == 1 && calls == 2);
    assert(handled.length == 1 && handled[0].sequence == failedSequence
        && handled[0].kind == failedKind);
    assert(handledTasks.length == 1 && handledTasks[0] is handledTask);
    assert(handlerDomain.pendingRecords == 1
        && handlerDomain.reservedRecords == 1);
    assert(handlerDomain.retire(1) == 0);
    assert(handled.length == 2
        && handled[1].kind == FiberLifecycleKind.terminal);
    assert(handled[1].sequence == failedSequence + 1);
    assert(handlerDomain.pendingRecords == 0
        && handlerDomain.reservedRecords == 0);
}

void lifecycleBacklogSmoke()
{
    // onRecord is fixed at construction; it forwards to `check`, which the
    // test swaps between phases.
    FiberLifecycleHandler check;
    FiberDomainOptions options;
    options.recordRetention = 4 * 128;
    options.onRecord = (FiberLifecycleEvent event) { check(event); };
    Rig rig;
    rig.open(options);
    scope (exit) rig.close();
    auto domain = rig.domain;

    FiberTask[] tasks;
    foreach (_; 0 .. 96) tasks ~= domain.spawn({});
    size_t seen;
    ulong sequence;
    FiberLifecycleHandler checkAdmitted = (FiberLifecycleEvent event)
    {
        assert(event.kind == FiberLifecycleKind.admitted);
        assert(event.task == tasks[seen].handle);
        assert(event.sequence == sequence + 1);
        sequence = event.sequence;
        ++seen;
    };
    check = checkAdmitted;
    assert(domain.retire(3) == 0 && seen == 3);
    // Records emitted after a partial retire queue behind the unretired ones.
    foreach (_; 0 .. 17) tasks ~= domain.spawn({});
    assert(domain.pendingRecords == tasks.length - seen);
    assert(domain.retire(0) == 0 && seen == 3);
    bool failed;
    ulong failedSequence;
    check = (FiberLifecycleEvent event)
    {
        if (seen == 19)
        {
            failedSequence = event.sequence;
            throw new Exception("retry in a partially retired ring");
        }
        checkAdmitted(event);
    };
    try domain.retire(32);
    catch (Exception) failed = true;
    assert(failed && seen == 19 && failedSequence == sequence + 1);
    assert(domain.pendingRecords == tasks.length - seen);
    check = checkAdmitted;
    while (domain.pendingRecords != 0)
    {
        auto before = seen;
        assert(domain.retire(5) == 0 && seen - before <= 5);
        assert(domain.pendingRecords == tasks.length - seen);
        before = seen;
        assert(domain.retire(11) == 0 && seen - before <= 11);
        assert(domain.pendingRecords == tasks.length - seen);
    }
    assert(seen == tasks.length);
    assert(domain.retire(1) == 0 && seen == tasks.length);

    // drainUntil does not retire: the terminal records and tasks wait for
    // the retire(7) batches below, each of which retires records first.
    rig.drainUntil();
    assert(domain.pendingCompletions == tasks.length);
    size_t terminals;
    check = (FiberLifecycleEvent event)
    {
        assert(event.kind == FiberLifecycleKind.terminal);
        assert(event.outcome == FiberOutcome.completed);
        ++sequence;
        assert(event.sequence == sequence);
        ++terminals;
    };
    size_t recycled;
    while (domain.pendingRecords != 0)
    {
        recycled += domain.retire(7);
        assert(domain.pendingRecords == tasks.length - terminals);
    }
    recycled += domain.retire();
    assert(terminals == tasks.length && recycled == tasks.length);
    assert(domain.reservedRecords == 0 && domain.pendingCompletions == 0);
}

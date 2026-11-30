module smoke;

// This executable has a substantial main() suite as well as imported unittests.
// Under TSan, disable druntime's parallel GC marking: its mark-stack growth
// races intermittently and is reported before the smoke suite runs.
version (TSan)
    extern(C) __gshared string[] rt_options = ["testmode=run-main", "gcopt=parallel:0"];
else
    extern(C) __gshared string[] rt_options = ["testmode=run-main"];

import ant_fibers.event_tests : eventCancellationSmoke;
import ant_fibers.group_host_tests : groupHostFiberSmoke;
import ant_fibers.record_tests : recordSmoke;
import ant_fibers.semaphore_tests : semaphoreCancellationSmoke;
import ant_fibers.wait_race_tests : waitRaceSmoke;
import core.stdc.stdio : printf;
import core_smoke;
import host_attach_tests : hostAttachSmoke;
import join_cancel_smoke;
import lifecycle_smoke;
import worker_smoke;

void main(string[] args)
{
    if (args.length == 2 && args[1] == "--event-cancellation-only")
    {
        eventCancellationSmoke();
        printf("event cancellation smoke passed\n");
        return;
    }
    if (args.length == 2 && args[1] == "--semaphore-cancellation-only")
    {
        semaphoreCancellationSmoke();
        printf("semaphore cancellation smoke passed\n");
        return;
    }
    if (args.length == 2 && args[1] == "--tsan-context-only")
    {
        tsanContextSmoke();
        printf("TSan context smoke passed\n");
        return;
    }
    if (args.length == 2 && args[1] == "--migration-only")
    {
        migrationSmoke();
        printf("migration smoke passed\n");
        return;
    }
    if (args.length == 2 && args[1] == "--worker-cancellation-only")
    {
        workerCancellationSmoke();
        printf("worker cancellation smoke passed\n");
        return;
    }
    if (args.length == 2 && args[1] == "--cancellation-only")
    {
        workerCancellationSmoke();
        cancellationOwnershipSmoke();
        cancellationSemanticsSmoke();
        fiberJoinSmoke();
        sharedSignalAndTimerCancellationSmoke();
        waitRaceSmoke();
        printf("cancellation smoke passed\n");
        return;
    }

    tsanContextSmoke();
    workerCancellationSmoke();
    uxHelpersSmoke();
    cancellationOwnershipSmoke();
    manualSmoke();
    fiberParitySmoke();
    defaultBatchSmoke();
    recycleSmoke();
    externalJoinSmoke();
    fiberJoinSmoke();
    cancellationSemanticsSmoke();
    lifecycleEventSmoke();
    lifecycleRetentionSmoke();
    lifecycleBacklogSmoke();
    sharedDomainLaneSmoke();
    migrationSmoke();
    mixedPayloadSmoke();
    generationTriggerSmoke();
    eventCancellationSmoke();
    semaphoreCancellationSmoke();
    sharedSignalAndTimerCancellationSmoke();
    waitRaceSmoke();
    recordSmoke();
    groupHostFiberSmoke();
    threadpoolSmoke();
    hostAttachSmoke();
    offResponderTimerSmoke("T1 second-group timer");

    printf("fiber smoke passed\n");
}

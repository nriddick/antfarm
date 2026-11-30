/++
 + Deterministic interleaving and sustained-contention driver for
 + antfarm.actors.actor. Build with AntfarmActorTestHooks and, for the allocator
 + contract test, AntfarmMimallocV3.
 +/
module actors_torture;

import actors_common;
import cancel_test;
import contention_test;
import core.stdc.stdio : fflush, printf, stdout;
import death_test;
import interleavings_test;
import mimalloc_test;
import outcomes_test;
import unload_fence_test;

void main(string[] args)
{
    if (args.length == 2 && args[1].length > 6 && args[1][0 .. 6] == "child:")
    {
        runChildMode(args[1][6 .. $]);
        return;
    }
    if (args.length == 2)
    {
        switch (args[1])
        {
        case "--owners": testCopiedOwners(); break;
        case "death": testChildCases(); break;
        case "--wave-wake": testWaveSignalRace(false); break;
        case "--wave-send": testWaveSignalRace(true); break;
        case "--wave-late-send": testWaveSignalRace(true, true); break;
        case "--waves":
            testWaveSignalRace(false);
            testWaveSignalRace(true);
            testWaveSignalRace(true, true);
            testWaveCompletionCreditPinsDescriptor(false);
            testWaveCompletionCreditPinsDescriptor(true);
            testWaveMembershipPinsRetiredActor();
            testWaveReleaseAllowsImmediateReuse();
            testCompletionCallbackRunsAfterFinished();
            testCancelDuringWaveAdmission();
            testCancelDuringWaveRollback();
            break;
        default: check(false, "unknown actor torture selector");
        }
        printf("SELECTED ACTOR TORTURE TESTS PASSED\n");
        return;
    }
    check(args.length == 1, "expected at most one actor torture selector");
    testCopiedOwners();
    testDeterministicInterleavings();
    testNodeOutcomes();
    testOwnerMoveOnly();
    testRequestReplyWake();
    testCancelModeRetirement();
    testCompletionCallbackRunsAfterFinished();
    testAggregateModuleUnloadFence();
    testSustainedContention();
    testReadyDrainHandoff();
    testReadyBacklog();
    testSlotAllocationFailure();
    testConcurrentSlotReuse();
    version (AntfarmMimallocStub)
        testMimallocV3AdapterContract();
    version (AntfarmMimallocReal)
        testPinnedMimallocCrossThreadFree();
    printf("ALL ACTOR TORTURE TESTS PASSED\n");
    fflush(stdout);
}

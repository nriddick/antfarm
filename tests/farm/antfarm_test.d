/++
 + Tests for the Ant Farm. Run from the repository root:
 +   dmd -g -O -inline -i -I. -Itests/farm tests/farm/antfarm_test.d -of=antfarm_test && ./antfarm_test
 +/
module antfarm_test;

// Run the main correctness suite after imported module unittests as well.
extern(C) __gshared string[] rt_options = ["testmode=run-main"];

import core.stdc.stdio : fprintf, printf, stderr;
import core.stdc.stdlib : exit;
import farm_actor_smoke_test : runActorSmokeTests;
import farm_compact_uniform_test : runCompactAndUniform;
import farm_concurrent_test;
import farm_sanity_test : runFarmSanity;

void main(string[] args)
{
    if (args.length > 2 || (args.length == 2 && args[1] != "sanity"
            && args[1] != "join-only" && args[1] != "stale-quota-only"
            && args[1] != "compact-only"))
    {
        fprintf(stderr, "usage: antfarm_test [sanity|join-only|stale-quota-only|compact-only]\n");
        exit(64);
    }
    if (args.length == 2 && args[1] == "sanity")
    {
        runFarmSanity();
        printf("ALL FARM SANITY CHECKS PASSED\n");
        return;
    }
    if (args.length > 1 && args[1] == "join-only")
    {
        testSameShardPlainWriteJoin();
        return;
    }
    if (args.length > 1 && args[1] == "stale-quota-only")
    {
        testStaleQuotaReuse();
        return;
    }
    if (args.length > 1 && args[1] == "compact-only")
    {
        runCompactAndUniform();
        printf("ALL COMPACT TESTS PASSED\n");
        return;
    }

    runFarmSanity();
    testSweptQuotaBalance();
    testProducerLifecycleChurn();
    testInputRangeWrite();
    testPayloadRange();
    testUniformRanges();
    testSeparateRanges();
    testConcurrent();
    testWraparound();
    testChurn(3);
    testChurn(1);
    testBacklog();
    testSpannedTables();
    testSmallTableChurn();
    testMultiSmallProducers();
    testTokenMoveOnly();
    testCrossFarmProvenance();
    testStaleQuotaReuse();
    runActorSmokeTests();
    testSameShardPlainWriteJoin();
    testChunkBoundariesPerClass();
    testDefaultAvgCostChunk();
    runCompactAndUniform();
    printf("ALL TESTS PASSED\n");
}

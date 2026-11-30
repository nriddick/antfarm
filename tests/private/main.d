module private_tests;

import private_common;
import core_test;
import phase_d_test;
import e1_waits_test;
import ports_test;
import dtor_test;
import subset_test;
import cont_test;
import outcomes_test;
import cancel_test;
import tracking_test;
import slab_test;
import death_test;

import antfarm : fatal;
import antfarm.actors : PrivateRootReclamation;
import core.stdc.stdio : fprintf, stderr;
import std.conv : to;
import std.stdio : writeln;

private void runBoth(alias fn)(string passLabel = null)
{
    fn!(PrivateRootReclamation.emitter)();
    fn!(PrivateRootReclamation.consumer)();
    if (passLabel.length) writeln("PASS ", passLabel);
}

void runSuite()
{
    rootCostHintRule(); writeln("PASS derived root cost hint rule");
    rootCostHintPins(); writeln("PASS derived root cost hint literal classes");
    phaseCancel();
    phaseRootTracking();
    phaseOutcomes();
    phaseCont();
    phaseE1();
    phaseD();
    phasePorts();
    phaseDtor();
    phaseSlab();
    rootSlabAll();
    phaseSubset();
    phaseEntryWord();
    pumpCountedTables(); writeln("PASS pumpCounted counts child-only publications");
    configuredBatches(); writeln("PASS configured root and child limits, overflow and quota splitting");
    childChunkSplit(); writeln("PASS child wave tables claim 32 entries");
    childChunkSplitOverride(); writeln("PASS child wave chunk override folds claims");
    version (AntfarmWriteAuditHooks)
    {
        explicitChildLimit();
        inheritedChildLimit();
    }
    fifoProgress(); writeln("PASS bounded FIFO progress");
    version (AntfarmWriteAuditHooks)
    {
        earlyCompletion();
        trees(0);
        writeln("PASS completion/free before publication returns, including nested waves");
    }
    failures(); writeln("PASS allocation failures");
    backpressure(); writeln("PASS partial-prefix/zero-admission recovery");
    rootAdmissionOrderAll();
    sameShardJoin(); writeln("PASS same-shard plain-write completion join");
    roots(0, 4097, 3, 256); writeln("PASS roots single thread, partial tables and reuse");
    roots(1, 4097, 7, 17); writeln("PASS roots one consumer, small batches");
    roots(6, 16385, 7, 256); writeln("PASS roots six consumers, ring reuse/backpressure");
    roots!(PrivateRootReclamation.consumer)(6, 4097, 3, 256);
    writeln("PASS optional consumer-side root reclamation");
    trees(); writeln("PASS nested waves, authority, retirement, allocation balance");
    shardedCreators(); writeln("PASS four independent creators sharing the Farm");
}

private struct Selector { string name; void function() fn; }

private immutable Selector[] selectors = [
    // Root slab
    Selector("root-slab", &rootSlabAll),
    Selector("root-slab-lifecycle", { runBoth!rootSlabLifecycle("root-slab-lifecycle"); }),
    Selector("root-slab-dtor", { runBoth!rootSlabDtor("root-slab-dtor"); }),
    Selector("root-slab-tracked", { rootSlabTracked(); writeln("PASS root-slab-tracked"); }),
    Selector("root-slab-create-fail", { rootSlabCreateFail(); writeln("PASS root-slab-create-fail"); }),
    Selector("root-slab-dirty-slot", &rootSlabDirtySlotDeath),

    // Core & batching
    Selector("root-admission-order", &rootAdmissionOrderAll),
    Selector("huge-root-limit", &hugeConfiguredLimits),
    Selector("explicit-child-limit", { version (AntfarmWriteAuditHooks) explicitChildLimit(); }),
    Selector("inherited-child-limit", { version (AntfarmWriteAuditHooks) inheritedChildLimit(); }),
    Selector("join-only", &sameShardJoin),

    // Continuations (E2-4)
    Selector("cont", &phaseCont),
    Selector("cont-basic", { runBoth!contTree(); }),
    Selector("cont-yield", { runBoth!contYield(); }),
    Selector("cont-descendants-first", { contInterleave!(PrivateRootReclamation.emitter)(CiMode.early); }),
    Selector("cont-activation-first", {
        contInterleave!(PrivateRootReclamation.emitter)(CiMode.late);
        contInterleave!(PrivateRootReclamation.consumer)(CiMode.late);
    }),
    Selector("cont-seal-final-owner", {
        version (AntfarmWriteAuditHooks) version (AntfarmActorTestHooks) runBoth!contSealFinalOwner();
    }),
    Selector("cont-hold-before-table", {
        contInterleave!(PrivateRootReclamation.emitter)(CiMode.hold);
        contInterleave!(PrivateRootReclamation.emitter)(CiMode.lateHold);
    }),
    Selector("cont-done-tails", { contInterleave!(PrivateRootReclamation.emitter)(CiMode.done); }),
    Selector("cont-final-retire", {
        contTree!(PrivateRootReclamation.emitter)();
        contInterleave!(PrivateRootReclamation.emitter)(CiMode.finalDone);
        version (AntfarmWriteAuditHooks) version (AntfarmActorTestHooks) contSealFinalOwner!(PrivateRootReclamation.emitter)();
    }),
    Selector("cont-counter-exhaustion", { contInterleave!(PrivateRootReclamation.emitter)(CiMode.overflow); }),
    Selector("cont-finish-suspended", { contInterleave!(PrivateRootReclamation.emitter)(CiMode.finishSuspended); }),
    Selector("cont-child-service-word", { contInterleave!(PrivateRootReclamation.emitter)(CiMode.serviceWord); }),
    Selector("cont-counter-exhaustion-death", &contDeath),
    Selector("cont-death", &contDeath),
    Selector("cont-unschedule-before", { contInterleave!(PrivateRootReclamation.emitter)(CiMode.beforeP); }),
    Selector("cont-unschedule-after", { contInterleave!(PrivateRootReclamation.emitter)(CiMode.afterP); }),
    Selector("cont-hold-after-custody", { contInterleave!(PrivateRootReclamation.emitter)(CiMode.lateHold); }),
    Selector("cont-fifo-return-overlap", {
        version (AntfarmActorTestHooks) version (AntfarmWriteAuditHooks) contFifoOverlap!(PrivateRootReclamation.emitter)();
    }),
    Selector("cont-fifo-partial", { version (AntfarmWriteAuditHooks) contFifo!(PrivateRootReclamation.emitter)(2, 1); }),
    Selector("cont-unschedule-race", {
        contInterleave!(PrivateRootReclamation.emitter)(CiMode.beforeP);
        contInterleave!(PrivateRootReclamation.emitter)(CiMode.afterP);
    }),
    Selector("cont-results", {
        contResults!(PrivateRootReclamation.emitter)(false);
        contResults!(PrivateRootReclamation.consumer)(true);
    }),
    Selector("cont-multi-gen", {
        contResults!(PrivateRootReclamation.emitter)(false);
        contResults!(PrivateRootReclamation.consumer)(true);
    }),
    Selector("cont-nested", {
        contTree!(PrivateRootReclamation.emitter)(2, 2);
        contTree!(PrivateRootReclamation.consumer)(64, 1);
    }),
    Selector("cont-resume-admission", {
        foreach (count; [513, 1025]) foreach (limit; [1, 64, 256])
        {
            contAdmission!(PrivateRootReclamation.emitter)(count, limit);
            contAdmission!(PrivateRootReclamation.consumer)(count, limit);
        }
    }),
    Selector("cont-fifo-drain-reuse", {
        version (AntfarmWriteAuditHooks) foreach (n; [2, 3])
        {
            contFifo!(PrivateRootReclamation.emitter)(n);
            contFifo!(PrivateRootReclamation.consumer)(n);
        }
    }),
    Selector("cont-return-cas-retry", { runBoth!contCasRetry(); }),

    // Batch/authority/cross-farm death children
    Selector("batch-create-zero", { rootBatchDeath(true, false); }),
    Selector("batch-pump-zero", { rootBatchDeath(false, false); }),
    Selector("batch-pump-over", { rootBatchDeath(false, true); }),
    Selector("batch-child-zero", &childBatchDeath),
    Selector("avg-cost-over", &avgCostOverDeath),
    Selector("reentrant-spawn", { version (assert) reentrantDeath(); }),
    Selector("wrong-parent-spawn", { authorityDeath(AuthorityMisuse.spawn); }),
    Selector("wrong-parent-start", { authorityDeath(AuthorityMisuse.start); }),
    Selector("wrong-parent-finished", { authorityDeath(AuthorityMisuse.finished); }),
    Selector("default-finished", { authorityDeath(AuthorityMisuse.defaultFinished); }),
    Selector("default-create", { authorityDeath(AuthorityMisuse.defaultCreate); }),
    Selector("destroy-live", &destroyLiveDeath),
    Selector("finish-with-active-child", &activeChildDeath),
    Selector("cross-farm-write", &crossFarmWriteDeath),
    Selector("cross-farm-unregister", &crossFarmUnregisterDeath),
    Selector("cross-farm-flush", &crossFarmFlushDeath),

    // Phase E1
    Selector("phase-e1", &phaseE1),
    Selector("e1-basic", { runBoth!e1Basic("e1-basic"); }),
    Selector("e1-before-custody", { e1BeforeCustody(false); e1BeforeCustody(true); writeln("PASS e1-before-custody"); }),
    Selector("e1-after-custody", { e1AfterCustody(); writeln("PASS e1-after-custody"); }),
    Selector("e1-late-strict", { version (AntfarmActorTestHooks) runBoth!e1LateStrict("e1-late-strict"); }),
    Selector("e1-joined-mixed", { runBoth!e1JoinedAndMixed("e1-joined-mixed"); }),
    Selector("e1-root-ready-cas-retry", {
        version (AntfarmActorTestHooks) { e1RootReadyCasRetry(); writeln("PASS e1-root-ready-cas-retry"); }
    }),
    Selector("e1-seal-final-owner", {
        version (AntfarmWriteAuditHooks) version (AntfarmActorTestHooks)
        { e1SealFinalOwner(); writeln("PASS e1-seal-final-owner"); }
    }),
    Selector("e1-counter-exhaustion", { version (AntfarmActorTestHooks) e1CounterExhaustion(); }),
    Selector("e1-counter-exhaustion-death", &e1CounterExhaustionDeath),

    // Phase D
    Selector("phase-d", &phaseD),
    Selector("child-large-cohort", { childLargeCohort(257); childLargeCohort(513); }),
    Selector("mixed-table", {
        mixedTable!(PrivateRootReclamation.emitter)(true);
        mixedTable!(PrivateRootReclamation.consumer)(true);
    }),
    Selector("refill-after-final", &refillAfterFinal),
    Selector("delayed-final-credit", { version (AntfarmActorTestHooks) delayedFinalCredit(); }),
    Selector("return-cas-retry", { version (AntfarmActorTestHooks) returnCasRetry(); }),
    Selector("child-before-seal", { version (AntfarmWriteAuditHooks) version (AntfarmActorTestHooks) childBeforeSeal(); }),
    Selector("child-alloc-fail", &childAllocationFailures),
    Selector("depth-64", &depth64),

    // Ports (E2 slice 1)
    Selector("phase-ports", &phasePorts),
    Selector("ports-basic", { runBoth!portsBasic("ports-basic"); }),
    Selector("ports-poll-visibility", {
        version (AntfarmActorTestHooks) { portsPollVisibility(); writeln("PASS ports-poll-visibility"); }
    }),
    Selector("ports-wait-visibility", {
        version (AntfarmActorTestHooks)
        { portsWaitVisibility(true); portsWaitVisibility(false); writeln("PASS ports-wait-visibility"); }
    }),
    Selector("ports-late-tail", { version (AntfarmActorTestHooks) runBoth!portsLateTail("ports-late-tail"); }),
    Selector("ports-large-cohort", { portsLargeCohorts(); writeln("PASS ports-large-cohort"); }),
    Selector("ports-nested", { portsPipeline(); portsDepth64(); writeln("PASS ports-nested"); }),
    Selector("ports-alloc-fail", { portsAllocationFailures(); writeln("PASS ports-alloc-fail"); }),
    Selector("ports-read-active", &portsReadActiveDeath),
    Selector("ports-wrong-parent-results", { portsMisuseDeath(false); }),
    Selector("ports-default-results", { portsMisuseDeath(true); }),
    Selector("ports-death", &portsDeath),

    // Destructors (E2-1)
    Selector("phase-dtor", &phaseDtor),
    Selector("dtor-root", { runBoth!dtorRoot("dtor-root"); }),
    Selector("dtor-child", { runBoth!dtorChild("dtor-child"); }),
    Selector("dtor-order", {
        foreach (m; 0 .. 3)
        {
            dtorOrder!(PrivateRootReclamation.emitter)(cast(ubyte) m);
            dtorOrder!(PrivateRootReclamation.consumer)(cast(ubyte) m);
        }
        writeln("PASS dtor-order");
    }),
    Selector("dtor-failed-spawn", { runBoth!dtorFailedSpawn("dtor-failed-spawn"); }),
    Selector("dtor-aligned", { dtorAlignedAll(); writeln("PASS dtor-aligned"); }),
    Selector("dtor-moved-from", { runBoth!dtorMovedFrom("dtor-moved-from"); }),
    Selector("dtor-recursive", {
        foreach (m; 0 .. 2)
        {
            dtorRecursive!(PrivateRootReclamation.emitter)(cast(ubyte) m);
            dtorRecursive!(PrivateRootReclamation.consumer)(cast(ubyte) m);
        }
        writeln("PASS dtor-recursive");
    }),
    Selector("dtor-results", { runBoth!dtorResults("dtor-results"); }),
    Selector("dtor-gc", &dtorGcAll),
    Selector("dtor-destroy-live", &dtorDestroyLiveDeath),
    Selector("dtor-finish-active-child", &dtorActiveChildDeath),
    Selector("dtor-reenter-failed-spawn", { version (assert) dtorReenterDeath(); }),
    Selector("dtor-death", &dtorDeath),

    // Subsets (E2-2) & entry word (E2-3)
    Selector("phase-subset", &phaseSubset),
    Selector("subset-basic", { runBoth!subsetBasic("subset-basic"); }),
    Selector("subset-active", { runBoth!subsetActive("subset-active"); }),
    Selector("subset-large", { subsetLargeCohorts(); writeln("PASS subset-large"); }),
    Selector("subset-nested", { runBoth!subsetNested("subset-nested"); }),
    Selector("subset-alloc-fail", { subsetAllocationFailures(); writeln("PASS subset-alloc-fail"); }),
    Selector("subset-dtor", {
        foreach (m; 0 .. 2)
        {
            subsetDtor!(PrivateRootReclamation.emitter)(cast(ubyte) m);
            subsetDtor!(PrivateRootReclamation.consumer)(cast(ubyte) m);
        }
        writeln("PASS subset-dtor");
    }),
    Selector("subset-late-tail", { version (AntfarmActorTestHooks) runBoth!subsetLateTail("subset-late-tail"); }),
    Selector("subset-limits", { version (AntfarmWriteAuditHooks) { subsetLimits(); writeln("PASS subset-limits"); } }),
    Selector("entry-word", &phaseEntryWord),
    Selector("entry-word-misuse", { version (AntfarmActorTestHooks) entryWord(true); }),
    Selector("entry-word-death", { version (AntfarmActorTestHooks) entryWordDeath(); }),
    Selector("subset-death", &subsetDeath),
    Selector("subset-dup-adjacent", { subsetMisuseDeath(SubsetMisuse.dupAdjacent); }),
    Selector("subset-dup-gap", { subsetMisuseDeath(SubsetMisuse.dupGap); }),
    Selector("subset-range", { subsetMisuseDeath(SubsetMisuse.range); }),
    Selector("subset-range-max", { subsetMisuseDeath(SubsetMisuse.rangeMax); }),
    Selector("subset-too-many", { subsetMisuseDeath(SubsetMisuse.tooMany); }),
    Selector("subset-unreserved", { subsetMisuseDeath(SubsetMisuse.unreserved); }),
    Selector("subset-unreserved-empty", { subsetMisuseDeath(SubsetMisuse.unreservedEmpty); }),
    Selector("subset-unreserved-options", { subsetMisuseDeath(SubsetMisuse.unreservedOptions); }),
    Selector("subset-wrong-parent", { subsetMisuseDeath(SubsetMisuse.wrongParent); }),
    Selector("subset-default-context", { subsetMisuseDeath(SubsetMisuse.defaultContext); }),
    Selector("subset-members-wrong-parent", { subsetMisuseDeath(SubsetMisuse.membersWrongParent); }),

    // Outcomes (F1)
    Selector("outcomes", &phaseOutcomes),
    Selector("outcomes-o9-empty", &outcomeO9Empty),
    Selector("outcome-active", &outcomeActiveDeath),
    Selector("root-fail-untracked", &rootFailDeath),
    Selector("failure-overflow", &failureOverflowDeath),
    Selector("fail-unauthorized", &failUnauthorizedDeath),
    Selector("outcome-unauthorized", &outcomeUnauthorizedDeath),

    // Cancellation (F2)
    Selector("cancel", &phaseCancel),
    Selector("cancel-c1", &cancelC1),
    Selector("cancel-c2", &cancelC2),
    Selector("cancel-c3", &cancelC3),
    Selector("cancel-c4", &cancelC4),
    Selector("cancel-c5", &cancelC5),
    Selector("cancel-c6", &cancelC6),
    Selector("cancel-c7", { version (AntfarmActorTestHooks) cancelC7(); }),
    Selector("cancel-c8", &cancelC8),
    Selector("cancel-c9", { version (AntfarmActorTestHooks) cancelC9(); }),
    Selector("cancel-c10", {
        foreach (m; [C10Mode.untracked, C10Mode.failed, C10Mode.cancelled, C10Mode.failedAndCancelled])
            cancelC10(m);
    }),
    Selector("cancel-c11", &cancelC11),
    Selector("cancel-c12", &cancelC12),
    Selector("cancel-c13", &cancelC13),
    Selector("cancel-death", &cancelDeath),
    Selector("cancel-peers-root", { cancelDeathRun!cancelPeersRootStep(); }),
    Selector("cancel-park-unauthorized", { cancelDeathRun!parkCancelAuthorityStep(); }),
    Selector("cancel-default-cancelled", { cancelDefaultContextDeath("cancelled"); }),
    Selector("cancel-default-children", { cancelDefaultContextDeath("children"); }),
    Selector("cancel-default-peers", { cancelDefaultContextDeath("peers"); }),

    // Root tracking (F3)
    Selector("root-tracking", &phaseRootTracking),
    Selector("root-t1", { version (AntfarmActorTestHooks) rootTrackingT1(); }),
    Selector("root-t2", { version (AntfarmActorTestHooks) rootTrackingT2(); }),
    Selector("root-t3", &rootTrackingT3),
    Selector("root-t4", &rootTrackingT4),
    Selector("root-t5", &rootTrackingT5),
    Selector("root-t6", { runBoth!rootTrackingT6(); }),
    Selector("root-t7", &rootTrackingT7),
    Selector("root-t8", &rootTrackingT8),
    Selector("root-tracking-death", &rootTrackingDeath),
    Selector("root-generation-wrap", &rootGenerationWrapDeath),

    // Slab storage
    Selector("slab", &phaseSlab),
    Selector("slab-retire", &slabRetire),
    Selector("slab-retain", &slabRetain),
    Selector("slab-refill", &slabRefill),
    Selector("slab-continuation", &slabContinuation),
    Selector("slab-cancel", &slabCancel),
    Selector("slab-idle", &slabIdle),
    Selector("slab-create-fail", &slabCreateFail),
    Selector("slab-gc", &slabGc),
    Selector("slab-reclaim", &slabReclaimAll),
    Selector("slab-results", &slabResults),
    Selector("slab-per-object", &slabPerObject),
    Selector("slab-death", &slabDeath),
    Selector("slab-unauthorized", &slabUnauthorizedDeath),
    Selector("slab-active-dispose", &slabActiveDisposeDeath),
    Selector("slab-dirty-slot", &slabDirtySlotDeath),

    // Death harness & negative controls
    Selector("death", &deathHarness),
    Selector("node-death", &nodeDeath),
    Selector("death-negative-control", &deathNegativeControl),
    Selector("death-exits-zero", { fprintf(stderr, "antfarm fatal: private death harness sample\n"); }),
];

void main(string[] args)
{
    auto mode = args.length > 1 ? args[1] : "";
    if (mode == "tracked-torture")
    {
        trackedTorture(args.length > 2 ? args[2].to!size_t : 3000, args.length > 3 ? args[3].to!uint : 23);
        writeln("PASS private tracked torture");
        return;
    }
    if (mode == "cancel-torture")
    {
        cancelTorture(args.length > 2 ? args[2].to!size_t : 3000, args.length > 3 ? args[3].to!uint : 17);
        writeln("PASS private cancellation torture");
        return;
    }
    foreach (sel; selectors)
        if (sel.name == mode) { sel.fn(); return; }

    enum misusePrefix = "root-tracking-misuse:";
    if (mode.length > misusePrefix.length && mode[0 .. misusePrefix.length] == misusePrefix)
    { rootTrackingMisuse(mode[misusePrefix.length .. $]); return; }

    enum nodeDeathPrefix = "node-death:";
    if (mode.length > nodeDeathPrefix.length && mode[0 .. nodeDeathPrefix.length] == nodeDeathPrefix)
    { nodeDeathChild(mode[nodeDeathPrefix.length .. $]); return; }

    if (mode.length >= fatalSamplePrefix.length && mode[0 .. fatalSamplePrefix.length] == fatalSamplePrefix)
    { fatal(mode[fatalSamplePrefix.length .. $]); return; }

    runSuite();
}

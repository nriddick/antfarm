/++
 + Public inbox-node outcome, move-only owner, and request/reply completion
 + wake tests for antfarm.actors.
 +/
module outcomes_test;

import actors_common;
import antfarm;
import antfarm.actors;
import core.atomic;
import core.lifetime : move;
import core.stdc.stdio : fflush, printf, stdout;
import core.stdc.string : memset;
import core.thread : Thread;
import core.time : MonoTime;

// -------------------------------------------------------------------------
// Public inbox-node outcomes (ActorNodeOutcome, fail, cancel)
// -------------------------------------------------------------------------

enum NodeAction : uint { complete, fail, cancel }

struct NodeOutcomeMessage
{
    ActorInboxNode node;
    uint action;
    uint code;
}

struct NodeOutcomeState
{
    shared int* handled;
}

void nodeOutcomeActor(scope ref ActorBorrow!NodeOutcomeState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    while (true)
    {
        auto node = context.popInbox();
        if (node is null) break;
        auto message = cast(NodeOutcomeMessage*) node.payload;
        // Count before the terminal call: after it the sender owns the node
        // and may rewrite the message.
        atomicFetchAdd!(MemoryOrder.rel)(*actor.value.handled, 1);
        immutable action = message.action;
        immutable code = message.code;
        if (action == NodeAction.fail) node.fail(code);
        else if (action == NodeAction.cancel) node.cancel();
        else node.complete();
    }
}

/// One actor, one consumer thread. The test thread is the only sender and
/// the only flusher, so it can read an outcome the moment `available` flips
/// without joining or otherwise synchronizing with the consumer thread.
private final class NodeOutcomeRig
{
    ActorRig rig;
    ActorOwner!NodeOutcomeState owner;
    ActorHandle!NodeOutcomeState handle;
    shared int handled;
    shared int stop;
    Thread consumer;

    this()
    {
        rig = new ActorRig(1, 1, 1, true, false);
        owner = rig.createActor!(NodeOutcomeState, nodeOutcomeActor)(
            NodeOutcomeState(&handled), "node outcome actor creation");
        handle = owner.handle;
        auto job = new BackgroundConsumer(rig.farm, &stop);
        consumer = new Thread(&job.run);
        consumer.start();
    }

    void send(ref NodeOutcomeMessage message, NodeAction action, uint code)
    {
        message.action = action;
        message.code = code;
        check(accepted(handle.send(&message.node)),
            "node outcome interaction accepted");
        rig.runtime.flush(rig.token, 8, DEFAULT_AVG_COST);
    }

    /// Wait for completion by polling `available` on the sending thread
    /// only. The consumer thread is deliberately left running and unjoined.
    void awaitAvailable(ref NodeOutcomeMessage message, MonoTime deadline)
    {
        size_t spins;
        while (!message.node.available)
        {
            if ((++spins & 0xfff) == 0)
            {
                rig.runtime.flush(rig.token, 8, DEFAULT_AVG_COST);
                if (MonoTime.currTime >= deadline)
                    check(false, "node outcome completion timeout");
                Thread.yield();
            }
        }
    }

    void roundTrip(ref NodeOutcomeMessage message, NodeAction action,
            uint code, MonoTime deadline)
    {
        send(message, action, code);
        awaitAvailable(message, deadline);
    }

    void close()
    {
        auto deadline = testDeadline();
        check(owner.requestRetire() == ActorRetireResult.requested,
            "node outcome retirement");
        rig.waitUntil(() => owner.retired, deadline,
            "node outcome retirement timeout", 8, DEFAULT_AVG_COST, true, false);
        atomicStore!(MemoryOrder.rel)(stop, 1);
        consumer.join();
        check(owner.reclaim() == ActorReclaimResult.reclaimed,
            "node outcome reclaim");
        rig.close();
    }
}

private struct NodeStep
{
    NodeAction action;
    uint code;
    ActorNodeOutcome outcome;
    uint expectedCode;
}

private immutable NodeStep[5] nodeSteps = [
    NodeStep(NodeAction.complete, 0, ActorNodeOutcome.completed, 0),
    NodeStep(NodeAction.fail, 7, ActorNodeOutcome.failed, 7),
    NodeStep(NodeAction.cancel, 0, ActorNodeOutcome.cancelled, 0),
    NodeStep(NodeAction.fail, 0, ActorNodeOutcome.failed, 0),
    NodeStep(NodeAction.fail, 0xFF_FFFF, ActorNodeOutcome.failed, 0xFF_FFFF),
];

/// P1 (reuse): every ordered pair of {complete, fail(7), cancel, fail(0),
/// fail(0xFFFFFF)} on one reused node. Each outcome is read on the sender
/// thread straight after `available`, before anything joins the consumer.
///
/// Mutations caught:
///  - complete()/cancel() skip the completion_ write: a failed->completed or
///    failed->cancelled pair shows the stale outcome or code.
///  - cancel()/complete() write the outcome byte but not the whole word
///    (stale code bits survive): the failed(7|0xFFFFFF)->cancelled and
///    ->completed pairs show a nonzero failureCode.
///  - completion_ updated with |= instead of =: any pair whose second step
///    has fewer set bits than its first.
///  - fail() omits the outcome byte when the code is 0: fail(0) reads back
///    as completed.
///  - fail() shifts or masks the code to fewer than 24 bits: the 0xFFFFFF
///    steps read back truncated.
private void testNodeOutcomeTransitions()
{
    auto rig = new NodeOutcomeRig;
    NodeOutcomeMessage message;
    memset(&message, 0xff, message.sizeof);
    message.node.initialize(&message, 0x1234);
    // initialize resets the word even over arbitrary storage contents.
    check(message.node.outcome == ActorNodeOutcome.completed
            && message.node.failureCode == 0,
        "initialize clears the completion word over dirty storage");

    auto deadline = testDeadline(60);
    foreach (first; nodeSteps)
    {
        foreach (second; nodeSteps)
        {
            rig.roundTrip(message, first.action, first.code, deadline);
            check(message.node.outcome == first.outcome
                    && message.node.failureCode == first.expectedCode,
                "first outcome visible after available");
            rig.roundTrip(message, second.action, second.code, deadline);
            check(message.node.outcome == second.outcome
                    && message.node.failureCode == second.expectedCode,
                "second outcome replaces the first, code cleared");
            check(message.node.payload is &message
                    && message.node.tag == 0x1234,
                "outcome publication leaves application fields intact");
        }
    }
    check(atomicLoad!(MemoryOrder.acq)(rig.handled)
            == 2 * nodeSteps.length * nodeSteps.length,
        "every interaction reached the actor exactly once");

    // initialize on a node that last failed resets the word.
    rig.roundTrip(message, NodeAction.fail, 0xFF_FFFF, deadline);
    check(message.node.failureCode == 0xFF_FFFF,
        "failure code staged before re-initialize");
    message.node.initialize(&message, 0x1234);
    // Mutation caught: initialize() leaves completion_ untouched.
    check(message.node.outcome == ActorNodeOutcome.completed
            && message.node.failureCode == 0,
        "initialize clears the completion word of a failed node");

    rig.close();
}

/// P1 (deterministic ordering). The actor thread is parked at
/// `actorNodeBeforeCompletionStore`, which fires after the plain completion_
/// write and before the release store of FREE. In correct code the node is
/// therefore still unavailable while parked. After release the sender sees
/// `available` and must read the new outcome on the sender thread, with no
/// join in between, over a stale outcome left by the previous interaction.
///
/// Mutations caught:
///  - M1: release FREE; hook; completion_ write (the write moved after the
///    release, hook kept between them). The node is available while the
///    actor is parked, so the `!available` check fails deterministically
///    (and the stale outcome would be read if it continued).
///  - M1': hook; release FREE; completion_ write (hook left before FREE).
///    Not deterministic here; caught by the TSan lane of the handoff stress
///    test, where the post-acquire read races the late plain write.
private void testNodeCompletionStoreOrdering(NodeAction staleAction,
        uint staleCode, NodeAction action, uint code,
        ActorNodeOutcome outcome)
{
    auto rig = new NodeOutcomeRig;
    NodeOutcomeMessage message;
    message.node.initialize(&message, 0xa5a5);
    auto deadline = testDeadline(30);

    // Leave a stale, different outcome behind from an earlier interaction.
    rig.roundTrip(message, staleAction, staleCode, deadline);
    check(message.node.outcome != outcome || message.node.failureCode != code,
        "stale outcome differs from the expected outcome");

    armBlockingHook(ActorTestPoint.actorNodeBeforeCompletionStore,
        &message.node);

    rig.send(message, action, code);
    rig.rig.waitUntil(() => atomicLoad!(MemoryOrder.acq)(g_hookArrived) != 0,
        deadline, "actor did not reach the completion-store seam",
        8, DEFAULT_AVG_COST, true, false);
    // The completion word is written but FREE is not yet published.
    foreach (_; 0 .. 1000)
    {
        check(!message.node.available,
            "node published FREE before its completion word (M1)");
        Thread.yield();
    }

    releaseHook();
    rig.awaitAvailable(message, deadline);
    // Read on the sending thread right after the acquire; the consumer
    // thread is still running and has not been joined.
    check(message.node.outcome == outcome
            && message.node.failureCode == code,
        "outcome visible after available, not the stale one");

    disarmHook();
    rig.close();
}

/// P1 (stress). Ping-pong one node through all three terminals with a
/// varying code; the sender reads immediately after observing FREE.
///
/// Mutation caught: M1' (hook; release FREE; completion_ write). The late
/// plain write races the sender's post-acquire read, which TSan reports and
/// which also surfaces as a stale outcome on a fast interleaving.
private void testNodeOutcomeHandoffStress()
{
    auto rig = new NodeOutcomeRig;
    NodeOutcomeMessage message;
    message.node.initialize(&message, 0);
    auto deadline = testDeadline(120);
    enum rounds = 20_000;
    foreach (round; 0 .. rounds)
    {
        immutable action = cast(NodeAction)(round % 3);
        immutable code = action == NodeAction.fail
            ? cast(uint)((round * 2_654_435_761UL) & 0xFF_FFFF) : 0;
        rig.roundTrip(message, action, code, deadline);
        immutable outcome = action == NodeAction.fail
            ? ActorNodeOutcome.failed
            : action == NodeAction.cancel
                ? ActorNodeOutcome.cancelled : ActorNodeOutcome.completed;
        if (message.node.outcome != outcome
                || message.node.failureCode != code)
            check(false, "stress outcome mismatch after available");
    }
    check(atomicLoad!(MemoryOrder.acq)(rig.handled) == rounds,
        "stress interactions each handled once");
    rig.close();
}

void testNodeOutcomes()
{
    testNodeOutcomeTransitions();
    testNodeCompletionStoreOrdering(NodeAction.fail, 7,
        NodeAction.complete, 0, ActorNodeOutcome.completed);
    testNodeCompletionStoreOrdering(NodeAction.cancel, 0,
        NodeAction.fail, 9, ActorNodeOutcome.failed);
    testNodeCompletionStoreOrdering(NodeAction.fail, 7,
        NodeAction.cancel, 0, ActorNodeOutcome.cancelled);
    testNodeCompletionStoreOrdering(NodeAction.cancel, 0,
        NodeAction.fail, 0xFF_FFFF, ActorNodeOutcome.failed);
    testNodeOutcomeHandoffStress();
    printf("actor node outcomes OK\n");
    fflush(stdout);
}

// -------------------------------------------------------------------------
// Move-only actor owners
// -------------------------------------------------------------------------

struct OwnerProbeState
{
    ulong* activations;
}

void ownerProbeActor(scope ref ActorBorrow!OwnerProbeState actor,
        scope ref ActorContext) nothrow @nogc @system
{
    ++*actor.value.activations;
}

void testOwnerMoveOnly()
{
    // Copy and lvalue assignment must not compile: a range algorithm that
    // takes elements by value (owners.all!(o => o.retired)) silently
    // invalidated owners[0] under the old transfer-on-copy owners.
    static assert(!__traits(compiles,
    {
        ActorOwner!OwnerProbeState src;
        ActorOwner!OwnerProbeState dst = src;
    }));
    static assert(!__traits(compiles,
    {
        ActorOwner!OwnerProbeState src;
        ActorOwner!OwnerProbeState dst;
        dst = src;
    }));
    static assert(!__traits(compiles,
    {
        void takesByValue(T)(T taken) {}
        ActorOwner!OwnerProbeState src;
        takesByValue(src);
    }));
    static assert(!__traits(compiles,
    {
        ActorErasedOwner src;
        ActorErasedOwner dst = src;
    }));
    // Transfer is explicit: move into a local or an invalid destination,
    // for both the typed and the erased owner.
    static assert(__traits(compiles,
    {
        ActorOwner!OwnerProbeState src;
        ActorOwner!OwnerProbeState dst = move(src);
        ActorOwner!OwnerProbeState reassigned;
        reassigned = move(src);
        ActorErasedOwner erasedSrc;
        ActorErasedOwner erasedDst = move(erasedSrc);
    }));

    auto rig = new ActorRig();
    scope (exit) rig.close();
    ulong activations;
    auto owner = rig.createActor!(OwnerProbeState, ownerProbeActor)(
        OwnerProbeState(&activations), "move-only owner creation");

    ActorOwner!OwnerProbeState moved = move(owner);
    check(!owner.valid, "move consumes the source owner");
    check(moved.valid, "moved-into owner stays valid");
    check(!moved.retired, "moved owner still addresses its actor");

    auto handle = moved.handle;
    check(handle.wake() == ActorWakeResult.queued,
        "wake through the moved owner's handle");
    auto deadline = testDeadline();
    rig.waitUntil(() => activations != 0, deadline,
        "move-only owner activation timeout");
    check(moved.requestRetire() == ActorRetireResult.requested,
        "retire through a moved owner");
    rig.drainRetired(moved, deadline, "move-only owner retirement timeout");
    check(moved.reclaim() == ActorReclaimResult.reclaimed,
        "reclaim through a moved owner");
    printf("actor move-only owners OK\n");
    fflush(stdout);
}

// -------------------------------------------------------------------------
// Request/reply completion with an integrated sender wake
// -------------------------------------------------------------------------

private struct RequestReplyResult
{
    int roundsDone;
    int errors;
    int activationsWithoutReply;
    uint wakeResults; // bitmask of the wake results the replier observed
}

private struct RequestReplySenderState
{
    RequestReplyMessage* message;
    ActorHandle!RequestReplyReplierState replier;
    RequestReplyResult* output;
}

private struct RequestReplyReplierState
{
    RequestReplyResult* output;
}

private struct RequestReplyMessage
{
    ActorInboxNode node;
    ActorHandle!RequestReplySenderState sender;
    long request;
    long reply;
    int sentSeen;
    ActorNodeOutcome expected;
}

private void requestReplySender(
        scope ref ActorBorrow!RequestReplySenderState actor,
        scope ref ActorContext) nothrow @nogc @system
{
    RequestReplyMessage* message = actor.value.message;
    RequestReplyResult* output = actor.value.output;
    if (!message.sentSeen)
    {
        immutable result = actor.value.replier.send(&message.node);
        if (result == ActorSendResult.queued
                || result == ActorSendResult.coalesced)
            message.sentSeen = 1;
        else
            ++output.errors;
        // No republish: every later activation of this actor must come
        // from the replier's completeAndWake/failAndWake/cancelAndWake.
        return;
    }
    if (!message.node.available)
    {
        ++output.activationsWithoutReply;
        return;
    }
    if (message.node.outcome != message.expected)
        ++output.errors;
    else if (message.expected == ActorNodeOutcome.completed
            && message.reply != message.request + 1)
        ++output.errors;
    else if (message.expected == ActorNodeOutcome.failed
            && message.node.failureCode != 7)
        ++output.errors;
    message.sentSeen = 0;
    ++output.roundsDone;
}

private void requestReplyReplier(
        scope ref ActorBorrow!RequestReplyReplierState actor,
        scope ref ActorContext context) nothrow @nogc @system
{
    auto node = context.popInbox();
    if (node is null) return;
    RequestReplyMessage* message = node.payloadAs!RequestReplyMessage;
    ActorWakeResult woken;
    final switch (message.expected)
    {
    case ActorNodeOutcome.completed:
        message.reply = message.request + 1;
        woken = node.completeAndWake(message.sender);
        break;
    case ActorNodeOutcome.failed:
        woken = node.failAndWake(message.sender, 7);
        break;
    case ActorNodeOutcome.cancelled:
        woken = node.cancelAndWake(message.sender);
        break;
    }
    actor.value.output.wakeResults |= 1U << woken;
}

void testRequestReplyWake()
{
    // The completion-with-wake variants accept both handle forms and
    // reject types that are not actor handles.
    static assert(__traits(compiles,
    {
        RequestReplyMessage message;
        ActorHandle!RequestReplySenderState handle;
        message.node.completeAndWake(handle);
        message.node.completeAndWake(handle.erased);
        message.node.failAndWake(handle, 1);
        message.node.failAndWake(handle.erased, 1);
        message.node.cancelAndWake(handle);
        message.node.cancelAndWake(handle.erased);
    }));
    static assert(!__traits(compiles,
    {
        struct NotAHandle { void wake() {} }
        RequestReplyMessage message;
        NotAHandle notAHandle;
        message.node.completeAndWake(notAHandle);
    }));

    auto rig = new ActorRig(2);
    scope (exit) rig.close();

    RequestReplyResult output;
    RequestReplyMessage message;
    message.node.initialize(&message, 0);
    auto replierOwner = rig.createActor!(RequestReplyReplierState,
        requestReplyReplier)(RequestReplyReplierState(&output),
            "request/reply actor creation");
    auto senderOwner = rig.createActor!(RequestReplySenderState,
        requestReplySender)(
            RequestReplySenderState(&message, replierOwner.handle, &output),
            "request/reply actor creation");
    message.sender = senderOwner.handle;
    auto senderHandle = senderOwner.handle;

    immutable long[3] requests = [41, -1, 0];
    immutable ActorNodeOutcome[3] outcomes = [
        ActorNodeOutcome.completed, ActorNodeOutcome.failed,
        ActorNodeOutcome.cancelled];
    foreach (round; 0 .. 3)
    {
        message.node.initialize(&message, cast(ulong) round);
        message.request = requests[round];
        message.expected = outcomes[round];
        check(senderHandle.wake() == ActorWakeResult.queued,
            "request/reply round wake");
        rig.waitUntil(() => output.roundsDone != round, testDeadline(),
            "request/reply round timeout");
    }
    check(output.errors == 0, "request/reply outcomes and replies");
    check(output.activationsWithoutReply == 0,
        "completeAndWake scheduled the sender only after completion");
    check(output.wakeResults == 1U << ActorWakeResult.queued,
        "request/reply wake results");

    check(replierOwner.requestRetire() == ActorRetireResult.requested,
        "request/reply replier retirement");
    check(senderOwner.requestRetire() == ActorRetireResult.requested,
        "request/reply sender retirement");
    rig.waitUntil(() => replierOwner.retired && senderOwner.retired,
        testDeadline(), "request/reply retirement timeout");
    check(replierOwner.reclaim() == ActorReclaimResult.reclaimed,
        "request/reply replier reclaim");
    check(senderOwner.reclaim() == ActorReclaimResult.reclaimed,
        "request/reply sender reclaim");
    printf("actor request/reply completeAndWake OK\n");
    fflush(stdout);
}

# Run actors on a FarmHost

`FarmHost` (`import threadpool.host;`) owns what every actor program needs
around its actors:
- one Farm sized for its participants;
- the calling thread's producer `Token`;
- pool workers that consume the Farm;
- the runtimes and parks it creates;
- a progress loop with an opt-in deadline;
- the documented shutdown order.

A `std.concurrency` port needs three lines of setup and a teardown guard.
The module lives in the threadpool package, which depends on `antfarm`;
`import threadpool;` re-exports it.

## Setup

```d
import antfarm.actors;
import threadpool.host;
import std.stdio : writeln;

struct Counter { long total; }

void add(scope ref ActorBorrow!Counter actor, scope ref ActorContext context)
    nothrow @nogc @system
{
    for (auto node = context.popInbox(); node !is null; node = context.popInbox())
    {
        actor.value.total += *node.payloadAs!long;
        node.complete();
    }
}

void main()
{
    auto host = new FarmHost(2);    // two workers in one LLC
    scope (exit) host.closeOrAbandon();

    auto runtime = host.createRuntime(1);
    auto owner = runtime.createActor!(Counter, add)(Counter(0));
    long value = 5;
    ActorInboxNode node;
    node.initialize(&value, 0);
    owner.handle.send(&node);
    host.waitUntil(() => node.available); // "receive"
    host.retire(owner);                   // "join"
    writeln(host.summary());
}
```

Build it with `-Ithreadpool/source` beside `-I.`, as every program in
[examples/](../../examples/README.md) does.

| std.concurrency | FarmHost |
| --- | --- |
| `spawn` | `host.createRuntime` (or `createPark`), then `createActor` |
| `send` | `handle.send(&node)` with a caller-owned `ActorInboxNode` |
| `receive` | `host.waitUntil(() => node.available)` |
| join, thread exit | `host.retire(owners...)`, then `close()` |

Use `scope (exit) host.closeOrAbandon();`.
The exit guard always tries ordered teardown. If `close()` throws,
`closeOrAbandon()` stops the consumers with `abandon()` before the error
propagates. This also covers normal return with undrained work. Pool workers
are non-daemon threads, so a host with workers that is neither closed nor
abandoned hangs process exit.

## Placement

`FarmHost.resolve(options)` returns the worker selection that the
constructor will start, as a `PoolResolution`: each selected group's CPUs
are accepted as its set, with its worker count beside it
(`resolution.sets`), every other CPU that passed the `options.pool` filters
is `Reject.notSelected`, and each physical group reports its `candidates`
beside its `accepted` and `workers` counts. It changes nothing, but it does warm topology
discovery (which freezes the OS scope), including when it throws
`FarmHostResolveException`. Call it once before concurrent construction or
resolve calls: that first discovery is an unlocked setup operation. On Linux
a racing first call is benign; on Windows it can spuriously refuse the
caller with `outsideOsScope`.

A live host reports the same selection, now with every worker's start state,
as `host.resolution` (the pool's own `pool.resolution`), and the caller's
confine or pin set as `host.callerCpus`. `host.summary()` prints workers,
caller placement, Farm participants and sizing in one line, and
`host.toString` adds every compromise note and the resolution summary.
The defaults are:

- **One physical group.** Workers come from the accepted LLC with the most
  accepted CPUs. The host never spills into another group: asking for more
  workers than the group has is a `FarmHostResolveException` that names `span`.
- **Cores, not SMT siblings.** `skipSmtSiblings` is on in
  `defaultHostPoolOptions`, so a group's set is one CPU per core.
- **Fewer workers than CPUs.** With `autoWorkers`, a set of one or two CPUs
  is fully staffed and a larger one leaves one CPU in eight, and at least
  one, without a worker. An explicit `workers` count may fill a set;
  `host.toString` then notes that the group has no unstaffed processor.
- **Workers are not pinned.** `options.pool.placement` is
  `WorkerPlacement.automatic`: on a machine where the process can reach one
  physical group the workers run unconfined (`free`), and the CPU filters
  then decide how many workers there are and nothing else; with several
  groups each worker gets a hard affinity mask over its group's set
  (`group`). `pin` gives each worker one CPU, as before 2.2.2. A worker
  belongs to its group whatever the placement: it consumes that group's Farm
  and `home!T` names that group. See
  [where workers run](../../threadpool/README.md#where-workers-run).
- **Caller confined** (`CallerPlacement.confine`). The constructing thread's
  affinity is restricted to the home group's CPUs, SMT siblings included: it
  is one more thread in the group, and the CPU the automatic count leaves
  unstaffed is what it runs on. Set `callerCounted = true` when the calling
  thread is busy and should count against the home group's automatic worker
  budget (spawning one fewer home worker, leaving the unstaffed CPU free for
  the OS and other threads). `close()` and `abandon()` restore the
  previous affinity. Threads the caller creates meanwhile inherit the
  confined mask on Linux; the pool's own workers do not.
  `CallerPlacement.pin` uses one CPU instead: the home set's last, taken out
  of the set when the workers are masked or pinned. Under `free` nothing
  keeps workers off it, which `host.toString` notes.
  `CallerPlacement.unchanged` leaves the caller alone and notes it as an
  external participant.
- **`workers == 0`** starts no pool. The calling thread is the only consumer.

`HostGroups.only(g)` pins the choice to one group.

## Scaling across groups

Everything about a second LLC group, the cost of crossing one, the host
loop against a hand-written consumer loop and the child-batch tuning is on
its own page: [scaling across groups](scaling-groups.md). In short: with
`FarmHostOptions.groups = HostGroups.all()` (or `HostGroups.all(home)` to keep
the caller in a chosen group) every group supplies workers, and `farmPerGroup`
gives each group its own Farm, with `createRuntime` and `createPark` taking the
group a runtime or park runs on. Opt into `allowCrossGroupSteal` (with
`farmPerGroup`) when an idle group's workers should temporarily subscribe to
and drain a busy remote group's Farm, unsubscribing immediately on leave.

## Progress and waking

Work advances only while the control thread (the one that constructed the
host) is inside `step` or `waitUntil`, or while a holder of an extra token from
`registerProducer` flushes. The host has no background emitter. Actor callbacks
and other threads may `send` and `wake`, but someone still has to flush or
pump.

`step()` does the following, in order:
1. Flushes every host runtime and pumps every host park and attachment, in
   rounds. It stops after a round publishes nothing, or after
   `FarmHostOptions.maxEmitRounds` rounds (default **16**, must be positive).
2. Wakes parked workers, even if nothing was published, to request consumption
   and reclamation progress.
3. Consumes once on the caller's view, or yields when there is no caller view.

`waitUntil(done)` runs `done()` before every step, so the predicate is the
place to drain `takeOutcome`. Neither call ever infers idle from a zero flush,
pump or `consumeNext`.

Each round visits every emitter in registration order (host-owned emitters,
then `HostAttachment`s, the control-thread emitters registered with
`attach`; the `GroupAttachment`s of `FarmHostOptions.attachments` are
worker-loop participants, not emitters), including emitters that returned
zero in an earlier round.
This batches publications before a wake without draining one busy emitter
indefinitely. The bound counts rounds, not tables or elapsed time: a park may
publish several pending child tables per pump and a runtime flushes up to four
times per visit. Attachments must return promptly, including on backpressure,
and must report the number of items they actually published. An attachment may
be called several times in one step. Set `maxEmitRounds = 1` for the previous
single-round behavior or when the control thread must check outcomes and
deadlines more frequently. `flush`, `pump` and `publish` retain their individual
publication/wake behavior.

Idle workers park by default (`WorkerIdle.park`, `idleTimeout = 1.msecs`).
The host's own wrappers wake them as soon as they publish: `step`, `flush`,
`pump`, `publish!op` and park pumps, including child-only publications.
Publications through the raw token (`runtime.flush(host.token)`) skip the
wake and are picked up within `idleTimeout`, or call `host.wake()`.
`idleTimeout = Duration.max` parks until woken, so raw-token users must then
call `wake()`. `WorkerIdle.spin` never parks and burns every worker's CPU
for the host's life. `wake()` may be called from any thread while the host is
open. It may overlap `close()`, `abandon()` or a worker-failure shutdown:
teardown stores a non-open state and waits for in-flight wakes before
stopping the pool.

A worker can park while another worker still runs a callback in an epoch it
holds. Completing that callback does not itself wake the parked worker to
release its reference. A full ring can therefore refuse publication even
after all callbacks finish. Keep calling `step()` on publication backpressure:
each step requests another worker poll, including when no emitter publishes.
One wake or a fixed number of polls before the peer finishes is insufficient.
Raw `host.farm.write` loops must wake after accepted writes and call `step()`
before retrying refused writes. `step()` respects `callerConsumes = false`;
it does not run callbacks on that caller. This progress guarantee requires the
control thread to keep stepping and callbacks eventually to return.

## Deadlines and failures

`FarmHostOptions.waitTimeout` (default `Duration.max`: none) starts a fresh
deadline on each `waitUntil`. When it expires, `FarmHostTimeout` is thrown and
the host stays open with its consumers running. Escalate, for example with
`requestRetire(ActorRetireMode.cancel)` or `park.cancelAll()`, and wait again,
or `abandon()`. A worker failure, such as an `assert` in a callback in a debug
build, surfaces as `FarmHostFailed` from the next `step` or `waitUntil`. The
host is then `failed`, and only `close()` (which acts as `abandon()`) remains.
After `FarmHostFailed`, the caller stays confined until `close()` or
`abandon()` restores affinity.

`FarmHostFailed.workerFailures` contains owned diagnostic snapshots, so an
assertion's thread-local error object is never used after its worker exits.
The Error/Exception distinction is preserved; the original subclass, chain
and stack trace are not. See the [worker failure capture contract](../design/threadpool.md#managed-worker-hooks)
for message/file limits and `sourceType`/`truncated` fields.

## Teardown

`close()` first checks, with no side effects:
- every runtime is `quiescent`;
- every park has `live == 0`;
- every attachment is drained;
- no extra producer is outstanding;
- the control token is still in `host.token`, not moved out.

If any check fails, it throws and the host stays usable: drain and call it
again. Otherwise it performs the canonical
[shutdown order](../reference/actor-lifecycle.md#shutdown-order), finishing
attachments and restoring caller affinity as part of teardown.

`abandon()` stops the consumers, restores affinity and leaks everything that
did not drain. After `abandon()` or a failed host, call `leak()` on any
`ActorOwner` you cannot reclaim. Otherwise an assertion build prints a
"dropped without reclaim" diagnostic when the owner goes out of scope,
including while `FarmHostFailed` unwinds.

Join every thread that may call `requestCancel` on a host park before
`close()`. The host cannot see those threads. Views subscribed outside the
host (`FarmSizing.extraConsumers`) must unsubscribe first as well.

## Composing layers on one pool

The process owns one `CacheAwarePool`, wrapped by a `GroupHost`. A `FarmHost`
with workers runs on a `GroupHost` (`host.groupHost`), and a standalone
`Dispatcher.start()` starts its own `GroupHost`. Starting a second host with
workers—or calling `Dispatcher.start()` beside a live `FarmHost` or
`GroupHost`—is rejected with an exception, leaving the running one alone.
(`FarmHost` with `workers == 0` starts no pool and can coexist with any of
them.)

To share that single worker pool across the fork-join dispatcher, Fibers, and
bare payloads or actors, attach the layers to one `GroupHost` (or `FarmHost`)
via `GroupHostOptions.attachments` / `FarmHostOptions.attachments` before
starting it:

```d
import threadpool;
import forkjoin;
import ant_fibers;

Dispatcher d;
auto domain = new FiberDomain(FiberDomainOptions.init); // caller is Director
auto fibers = new FiberGroups(domain);

GroupHostOptions o;
o.groups = HostGroups.all();
o.farmPerGroup = true;
o.farm.extraSmallProducers = 1;            // dispatcher's shared submit token
o.attachments = [d.attachment(DispatcherOptions.perGroup()), fibers.attachment];

auto host = new GroupHost(o);
scope (exit) host.close();
d.start(host);                             // caller enters as participant 0
scope (exit) d.stop();                     // drains fork-join roots before host.close()

// Use forkJoinFor/forkJoinReduce/runRoot and fibers.spawn(...) on the same pool.
// Drain and retire `domain` (beginShutdown, wait for drained, retire) before host.close().
```

- **With a `FarmHost`:** put the same `GroupAttachment`s in
  `FarmHostOptions.attachments` (setting `farm.extraSmallProducers >= 1` when
  attaching `Dispatcher`), construct the `FarmHost`, and call
  `d.start(host.groupHost)` on the control thread. Stop the dispatcher and
  drain/retire the Fiber domain before `host.close()` or `host.closeOrAbandon()`.
- **Control-thread-driven Fibers on a `FarmHost`:** if the control thread
  already drives `host.step()` and you only need one lane without worker-side
  timers or `serviceThreads` retirement, use
  `ant_fibers.host.attachFiberDomain(host, new FiberDomain(host.farm))` instead
  ([examples/fiber_cancel_at.d](../../examples/fiber_cancel_at.d)). Put
  `FiberGroups.attachment` in `FarmHostOptions.attachments` whenever you want
  pool workers to serve timers, `serviceThreads` retirement, or one lane per
  group with `farmPerGroup`
  ([ant_fibers/README.md](../../ant_fibers/README.md#run-on-a-grouphost)).

## Parallel regions

Blocking loops run on the fork-join dispatcher (`forkJoinFor`,
`forkJoinReduce` in [forkjoin](../../forkjoin/README.md#loops-and-reductions)),
whose join never blocks a worker. For an asynchronous Farm region on the
host's Farm, pass `host.parallelOptions(options)` to `parallelFor` so every
accepted write wakes parked workers, then drive it with `step()` until the
handle reports completion; keep the host alive through completion. See
[parallel loops](parallel-loops.md) for ranges and grain sizing.

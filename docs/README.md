# Ant Farm documentation

This is the map of the repository's documentation and the canonical owner of
each rule. Each rule is stated in full in exactly one place; other pages
summarize it and link. Update the owner first, then the pages that link to it.

New here? Keep [Using Ant Farm well](guide/using-it-well.md) open while you
read: it collects the correctness and performance rules on one page and links
each to its owner.

## Run something

Start with the first program, then follow these steps. Each step pairs a
program with its owning page; leave the path as soon as the layer fits your
workload. Words you will meet: a **Farm** is the shared ring (the "ring" in
the three rules); a **token** is a producer's registration on a Farm and a
**view** a consumer's cursor on it; an **LLC group** is the set of CPUs
sharing one last-level cache, and a **GroupHost** owns the pinned worker pool
and one Farm per group; **attachments** are what a host runs on its workers
(the fork-join dispatcher, Fibers, a `FarmHost`'s actor consumers); the
**Director** is the pool's one policy owner and, for Fibers, the thread that
constructed a domain; a **lane** is a Fiber domain's publication queue onto
one Farm.

1. **See it work (5 min).** Run the [first program](guide/quickstart.md#first-program):
   a reduction on every core through the fork-join dispatcher.
2. **See the ring (10 min).** Run [the one-thread payload program](guide/quickstart.md#what-the-dispatcher-does-for-you-the-raw-ring-one-thread)
   and read the [quickstart model](guide/quickstart.md#what-just-happened):
   token, published count, cursor, and your own completion counter. This is
   what every layer above it does underneath.
3. **Host plumbing (10 min).** Run [public_service.d](../examples/public_service.d)
   with `2` workers using the [quickstart](guide/quickstart.md#run-the-public-service),
   then read [FarmHost setup](guide/hosting.md#setup).
4. **Pick a representation (15 min).** The default per shape is one sentence
   above the table in [choosing-work.md](guide/choosing-work.md); the table
   carries the exceptions.
5. **Use that layer.** Public identities: [public_service.d](../examples/public_service.d)
   and [public_wave.d](../examples/public_wave.d), then [public actors](guide/public-actors.md)
   and the [hazards table](reference/actor-lifecycle.md#ranked-misuse-hazards).
   Private trees: [private_tree.d](../examples/private_tree.d) and
   [request_deadline.d](../examples/request_deadline.d), then
   [private actors](guide/private-actors.md) and [outcomes](guide/outcomes-and-cancellation.md).
   Fork-join trees and loops: [forkjoin_fib.d](../forkjoin/examples/forkjoin_fib.d), then
   [the fork-join README](../forkjoin/README.md).
   Fibers: [hello_fibers.d](../ant_fibers/examples/hello_fibers.d) on one
   thread, then [Fibers on a GroupHost](../ant_fibers/README.md#run-on-a-grouphost)
   for the pool, and [handles, joins, and cancellation](../ant_fibers/README.md#handles-joins-and-cancellation).
   Files through the libuv loop thread: [load_assets.d](../ant_uv/examples/load_assets.d),
   then [loading files](guide/loading-files.md) and the [ant_uv README](../ant_uv/README.md).
6. **Size it.** Read [Sizing one Farm](../ARCHITECTURE.md#sizing-one-farm) and
   [work-cost hints](guide/sizing-and-allocation.md#work-cost-hints); for a
   second LLC group, [scaling across groups](guide/scaling-groups.md).
   The [usage rules](guide/using-it-well.md) collect the checks to remember.
7. **Run the example for your shape** from the table in
   [examples/README.md](../examples/README.md) with `dub run --single`.
   The correctness gate is a contributor's step: [CONTRIBUTING.md](../CONTRIBUTING.md).

For contribution, start with [CONTRIBUTING.md](../CONTRIBUTING.md), then
[ARCHITECTURE.md](../ARCHITECTURE.md) and [SPEC.md](../SPEC.md).

## Guides

| Page | Read it to |
| --- | --- |
| [quickstart.md](guide/quickstart.md) | run the first program on the dispatcher, see the same sum on the raw ring, then a public service on pinned workers |
| [using-it-well.md](guide/using-it-well.md) | check correctness and tuning rules before building on the Farm |
| [hosting.md](guide/hosting.md) | run actors on a `FarmHost`: setup, placement, waiting, teardown, composing layers on one pool |
| [scaling-groups.md](guide/scaling-groups.md) | cross a second LLC group: what it costs, `GroupHost`, the host loop against a hand-written one, tuning cheap work |
| [choosing-work.md](guide/choosing-work.md) | pick payload, public actor, actor wave, private hierarchy, fork-join tree, or Fiber |
| [parallel-loops.md](guide/parallel-loops.md) | compose ranges, choose grains, and join parallel regions |
| [public-actors.md](guide/public-actors.md) | create, address, wake, retire and reclaim public actors and waves |
| [private-actors.md](guide/private-actors.md) | own a private root tree: roots, cohorts, dispatch, retirement |
| [private-results-and-waits.md](guide/private-results-and-waits.md) | result ports, subsets, continuations, `waitChildren`, folds |
| [outcomes-and-cancellation.md](guide/outcomes-and-cancellation.md) | domain failures, tracked roots, deadlines, cooperative cancellation |
| [sizing-and-allocation.md](guide/sizing-and-allocation.md) | choose quotas, batches, work-cost hints, allocators, and slabs |
| [loading-files.md](guide/loading-files.md) | load files through the `ant_uv` loop thread: a resource manager at tick start, where the bytes live, and a worker Fiber's own load |

## Reference and design

| Page | Read it to |
| --- | --- |
| [reference/README.md](reference/README.md) | find the source symbol or generated reference for an API entry |
| [reference/actor-lifecycle.md](reference/actor-lifecycle.md) | get the shared authority, completion, storage, drain and shutdown contracts |
| [design/public-actor-ordering.md](design/public-actor-ordering.md) | see why public activation and wave completion are ordered the way they are |
| [design/private-actor-ordering.md](design/private-actor-ordering.md) | see the private join, outcome and cancellation proof chains |
| [design/private-actor-layout.md](design/private-actor-layout.md) | see the Entry/Service/cohort layout invariants and slab reuse proof |
| [design/farm-ordering.md](design/farm-ordering.md) | see the Farm subscription/reclamation ordering audit and its TSan lanes |
| [design/farm-live-lifecycle.md](design/farm-live-lifecycle.md) | see why the per-epoch `Live` bit replaced `Sub0`, how the subscribe scan was chosen, and what the audit's schedules and ablations established |
| [design/c-abi.md](design/c-abi.md) | build and use the C/C++ ABI, runtime-free core/public actors and optional non-Fiber worker host |
| [design/threadpool.md](design/threadpool.md) | get the topology, worker, Director, registry and OS-backend contracts |
| [design/c-dispatcher.md](design/c-dispatcher.md) | use C continuation nodes, callback ranges and GroupHost; own their completion and teardown |
| [design/forkjoin.md](design/forkjoin.md) | get the fork-join dispatcher's frame, deque, parking and admission contracts, and what the benchmarks found |
| [design/coroutine-replacement.md](design/coroutine-replacement.md) | review the measured deque experiment and proposed druntime/async-I/O coroutine tiers |
| [design/ant_fibers.md](design/ant_fibers.md) | get the Fiber scheduler model and synchronization invariants |
| [design/event-loop.md](design/event-loop.md) | see the 2.2.x design of one libuv loop thread beside the pool: the slot ring, the loop thread and its placement, credits, cancellation, completion delivery and close, where the implementation departed from the plan, the UDP sockets of 2.2.0 (section 9), the `@safe` surface and its trusted contract (9.12) and the TCP streams of 2.2.1 (section 10) |
| [design/fiber-c-abi.md](design/fiber-c-abi.md) | see which Fiber functionality should cross the C ABI, its shape there (status-returning waits, value handles, bodies cleared at retirement) and the reload rule for a hot-swapped module |
| [design/c-abi-2.md](design/c-abi-2.md) | see C ABI 2, built in part: what ABI 1 cannot absorb (option structures that negotiate their version, one generated function table for modules, a D `Error` aborting at every export), the additions per header and which are built, the migration from ABI 1 and the validation plan |
| [design/c-abi-2-onboarding.md](design/c-abi-2-onboarding.md) | read the onboarding guide for ABI 2: archives, build and link, a host with workers, actors and parks, the `af_api` module table (shipped; Fibers proposed), thread rules, failures and teardown |
| [../ant_uv/README.md](../ant_uv/README.md) | use `ant_uv`: create the loop, submit file and timer requests, open UDP sockets and TCP streams, use the `@safe` surface, wait from Fibers, cancel and close |

## Development

| Page | Read it to |
| --- | --- |
| [development/testing.md](development/testing.md) | run and understand the local correctness lanes and their limits |
| [development/agent-workflow.md](development/agent-workflow.md) | follow the CyDo agent process for local iteration and the push gate |
| [development/readfile-allocator-after-close-2026-11-02](development/readfile-allocator-after-close-2026-11-02/README.md) | see when an abandoned `readFile` still calls its allocator after `UvLoop.close` returns, how that was reproduced, and what a stop check would change |
| [development/libuv-sqpoll-wakeup-2026-11-04](development/libuv-sqpoll-wakeup-2026-11-04/README.md) | see the lost SQPOLL wakeup in libuv 1.53.0's io_uring submit path: the reproduction, the patch, and the issue and pull request upstream |
| [../tools/perf/README.md](../tools/perf/README.md) | run a benchmark and the committed-ref performance report |
| [../PERFORMANCE.md](../PERFORMANCE.md) | find the measured numbers, method, and tuning guide |
| [performance/archive-2026-10-20.md](performance/archive-2026-10-20.md) | inspect the superseded Ryzen 5500 / Intel 12700H tables and 1.9 optimization reports |

## Canonical ownership

| Topic | Owner |
| --- | --- |
| Farm algorithm, table layout, callbacks and memory-order contract | [SPEC.md](../SPEC.md) |
| Layers, sizing formulas and entries per quota | [ARCHITECTURE.md](../ARCHITECTURE.md) |
| Work-representation and public/private actor choice | [guide/choosing-work.md](guide/choosing-work.md) |
| Parallel loop API, range ownership and completion proof; blocking loops point to fork-join | [guide/parallel-loops.md](guide/parallel-loops.md) |
| First payload and the initial producer/consumer/actor model | [guide/quickstart.md](guide/quickstart.md) |
| Runnable actor programs and their commands | [examples/README.md](../examples/README.md) |
| FarmHost setup, placement, idle and wake, control-thread rule, close and abandon | [guide/hosting.md](guide/hosting.md) |
| Structuring across LLC groups: consumers per group, one-way cross-group publication, Farms as channels | [guide/scaling-groups.md](guide/scaling-groups.md#several-physical-groups) |
| Actor API topic index and the generated reference command | [reference/README.md](reference/README.md) |
| Actor authority, completion, storage, drain and shutdown contracts shared by both models | [reference/actor-lifecycle.md](reference/actor-lifecycle.md) |
| Public actor creation, inbox, retirement and wave API | [guide/public-actors.md](guide/public-actors.md) |
| Private roots, cohorts, dispatch and retirement API | [guide/private-actors.md](guide/private-actors.md) |
| Private result ports, subsets, continuations and folds | [guide/private-results-and-waits.md](guide/private-results-and-waits.md) |
| Domain failure, outcomes, deadlines and cancellation | [guide/outcomes-and-cancellation.md](guide/outcomes-and-cancellation.md) |
| Farm and actor sizing decisions, tiers, batches, work-cost hints, allocators and slabs | [guide/sizing-and-allocation.md](guide/sizing-and-allocation.md) |
| Public actor and wave memory-order proofs | [design/public-actor-ordering.md](design/public-actor-ordering.md) |
| Private join, outcome and cancellation proofs | [design/private-actor-ordering.md](design/private-actor-ordering.md) |
| Private Entry/Service/cohort layout and slab reuse proof | [design/private-actor-layout.md](design/private-actor-layout.md) |
| The local correctness gate and its lanes | [development/testing.md](development/testing.md) |
| The push gate | [CONTRIBUTING.md](../CONTRIBUTING.md#the-push-gate) |
| CyDo agent session routing and local iteration | [development/agent-workflow.md](development/agent-workflow.md) |
| Farm ordering audit and real-atomic TSan lanes | [design/farm-ordering.md](design/farm-ordering.md) |
| Farm `Live` lifecycle design record, subscribe scan evidence and open obligations | [design/farm-live-lifecycle.md](design/farm-live-lifecycle.md) |
| C ABI 1 headers, build and runtime separation | [design/c-abi.md](design/c-abi.md) |
| Threadpool topology, worker and Director contracts | [design/threadpool.md](design/threadpool.md) |
| Fiber scheduler model and invariants | [design/ant_fibers.md](design/ant_fibers.md) |
| Fibers across the C ABI, a sketch | [design/fiber-c-abi.md](design/fiber-c-abi.md) |
| C ABI 2: version negotiation, the two locks, the module table, migration | [design/c-abi-2.md](design/c-abi-2.md) |
| Onboarding to C ABI 2 | [design/c-abi-2-onboarding.md](design/c-abi-2-onboarding.md) |
| Event loop beside the worker pool (libuv) design and release plan | [design/event-loop.md](design/event-loop.md) |
| `ant_uv` request, completion, cancellation, close and `readFile` allocation contracts | [ant_uv/README.md](../ant_uv/README.md) |
| Loading files through the loop: the load, use and unload pattern and the choice of allocator | [guide/loading-files.md](guide/loading-files.md) |
| Test suites (`tests/farm`, `tests/actors`, `tests/private`, `tests/threadpool`, `tests/ant_fibers`) | [development/testing.md](development/testing.md), and a suite's README where it has one |
| Benchmark harness and optimization gate | [tools/perf/README.md](../tools/perf/README.md) |
| What changed in each candidate and its compatibility notes | [CHANGELOG.md](../CHANGELOG.md) (current `2.2.x` and latest `2.1.1`), [releases/](releases/) ([2.1.0](releases/2.1.md), [2.0.0](releases/2.0.md), [1.9.x](releases/1.9.md), [1.8.x](releases/1.8.md), [1.7 and earlier](releases/1.7-and-earlier.md)) |
| Remaining and deferred work | [ROADMAP.md](../ROADMAP.md) |
| Threadpool (with FarmHost) and Fibers package entries | [threadpool/README.md](../threadpool/README.md), [ant_fibers/README.md](../ant_fibers/README.md) |

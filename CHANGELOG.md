# Changelog

Older release notes are in [docs/releases/](docs/releases/):
[2.1.0](docs/releases/2.1.md), [2.0.0](docs/releases/2.0.md),
[1.9.x](docs/releases/1.9.md), [1.8.x](docs/releases/1.8.md), and
[1.7 and earlier](docs/releases/1.7-and-earlier.md).

## 2.2.2 — 2026-12-02

First tagged release since `2.1.1`, incorporating the `2.2.0` and `2.2.1`
development checkpoints below (`antfarm.ring`, `ant_uv` with io_uring file
operations, UDP sockets, TCP streams, and the `@safe` surface; C ABI 2 with
version-negotiated option structs and the generated `af_api` module table).
In `2.2.2` itself: the mimalloc pin moves to v3.7.0 with an optional second
`MI_SECURE=CHECKED` instance (`antfarm.secure_allocation`) for `ant_uv`
network memory; the threadpool changes incompatibly to cache-grouped
interchangeable workers (`WorkerPlacement`, P/E axis removed, `expect` +
precise parks replacing `cadence`, `perfRank`, worker OS TIDs,
`HostGroups.all(home)`, `callerCounted`, opt-in cross-group stealing);
`ConsumerView.subscribe` accepts an optional `preferredId`; C ABI 2 adds
`af_view_claimed_runs`, runtime-free `--shared` core libraries, pkg-config /
CMake / native link metadata, pre-C11 MSVC layout assertions, and diagnostic
C++ exceptions; the large test suites are split by subject alongside a
7-pillar `fast_perf.py` smoke runner; and root `CITATION.cff` is added.

Opened 2026-11-20 on `2.2.2-progress`, from `2.2.1-progress` at `7c39b60`.

- mimalloc: the `third_party/mimalloc` pin moves from v3.5.3 to v3.7.0
  (`1ed67b51`). Every build path, the actor suite's `mi_version()`
  assertion (now 30700), the perf gate's version check and the guides
  follow; dated performance records keep their 3.5.3 labels. The four
  `mi_option` ordinals actor_churn prints are unchanged. v3.7.0 brings the
  heap-destroy fixes of 3.6.0 and the `MI_SECURE_NO_STATIC_GUARD` option
  (mimalloc#1474), which lets a secure build coexist with the D garbage
  collector. It is slower on actor_churn: against 3.5.3, same source,
  paired rounds on the Ryzen 9 5900XT (LDC 1.43 `-O2 -release`, 34 cells
  at 0 and 6 consumers, 5 rounds, none contaminated), most cells change
  by -0.2% to -4.5%, subset-whole by -4.5% to -8.2%, tree, tree-wait and
  tree-cancel by +0.3% to +3.2%; the worst cells, rerun on an idle host,
  repeat within a point. The 3.6.1 evaluation of 2026-11-01 measured
  within 1.5% of 3.5.3, so the cost appears to postdate 3.6.1 (not
  bisected). PERFORMANCE.md still reports 3.5.3.
- mimalloc: an optional secure instance for network memory.
  `antfarm.secure_allocation` (`secureAllocateAligned64`, `secureMalloc`,
  `secureCalloc`, `secureRealloc`, `secureFree`, `secureOwns`, ...) is the C
  runtime by default; with `AntfarmMimallocSecure` (Dub configuration
  `mimalloc-v3-secure`) it is the pinned mimalloc built again by
  `scripts/build-mimalloc-secure.py` with `MI_SECURE=CHECKED`,
  `MI_SECURE_NO_STATIC_GUARD` and every symbol renamed `afsec_`, linked
  beside the fast instance or alone. The script reads ELF and COFF symbol
  tables itself, rewrites the `/INCLUDE:` directives that keep the renamed
  instance's Windows TLS callbacks, and fails on any unprefixed definition,
  unprefixed mimalloc reference or collision. `tests/mimalloc_secure`
  (in `make check-mimalloc`) links it with and without the fast instance
  under LDC and DMD: versions, a CHECKED free of foreign memory, D GC
  collections, read-only sealed pages and no static guard page, 8 threads
  mixing both instances with disjoint ownership, 64 short-lived threads
  released at exit, and the C runtime fallback. On Windows,
  `tests/mimalloc_secure/run-windows.ps1` runs the same lanes and the
  ant_uv suite with the secure instance (validation below).
- ant_uv: network memory goes through `antfarm.secure_allocation`:
  receive windows (UDP datagrams and stream chunks), `UvOutbox` requests
  and bytes, and UDP and TCP socket handles. With `AntfarmMimallocSecure`,
  a `crt_constructor` installs the secure instance as libuv's allocator
  (`uv_replace_allocator`) before any D code runs; `uvAllocatorIsSecure()`
  reports it, and memory libuv allocated earlier still goes back to the C
  runtime. Default builds are unchanged: the same C runtime calls as
  before. `make -C tests/ant_uv run-mimalloc-secure` and
  `run-mimalloc-secure-iouring` (in `make check-mimalloc`) check that a
  receive window lies in the secure instance, that libuv's allocator was
  replaced, and that by the end of the suite nothing foreign reached the
  secure allocator; one handle allocated with `malloc` instead fails that
  check (negative control).

- threadpool, breaking: a worker belongs to a physical group, not to a
  processor. The accepted CPUs of a group are its set, and its workers are
  interchangeable. `PoolOptions.placement` (`WorkerPlacement`) says what the
  OS is told: `free` (nothing on Windows; the frozen OS scope on Linux,
  where a thread would otherwise inherit its creator's mask), `group` (one
  hard affinity mask over the set), `pin` (one CPU each, the behaviour until
  now) or `automatic`, the default: `free` when the process can reach one
  physical group and `group` otherwise. Under `free` the CPU filters decide
  the worker count and nothing else. The automatic count leaves CPUs of a
  set without a worker: none of one or two, otherwise one in eight (rounded
  down) and at least one (`autoWorkersOf`), under every placement; it
  replaces the host's reserved caller CPU. `PoolOptions.workers` and the
  hosts' `workers` give an exact count instead. `PoolResolution` reports `sets`
  (`SetDisposition`), `workers` as `WorkerDisposition` records (group,
  ordinal, the CPU when pinned, `StartState.placed` or `placeFailed`),
  `placement`, `workerCount`, `workerCountIn`, `processorsIn` and `setOf`,
  and `GroupDisposition` gains `workers`; `workersIn`, the per-CPU `start`
  and `pin` fields and `StartState.pinned`/`pinFailed` are gone. A set that
  spans two Windows processor groups cannot be masked, and `start` throws
  before it creates a thread.
- threadpool, breaking: the P/E class axis is removed. There is no
  `Selection.classP`/`classE`, no `install(bins, plan, classCount)`, no
  class argument to `at!` and `setLabel`, and no `WorkerSelf.classIndex`,
  `isP` or `cpuSetId`. `PoolOptions.qos` (`WorkerQos.high`, `eco`,
  `unchanged`) and `spinIters` replace `highQosOnP`/`ecoQosOnE` and
  `pSpinIters`/`eSpinIters`, and `PoolStats` is `parks` and `spins`.
  `enablePCores` and `enableECores` remain CPU filters.
- threadpool, breaking: `pool.tag(ProcessorId, ...)` is replaced by
  `Selection.label(name)` and `Selection.number(n)` through the Director;
  `take(n)`, `skip(n)` and `count()` choose and count the workers of a
  selection.
- threadpool, breaking: the Director's `cadence`, `nudge`, `drift` and
  `sleepUntil`, the `Cadence` options and `version (ThreadpoolCadence)` are
  removed, with `decideCadence` and `effectiveCadencePeriod`. The pool keeps
  no period: `Selection.expect(atNanos)` gives the selected workers the
  instant of the next burst on `monoNanos()`, and an idle worker parks until
  the lead before it, polls until the hold after it (`readiness`: 1,500 and
  250 µs by default) and returns to its policy; `expectNothing` withdraws
  it. A grid, its nudges and its slew stay with the caller, and
  `cadenceGrid` remains as a pure function. The shipped cadence reached 28%
  of 240 Hz beats on the Windows host, and its per-worker grid state had
  three faults: a spin lead that ignored wakes, two pump rounds a beat, and
  a `drift` that jumped the phase.
- threadpool: a park that has a deadline holds it precisely. That is a
  managed deadline (fiber timers) or the lead before an expected instant.
  Windows waits on a high-resolution waitable timer and a wake event per
  worker, with a third wake-slot state so a waker signals the event; Linux
  uses a futex wait with an absolute `CLOCK_MONOTONIC` deadline. A
  `sleep(d)` policy's re-poll bound stays on the system timer tick, as the
  same wait's timeout. On the Windows host, idle workers given a 5 ms
  managed deadline now call their service hook 520 times in 100 ms where
  they called it 210 times. A worker under `spin`, or polling in a
  readiness window, no longer arms its wake slot.
- threadpool: each worker keeps a timing record that only it writes.
  `Selection.timing()` sums them into a `TimingStats`: for each expected
  instant whether the worker was ready, busy, late out of its park (and
  whether it missed the window) or away from its processor; park overshoot
  and burst arrival histograms; stalls of workers under `spin`; parks.
  `resetTiming()` restarts them.
- hosts: `planHost` hands workers to sets. `autoWorkers` is each selected
  group's automatic count; an explicit count fills the home group first and
  may leave a set no unstaffed CPU, which the plan notes. A confined caller
  has the home group's eligible CPUs. A pinned caller takes the home set's
  last CPU out of the set when the workers are masked or pinned and the
  count does not need it. `summary()` names each set, its worker count and
  the placement. The C ABI's `af_host_resolve` and `af_group_resolve`
  return one entry per worker with its group, and `0xFFFF` for group and
  processor unless the worker is pinned.
- forkjoin: `DispatcherOptions.placement` chooses the workers' placement on
  a host the dispatcher owns (`automatic` by default). The sibling-first
  steal applies to pinned participants only.
- tools/perf: the harnesses that name their CPUs ask for
  `WorkerPlacement.pin` and an exact count, so recorded cells keep meaning
  what they say; `ANTFARM_CHURN_PLACEMENT=free|group|pin` selects another
  placement for actor_churn's host path.
- tests: every placement is started live with each worker's affinity read
  back (`confine-test`, and `affinity-test` on Windows, which also checks
  that a narrowed process refuses masks and pins and holds unconfined
  workers). `wait-races` adds wakes and stops against deadline parks and is
  now also in `make check`; the Windows wait unit test covers a wake before
  the park and a stale wake signal. The host planner's counts, caller rules
  and notes are tested on synthetic topologies. `expect-test` drives
  readiness windows at 240 Hz under every placement and once under the
  hosts' `sleep(1 ms)` policy, asserts their structure and prints the
  lateness it measured.

Measured on the Windows host on 2026-11-22 (i7-12700H, one LLC group; the
method and its limits are in [docs/design/cadence.md](docs/design/cadence.md)):

- Readiness through the pool: four workers given each instant at 240 Hz
  with a 1,500 µs lead, four 20 s runs per placement (one with the
  placements in reverse order), about 19,200 windows a run. Not ready
  within 100 µs: 16 to 28 windows unconfined, 273 to 1,094 under a group
  mask over the 14 accepted CPUs, 699 to 1,596 pinned. More than 1 ms late:
  none, 0 to 2, and 517 to 1,112.
- Throughput: actor_churn's host path (4 consumers, `spin`), interleaved
  against the 2.2.1 loop. Pinned as before it is within 1 to 2%. Unconfined it
  is level on `private` and about 7% lower on `tree`. The laptop throttled
  during the `tree` runs, so these are rough.
- Fork-join: fib(36) on 20 participants took 48.0, 48.2 and 48.5 ms
  pinned, masked and unconfined (medians of 7).

Linux: the new paths build and pass the threadpool, fork-join and fibers
lanes under WSL2, with each placement's affinity read back. That is a
functional check on one LLC group.

- threadpool: a worker whose park returns after its instant but inside the
  window serves the rest of that window, and is counted parked late. When
  the publisher had already named the next instant (as soon as the burst is
  out, the usual pattern) such an instant was in no window and in no count:
  at a 100 µs lead on the 5900XT 12,176 of 19,200 instants were missing.
  `expect-test` gains a leg with no lead that fails without the fix (4 of
  964 windows) and names `free`, `group` and `pin` instead of `automatic`,
  which is `group` on a machine with two LLC groups. The Windows figures
  above predate it; they were rerun on 2026-11-23 (below).
- threadpool: a starting worker sets its `free` (Linux) or `group` mask
  without allocating on the GC heap. Through `confineCallingThread` it
  allocated two `cpu_set_t` copies, and a pool starting during a
  collection could hold the collection up: the fork-join ThreadSanitizer
  lane hung in most runs on the 5900XT (6 of 6 passed on `17b3174`, 12 of
  12 with the fix). Not built on Windows, where the path allocated
  nothing.
- threadpool: the first work a worker finds in a readiness window is timed
  from just before the body call that found it. The clock was read after
  the call returned, which is after the work has run, so a first unit
  longer than 100 µs counted a worker that was ready as `spinningLate` and
  moved its `burstArrival` by the unit's run time: with 64 units of about
  110 µs a burst, 5,605 of 6,240 windows were counted late, against 0 to 6
  with the fix. The worker loops read the clock once per body call while
  in a window that has seen no work. `expect-test`'s units take no time,
  so its figures, here and on the 5900XT, are unaffected.
- threadpool: a worker polling under `spin` or in a readiness window pauses
  4 PAUSEs after a poll that found work, then twice as long each empty
  round, up to `spinIters` (which `spinIters` 1 and 0 leave as before).
  Polling every `spinIters` PAUSEs lost the second look that 2.2.1's
  wake-slot arm gave by accident, about 200 cycles after the first, which
  caught work that comes in chains. On actor_churn's host path (6
  consumers, perf gate against `ae0b57c`): `subset` at 1% +183%, at 10%
  +56%, `subset-whole` +18%, `tree-pipelined` −1.6%, `tree-cont` −1.4%,
  the rest from −1% to +2%.
- tools/perf: the perf gate takes `--base-dflag` and `--candidate-dflag`,
  compiler flags for one side's build, so one ref can be compared with
  itself built two ways.
- threadpool: for OMMe's friction report AF-011.
  `WorkerDisposition.osThreadId` and `Selection.osThreadIds()` give each
  worker's OS thread id (`gettid`, `GetCurrentThreadId`) while the pool
  runs, so a caller can set a worker's scheduling standing from another
  thread. `LogicalProcessor.perfRank` and `LlcDomain.minPerfRank`/
  `maxPerfRank` report the firmware's core ranking (Linux
  `cpufreq/amd_pstate_prefcore_ranking`, else `acpi_cppc/highest_perf`;
  Windows `SchedulingClass`); nothing places by it. `HostGroups.all(home)`
  is every accepted group with `home` first. `GroupHost` now passes
  `farmPerGroup` to its plan, so its summary no longer calls one Farm per
  group cross-group.
- threadpool: `callerCounted` on `FarmHostOptions` and `GroupHostOptions`
  (opt-in, AF-011). With the automatic worker count and a caller placed in
  the home group (`confine`, or a `pin` that takes no CPU out of the set),
  the home group starts one worker fewer, never fewer than one: the caller
  is one of the group's threads and the CPU the automatic count leaves
  unstaffed stays free. A masked `pin` already takes that CPU and is
  unchanged, as are `unchanged` and an explicit `callerProcessor`. Two
  groups of eight: six home workers and seven in the other group, the
  count a masked `pin` gives. Not in the C ABI. Started live on the
  5900XT with `HostGroups.all(1)`: `GroupHost` and `FarmHost` each ran 7+7
  workers under `confine` and 7 in group 0 with 6 at home with
  `callerCounted`, the caller confined to the home group's 16 CPUs either
  way; under `pin`, and with an explicit `callerProcessor`, 7+6 with or
  without it; the caller's affinity was restored on close.
- threadpool: opt-in cross-group stealing, `allowCrossGroupSteal` on
  `GroupHostOptions` and `FarmHostOptions` (needs `farmPerGroup`). A worker
  whose own Farm is empty subscribes to another group's Farm whose write
  tail moved, runs work while its own stays quiet, and unsubscribes before
  it returns (`stealRemoteFarm`, which a consuming attachment may call);
  every Farm is sized for every worker. `wakeOnePrefer(llc)` wakes a
  worker of `llc` or, failing that, any. A visit counts as progress only
  when it ran work (`ConsumerView.claimedRuns`): `consumeNext` is also
  true for a table it only steps past, and with that as progress a thief
  never parked while another group's workers kept up with their own Farm
  (on the 5900XT, a table of 16 short jobs every 5 µs into group 0: the
  other group's seven workers used 39% of their CPUs for 9% of the jobs;
  3% once fixed). Overloaded, the other group doubles the work done: group 0
  alone refused 70,500 tables in 3 s, with stealing none. A thief's pins
  can shorten a producer's write while it walks (about 750 of 9.6 M jobs
  in that run); writers must already handle a short write. Run live
  through a `GroupHost` raw body only: the `FarmHost` and managed lanes
  call the same function but were not run with stealing on.
- forkjoin: `Dispatcher.start()` with no arguments shares one Farm
  (`oneFarm`, equal to `DispatcherOptions.init`); it was `perGroup`.
  `crossAfter` is opt-in local-first stealing: random probes stay in the
  participant's group until that many consecutive misses there. It is off
  by default, and `crossDiv` (one random probe in N to another group, 8)
  keeps its meaning: as the default (`crossAfter = 4`) it was level on
  fib(36) and 12 to 20% slower on an 8M-element `forkJoinReduce` at 16 and
  32 participants on the 5900XT.
- actors: the private and wave runtimes were refactored (shared MPSC
  push and drain helpers, one wave launch and emit path, shared geometry
  and teardown helpers). Two pieces of it were slower and are back as they
  were: private waves and root batches publish through their own
  `ChildBodies`/`RootBodies` structs rather than one generic range
  (actor_churn at six consumers: `subset-whole` -56%, `private` -11%,
  `dtor` -12% with the generic range), and the wave payload callbacks
  decode their header inline (caller-only `wave` -11% through the shared
  helper).
- antfarm: 421acf4's refactor of the Farm core (`antfarm/package.d`) is
  not kept: it changed no behaviour and took `throughput`'s payload peak
  (8 consumers, one-word uniform bodies) from about 2,300 to about
  1,650 Mpps. `inFarmCallback` stays public, as threadpool and fork-join
  now call it.
- antfarm: `ConsumerView.subscribe` and `subscribeOnce` take an optional
  `preferredId`. A view that resubscribes to the same Farm passes the `IDc`
  it read before `unsubscribe` (which clears it) and keeps its shard hint
  without advancing `Reqs_c`; it still counts against the view cap
  (`SUBSCRIBE_FULL`). `IDc` is only a targeting hint that moves as the view
  walks, so two views with the same value stay correct, only less spread:
  each pin records its leaf (`ltiRing`) and its release reads that record,
  never `IDc`, and the `feedback` and `adopt` nudges already make views'
  values meet. On the 5900XT, 8 to 24 views resubscribing every 4 to 1,000
  consume calls with one shared `preferredId`, while a producer wrote
  one-word jobs (51 M to 360 M resubscribes in 5 s), ran every job exactly
  once and left the Farm quiescent with `Reqs_c` at 0, also under TSan
  (no reports). Nothing in the library passes one yet. Measured level against `7ff8b86`
  on the 5900XT: the perf gate's 51 actor_churn cells (default path at 0
  and 6 consumers, host path at 6) within ±1.9%; payload peak -1.6%;
  `dual` 311.5 against 313.9 Mpps over 12 interleaved rounds, each side
  spanning about 240 to 380.
- C ABI: `af_view_claimed_runs` (`consumer::claimed_runs()` in C++) reads
  `ConsumerView.claimedRuns`; the module table's core section grows to 192
  bytes and `abi2.lock` records it. `scripts/build-c-abi.py --shared` builds
  a runtime-free shared core (`libantfarm_core.so`, `antfarm_core.dll`)
  that exports exactly the core headers' functions; `check-c-abi` audits
  the exports and drives it through Python ctypes. Every build writes
  `antfarm-core.pc`, `antfarm.pc` (with `--runtime`),
  `antfarm-config.cmake` and `antfarm-link.txt`. The headers' layout
  assertions fall back to a typedef before C11. The C++ wrapper's `error`
  carries the C diagnostic and OS error, and `consumer::make` subscribes in
  one call. `af_group_options.host` must leave `group_mode`, `group_index`
  and `farm_per_group` at zero (`AF_INVALID`; they were ignored, and only
  ABI 2 hosts carry them). `af_build_info` reports `2.2.2` (`2.2.2-dev` during development). On the
  5900XT: the export audit failed under DMD, whose `-lib` builds define
  each function weak; the audit accepts weak definitions now. pkg-config,
  the summary's `cc` and D-driver lines and CMake (`CMAKE_PREFIX_PATH` or
  `antfarm_DIR`) each linked and ran `c_core.c` and `c_host.c` under LDC
  and DMD; every public header compiles under C11, C17 and C++11 to C++20
  with `-pedantic` and no warnings. Under C99 the one warning is
  `antfarm_forkjoin.h`'s second `af_node` typedef, which predates this.
- tests: the large suites are split by subject (`tests/private`,
  `tests/actors`, `tests/farm`, `tests/ant_fibers`, `tests/ant_uv`) and the
  threadpool and topology unittests moved to `tests/threadpool`. An audit
  of the split found every case in its new place except two asserts of a
  removed helper (`Selection.durationToTicks`); some Fiber and private
  drain timeouts are longer (2 s to 5 s, one shared 60 s deadline to one
  per drain). tools/perf: shared harness code is factored out, and
  `make perf-fast` is a smoke run over seven areas (no baseline: it
  reports, it does not compare).

Native Linux on the 5900XT (2026-11-30, two LLC groups, Linux 7.3.6, LDC
1.43.0, DMD 2.113.0): the Windows host's `421acf4` and `0e4f088` with the
fixes above (`be3c5fb`). `make check-mimalloc` passes (8 min 48 s). The
live tests that need two groups ran (`crossGroupStealLive`,
`crossGroupStealProgress`, `workerOsThreadIds`, host-test under LDC, DMD
and LDC release), and `perfRank` matches `amd_pstate_prefcore_ranking` on
all 32 CPUs (group 0 ranks 206 to 236, group 1 166 to 201). Cross-group
stealing under ThreadSanitizer (a probe outside the suite: group 0
keeping up, overloaded and in between) reported nothing, and each of 5.6
to 7.3 M jobs a run ran exactly once. OMMe's Ant Farm modules compile
against `be3c5fb` and `ae0b57c`, not against `0e4f088` (`cadenceGrid`).
`make perf-fast` builds and runs its 17 cells in 3.8 s.

Performance against `ae0b57c`, each benchmark built from `ae0b57c`'s own
source against both runtimes (the rewritten `actor_churn` agrees with the
old one within 1.5% on the same runtime). Perf gate, actor_churn, five
pairs: on the host path at six consumers every cell is within 1% except
`dtor` -2.5%, `subset` +184%, +55% and +6% (1, 10, 100%) and
`subset-whole` +25%, from the growing pause; on the default path every
cell is within 2.6% except `subset` at 10% (-4.2% at six consumers,
-7.9% caller-only) and caller-only `subset` at 1% (-5.0%). With every
function aligned on both sides `subset` at 10% is level and caller-only
`subset` at 1% is still 4.7% behind; swapping the actors files back one
at a time moves it 1 to 2% each, and it is not otherwise explained.
Payload peak, `dual`, `tail`, `fiber_mt` and the Fiber `scaling` cells:
within their run-to-run spread (-3% to +11%; `scaling` runs are 0.2 to
1 ms). Fork-join on 16 and 32 participants: fib(36) and an 8M-element
`forkJoinReduce` level with `ae0b57c`.

Native Linux on the 5900XT (2026-11-22, two LLC groups, Linux 7.3.1, LDC
1.43.0, DMD 2.113.0, `92e1cd5`; the record is in
[docs/design/cadence.md](docs/design/cadence.md), "Linux on the 5900XT"):
`make check-mimalloc` passes, with the second-group timer and
`farmPerGroup` routing running; `wait-races` and `expect-test` pass under
ThreadSanitizer. Every placement's affinity was read back across both
groups. At the default 1,500 µs lead every placement had 0 to 14 of about
19,200 windows a run not ready within 100 µs; a lead under 500 µs loses to
an idle state's exit (250 to 500 µs late in up to a third of parks), which
a latency request removes. Fork-join is level between
`group` and `pin`, 4% behind `17b3174` on core-only CPU sets under both:
code layout (same instructions; level once both are built with
`--align-all-functions=6`). On actor_churn's host path under `spin`,
`subset` and `subset-whole` were 9 to 18% behind `17b3174` under every
placement, fixed by the growing pause above. Aligning every function in
the build is not adopted: the perf gate measured `subset-whole` 6 to 11%
faster and `private` 3 to 5% slower with it.

Windows x64 (2026-11-23, `ae0b57c` with the `noteBurst` change above): the
same host and toolchain as below. `python -B scripts/check-windows.py`
passed as one complete invocation under both compilers (371 commands), with
the same two single-LLC skips; the starting worker's `group` mask (Windows
`confineOs`) was built and read back under every placement. The readiness
runs were repeated after `11d5db0`, with the system timer at 1 ms: not ready
within 100 µs, 14 to 36 windows unconfined, 9 to 1,355 under the group
mask, 474 to 1,034 pinned; more than 1 ms late, none, none, and 353 to 783.
Unconfined and masked runs now record all 19,204 windows. The table is in
[docs/design/cadence.md](docs/design/cadence.md), "Rerun after `11d5db0`".

Windows x64 (2026-11-22, the threadpool change above on `4df7f0f`): the
same host and toolchain as below. `python -B scripts/check-windows.py`
passed as one complete invocation under both compilers, with `expect-test`
in its threadpool lane. The T1 second-group timer and `farmPerGroup`
routing skip on this single-LLC host as before, so no test body that needs
two LLC groups has run with this change, here or under WSL2.

Windows x64 (2026-11-20, `17b3174` plus the Windows follow-up): Windows 11
build 26200, i7-12700H (20 logical processors, one LLC), LDC 1.42.0, DMD
2.112.1, MSVC 14.51 and the pinned libuv fork `a937b3b`. `python -B
scripts/check-windows.py` passed as one complete invocation under both
compilers; the T1 second-group timer and `farmPerGroup` routing skip on
this single-LLC host as before, and both fork-join admission runs measured
zero idle CPU. On v3.7.0, `tests/actors/run-mimalloc-windows.ps1` passed
under LDC and DMD, Release and Debug (`MI_DEBUG=FULL`).
`tests/mimalloc_secure/run-windows.ps1`, run here for the first time,
passes under LDC and DMD with the fixes below: the three
`secure_test` lanes with their unittests, then the ant_uv suite with both
instances and the secure one installed as `uv.dll`'s allocator ("network
memory: mimalloc-secure, libuv included"). In repeated runs, 30 LDC and
30 DMD runs each of that suite and of the two-instance `secure_test` all
passed. As on Linux, one TCP handle allocated with `malloc` fails the
foreign-free check. The secure build
renames 607 symbols and rewrites 16 linker directives, with no unprefixed definition or
reference. Linux renames 603: Windows has 8 names of its own (the three
TLS and CRT callbacks, four TLS slot indices, `_mi_arena_externs`), Linux 4
(its two thread-local theap pointers, the pthread key, `mi_theap_realpath`).
In the copied source no `/INCLUDE:` names an unrenamed symbol but the CRT's
`_tls_used`. Dub's `mimalloc-v3` and `mimalloc-v3-secure`
configurations built, linked and ran a consumer under both compilers.
Fixed for Windows:

- `build-mimalloc-secure.py` builds the secure instance as C
  (`MI_USE_CXX=OFF`). MSVC compiles mimalloc as C++ by default, and the
  probe archive then defined `std::atomic` template instances and other
  C++ library inlines, which the check refused; GCC and Clang already built C. Three header
  inlines remain (`NtCurrentTeb`, `time`, `__isa_available_default`). They
  are accepted only from COFF objects, and only as select-any COMDATs. The
  fast archive stays C++ under MSVC.
- `secure_test` checks the sealed process pages on Windows too, with
  `VirtualQuery`. MSVC cannot page-align `_mi_process`, so the sealed pages
  start at the first page boundary after its first byte. They read 0x2 0x2
  0x4: two read-only pages, then writable data.
- `run-windows.ps1` builds `secure_test` with `-unittest`, as the Makefile
  does, and adds the ant_uv lane, skipped without a libuv installation.
  The build script prints more than eight shared definitions as a count
  (387 on MSVC, 380 of them string-literal constants); `report.json` lists
  them all.
- Dub's Windows commands build both archives with the static CRT
  (`CMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded`) that LDC and DMD link by
  default, as the PowerShell runners do. With CMake's default `/MD`, the
  secure archive referenced `__imp__time64`, which the static CRT does not
  provide, and the consumer failed to link.

Linux under WSL2 on the same machine (Ubuntu 24.04, LDC 1.42.0, DMD
2.112.1, CMake 4.4.5, GCC 13.3), on a copy of the same tree: `make -C
tests/mimalloc_secure all` and the ant_uv `run-mimalloc`,
`run-mimalloc-secure` and `run-mimalloc-secure-iouring` lanes passed. The
build script still renames 603 symbols there and rewrites no directive.
Not run on Windows: ThreadSanitizer, io_uring, and the actor_churn
comparison of 3.7.0 against 3.5.3.

## 2.2.1 development

Opened 2026-11-04 on `2.2.1-progress`, from `2.2.0-progress` at `f6730c0`,
while 2.2.0's Linux integration proceeds. The series continues the event
loop's transports as the first consumer needs them and takes Fibers across
the C ABI.

- Design: [fiber-c-abi.md](docs/design/fiber-c-abi.md) sketches which
  Fiber functionality should cross the C ABI, from the first consumer's
  module boundary (a resident D host and a hot-swapped engine module
  behind a versioned C ABI). Proposed: bodies as `uint32_t body(void*)`
  callbacks whose nonzero return is a 24-bit failure code; every
  scheduler boundary as a status-returning export, with cancellation a
  sticky `AF_FIBER_CANCELLED` that is its own channel, never a failure
  (the return value keeps its meaning afterwards and the disposition
  records the request), and a D `Error` inside any export aborting
  through the fatal handler rather than becoming a status; 16-byte value
  handles; bodies and contexts kept in a task record cleared at
  retirement, so a recycled task holds no pointer into the module; a
  spawn tag with `cancel_tagged` and `count_tagged` as the reload rule;
  events, semaphores and signals from any native thread; a caller-driven
  host and `af_group_start_fibers` for C programs and the test suite,
  the resident exporting its own D domain instead. The page lists eight
  open questions, among them whether per-spawn completion callbacks and
  events earn their place before the loop has a C surface.
- Design: [c-abi-2.md](docs/design/c-abi-2.md) and
  [c-abi-2-onboarding.md](docs/design/c-abi-2-onboarding.md) mock up a C
  ABI 2 from a review of ABI 1's coverage against the D API index and the
  Fiber sketch. ABI 1 covers the core, actors, waves, private roots, the
  dispatcher and the two hosts nearly in full; the gaps cluster in the
  plain host (no attachments, timed wait, host-pumped parks, resolve or
  Fibers), in policy (the hosts fold a D `Error` into `AF_RUNTIME_ERROR`
  where the Fiber sketch aborts) and in what a hot-swapped module needs
  (a function table). ABI 2 keeps every ABI 1 symbol, accepts ABI 1
  option layouts by their version, adds those rows, a build query, cost
  hints and GC control, and keeps room for the loop. The onboarding page
  is the guide ABI 2 would ship with, from archive choice to teardown.
- C ABI 2, the first two rounds built. `AF_ABI_VERSION` is 2 and every
  option structure is accepted by its own version: an ABI 1 image by its
  ABI 1 size with version 1, or the current layout with version 2. The
  host options grew (a wait deadline, the emission-round bound, LLC
  groups) and the group options with them (the caller's processor, the
  worker-token switch); their ABI 1 images are frozen in
  `tests/cabi/abi1_images.h`, and every other prototype, constant and
  layout row of `cabi/abi1.lock` must stay verbatim beside the new
  `cabi/abi2.lock`, which the audit enforces. New in antfarm.h:
  `af_build_info_get`, `af_cost_for_chunk`, `af_root_cost_hint`,
  `AF_COST_AUTO` on every write, `af_used_large_pages`; in the actors
  header, capacity and quiescence; on the plain host, attachments
  (`af_host_attach`), a park transferred to the host
  (`af_host_attach_park`), `af_host_wait_until` with `AF_HOST_TIMED_OUT`
  and `AF_HOST_WORKER_FAILED`, `af_host_resolve` and `af_host_summary`;
  GC collect, minimize, enable and disable for a C resident. A D `Error`
  inside any runtime export now aborts through the fatal handler rather
  than becoming `AF_RUNTIME_ERROR`. Fibers and the loop remain proposals
  in the design page. Validated with `check-c-abi.py` under LDC and DMD on
  Windows, and under LDC, DMD and the ThreadSanitizer core lane on WSL
  (2026-11-04).
- C ABI 2, the module table. `include/antfarm_api.h` is generated from
  the six headers by `scripts/check-c-abi.py --write-api-table`: one
  section per header, one function pointer per function in header order
  named without the `af_` prefix, each section behind a size word so a
  module can check for a member appended after its build. The core's
  `api.d` fills its three sections with typed function addresses and lays
  the other three out as pointers; the runtime archive's `api_runtime.d`
  installs its sections at `af_druntime_init`, since the BetterC core
  cannot reference them. `af_api_get` returns the static table; a
  resident may hand a module a copy with sections withheld. The
  declaration audit regenerates the three files and fails if the
  committed ones differ, and the lock holds the table's layouts. Tests: a
  core-only program sees the three core sections and no runtime section,
  and calls through the table; a runtime program sees the runtime
  sections appear at init, and loads `tests/cabi/api_module.c`, built as
  a DLL or shared object with no unresolved symbol but libc's, by path,
  which creates a host, publishes and closes through the table alone,
  then refuses a copy with the runtime section withheld. The table's
  Fiber and loop sections are reserved. Validated as the host round was,
  on Windows and WSL under both compilers and the TSan core lane.
- Documentation and onboarding review, from the root README outward, with
  every first program, example and documented command run on Windows and
  WSL; all print what their pages say. Fixed: the `ant_uv` examples on
  Windows under DMD, which replaces a caller's `LIB` with its own, so
  `ant_uv/dub.sdl` now names the pinned import library's directory; the
  release-version sentence in README and ARCHITECTURE; a `.gitattributes`
  that keeps shell scripts LF, so `make check` runs from a Windows clone
  under WSL; the Fiber README's missing run command; the
  `make check-mimalloc` gate, now the pinned libuv rather than
  `pkg-config`; the reference index's raw Ddoc command, now the same
  sources as `make docs`; and the pages that still described
  `pkg-config`, the old Windows libuv script, ABI 1 as the lock, a D
  `Error` as a status, UDP as future work, or one extracted quickstart
  program where both run.
- C ABI 2, verified on the Linux host (5900XT, two CCDs) at `862fb01`:
  `make check` passed (365 s), the actors and `ant_uv` mimalloc lanes
  passed, and the new C ABI programs ran 60 times each under LDC and DMD
  without a failure. A plain host with `AF_GROUP_ALL` (16 workers on two
  LLC groups) published, waited and closed with `farm_per_group` 0 and 1
  (1 is now refused; see below).
  Fixed: `af_host_attach_park` accepted the same park twice. The park was
  then counted twice against close's park check, so close went ahead with
  another park still allocated, and close destroyed the transferred park
  twice (here it hit the reentry fatal reading freed memory). A park now
  transfers once (a second attach is `AF_INVALID`), and the caller's
  `af_private_roots_pump` or `af_private_roots_destroy` on a transferred
  park is fatal; the host drives it through internal entry points.
  Tests: `private_host.c` checks the refused second attach and that an
  untransferred park still blocks close, plus two death cases; the new
  test failed against the unfixed archives. Documented: emit receives
  the token but not the Farm, and `af_host_farm` is a control call, so
  read the Farm before attaching. `group_mode` and `farm_per_group`
  now spell out their values and which Farm each C path reaches. The
  plain host's C surface publishes only into the caller group's Farm, so
  with `farm_per_group` 1 the other groups' workers got no work from C
  (measured: bodies ran on CPUs 0-7 only, against 0-15 with 0). The plain
  host now refuses it: `af_host_create` and `af_host_resolve` return
  `AF_INVALID` for `farm_per_group` 1, naming the group host; the group
  host's own field, and its embedded host's (ignored there), are
  unaffected. A per-group surface for the plain host is deferred (open
  item 7 of the ABI 2 page); accepting 1 later is compatible. The ABI 2
  page and the onboarding guide list the paths to several groups (the
  plain host with one shared Farm, the group host with one Farm per
  group, the dispatcher). Test: `runtime.c` checks the refusal in create
  and resolve.
- The `@safe` surface of `ant_uv` (2026-11-08). `UvInbox` owns the ring
  sockets deliver to and hands datagrams out as `UvReceived`: the header
  by value, the data as a slice bound to the value's lifetime, the buffer released once
  when the value is destroyed, released or handed to the next pop, and an
  element whose tag is not registered discarded and counted rather than
  read. `UvOutbox` owns the requests and bytes of in-flight sends and
  reuses a slot only after its send published. `UvLoop.submitAndBlock`
  and `submitAndWait` take a request by reference and return after
  publication, refusing a callback or a completions ring; the path and
  host constructors gained `string` forms and `UvAddress.ipv4`/`ipv6`
  parse a slice; the request's accessors, the address helpers, the clock
  and the statistics are `@safe`. The wake-class surface of `ant_fibers`
  (spawn, joins, events, semaphores, triggers, yield, sleeps) is
  `@trusted` so that a Fiber body can be `@safe`; `SlotRing.tryPop` and
  its readers are `@trusted` while `tryPush` stays `@system` on purpose.
  [Section 9.12 of the event loop design](docs/design/event-loop.md#912-the-safe-surface-and-its-trusted-contract)
  lists the hazards, the wrappers and the four properties of the loop they
  rest on. The suite's `@safe` loopback and Fiber cases run under LDC and
  DMD on both platforms, and `make -C tests/ant_uv run-dip1000` (the
  Windows lane's second build) builds the suite with `-preview=dip1000`,
  which holds the scope rules.
- TCP streams in `ant_uv` (2026-11-08), designed in
  [section 10 of the event loop design](docs/design/event-loop.md#10-221-tcp-streams)
  and taking the `@safe` surface's shape. A listener and a stream are
  sockets in the UDP sockets' table: `tcpListen`, `tcpConnect`,
  `tcpStart`, `tcpWrite`, `tcpShutdown` and `tcpClose`, with
  `UvTcpOptions` for the three setup requests. An accepted connection is
  an element on the listener's ring naming the new stream and its peer;
  the application starts it with its own ring, window and chunk size, or
  closes it. A stream's chunks arrive as datagrams do, in the same header
  and window; when every buffer is held the loop stops reading and
  resumes within about a millisecond of a release, so nothing is dropped.
  The end of a stream and a read error are pointer-free elements, which
  `UvInbox.tryPop` presents as `UvReceived` values holding nothing. Every
  socket kind takes a `FiberGenerationTrigger` advanced per element
  pushed, so a Fiber waits with `waitNext` and then pops. `UvSocketStats`
  and `socketStats` replace the UDP names, which stay as aliases.
  `UvInbox.streamOptions`, `listenOptions` and `UvOutbox.write` extend the
  `@safe` surface. The suite's loopback case and a trigger-driven Fiber
  case pass under LDC and DMD on Windows, with and without DIP1000.
## 2.2.0 development

Opened 2026-10-30 on `2.2.0-progress`, from 2.1.1. The series' feature is an
event loop beside the worker pool, one libuv loop thread per application,
with a ring in the core. The design is
[docs/design/event-loop.md](docs/design/event-loop.md); its section 8 lists
where the implementation departed from the plan.

- Core: `antfarm.ring` (provisional interface). `SlotRing!T` is a bounded
  multi-producer, multi-consumer ring of 64-byte slots (Vyukov's queue)
  with a close bit folded into the enqueue cursor. Closing costs a push
  nothing, and `drained` is exact after `close`: it never reports a
  reservation that has not been published. `RingElement` is the 56-byte
  default element; `RingPush` reports `pushed`, `full` or `closed`. The
  module is BetterC and is exercised from the native C probe.
- New subpackage `ant_uv`, which needs libuv 1.19 or later.
  - `UvLoop` runs one libuv loop on a dedicated, optionally pinned thread.
    Any thread submits caller-owned `UvRequest`s (`nop`, `timer`, `open`,
    `close`, `read`, `write`, `stat`, `fstat`, `readFile`) on a bounded
    request ring.
  - Operations in libuv are bounded by credits. Cancellation travels on its
    own control ring.
  - Completion is published once, with release ordering, then delivered
    through a `FiberGenerationTrigger`, a `FiberEvent`, a loop-thread
    callback, or a completion ring that is retried, never dropped.
  - `close` serves for a grace period, cancels, and publishes what libuv
    cannot finish as `abandoned`, leaving the loop allocated.
  - A throwing hook fails the loop, which cancels its work and reports the
    failure from `close`.
  - libuv's auxiliary pool is sized and each of its threads placed from
    inside itself: CPUs and priority, read back in `UvLoop.auxThreads`.
  - `UvFibers` runs a private Fiber domain on the loop thread.
    `submitAndWait` parks a managed Fiber anywhere and survives the Fiber's
    cancellation without unwinding while the loop owns its request.
  - The binding is declared by hand over libuv's opaque-handle API, because
    ImportC cannot read the system `uv.h`.
  - `readFile` without a buffer allocates the file from the request's
    `allocator`, any `ActorAllocator`, at its `alignment`. The default is
    the C runtime at 64 bytes, and the mimalloc v3 adapter works unchanged.
    `allocate` runs on libuv's auxiliary thread, so it must be thread-safe,
    which every actor allocator already promises, and must not touch the GC
    or druntime. `UvLoopOptions.allocator` is the loop's default, for an
    application that sets a switch between arenas and mimalloc once.
    `takeBuffer` returns a `UvBuffer` that frees the block through the
    allocator that made it, from any thread. An empty file allocates
    nothing.
  - A `readFile` is one job on libuv's pool. On one auxiliary thread it
    opens, stats, allocates, reads and closes with libuv's synchronous
    calls, then publishes from one completion on the loop thread. It used
    to be four chained requests, each a round trip between the loop and the
    pool.
    - The job, and the allocator it calls, touch neither the GC nor
      druntime.
    - A cancel sets a flag the running job checks before each step;
      `uv_cancel` removes a job that has not started.
    - On the test laptop under WSL2, batched 16 KiB loads went from 0.84 to
      3.00 GiB/s (3.47 with mimalloc, level with SDL3's io_uring), and one
      file's round trip from 133 to 40 µs. On Windows the round trip went
      from 66 to 44 µs, and batched throughput, already pool-bound, did not
      move.
  - `UvLoopOptions.ioUring` (Linux) has libuv issue `open`, `close`, `read`,
    `write`, `stat` and `fstat` through io_uring.
    - libuv 1.53 needs both the loop option `UV_LOOP_USE_IO_URING_SQPOLL`
      and a positive `UV_USE_IO_URING`. `create` sets the variable unless
      the environment already sets it, and requires Linux 5.10.186 or
      later.
    - `UvLoop.ioUring` reports whether it took effect, and `summary()`
      names the path file operations take.
    - `create` builds libuv's ring before the loop takes requests, with an
      `fstat` of no descriptor. libuv would otherwise build it inside the
      first file operation, which then paid for the polling thread and the
      ring's mappings.
    - Under WSL2 on the test laptop, random 64 KiB reads from an open file
      doubled, to 10.8 GiB/s, level with SDL3's io_uring. On native Linux
      on the 5900XT they went the other way, 21 GiB/s through the ring
      against 29 through the pool, whose four threads copy side by side.
    - `readFile` stays a pool job. Through the ring, the kernel's one
      polling thread copied every whole file in turn, at a fifth to a half
      of the job's rate.
  - The binding gains `uv_loop_configure` and `uv_loop_option`.
  - `UvRequest` has one constructor per operation (`readFile`, `open`,
    `close`, `read`, `write`, `stat`, `fstat`, `timer`, `nop`), each a
    fresh record with only its inputs set, so nothing carries over from the
    last operation; `read` and `write` take the offset, since the file
    position races with several reads in flight. `userPointer` is gone
    (`user` carries application data), and `UvLoopOptions` loses
    `submitBatch` and `controlCapacity`, now constants, and gains
    `allocator`.
  - The README and the loading guide recommend mimalloc for large files.
    On Windows and under WSL2 the system allocators returned a large block
    to the OS on `free`: an 8 MiB free cost the freeing thread 100 to
    350 µs, against 1 to 2 µs with mimalloc. With glibc 2.44 on the 5900XT
    the same free cost from 0.1 to 71 µs, varying from round to round, and
    mimalloc loaded 8 MiB files 6 to 13% faster.
  - `readFile` refuses a directory with `UV_EISDIR` and `size` 0 on every
    platform. It reads the file type from the `fstat` it already makes,
    before allocating or reading. Without the check, Linux allocated the
    directory's reported size and then failed the read with `EISDIR`, and
    Windows, where libuv reports every directory's size as 0, succeeded
    with no bytes. The binding gains `UV_EISDIR` and `st_mode`'s
    `UV_S_IFMT` and `UV_S_IFDIR`, which the layout oracle checks against
    the C headers.
  - Guide: [ant_uv/README.md](ant_uv/README.md), and
    [Loading files](docs/guide/loading-files.md), which walks through the
    API and an asset table. Examples:
    [read_files.d](ant_uv/examples/read_files.d) and
    [load_assets.d](ant_uv/examples/load_assets.d), a resource manager at
    the start of every tick: releases queue during the tick and apply at
    the next tick's step, after the fork-join work has returned, so the
    work never reads a freed block. Its `mimalloc` configuration loads
    into mimalloc v3 through the loop's default allocator.
- Tests: `tests/ring` and `tests/ant_uv`, each under LDC, DMD and
  ThreadSanitizer. `ant_uv`'s layout check compares the binding with a C
  translation unit compiled against the real `uv.h`. `make check` runs both
  suites, `ant_uv` against the pinned libuv (the pin entry below);
  `make check-quick` runs the ring. `make check-mimalloc` adds `ant_uv`'s
  reads into the real mimalloc v3. The API docs check covers the ring and
  `ant_uv`.
  - `ant_uv` adds the constructors with the loop's default allocator and a
    request's own, and 144 whole-file reads cancelled in flight through a
    counting allocator and the C runtime. Every request publishes once, a
    cancelled one owns no block, and every block is freed exactly once.
  - `make -C tests/ant_uv run-iouring` runs the suite with
    `UvLoopOptions.ioUring` on every loop. `make check` runs it against
    the pinned libuv. Through the ring, an open of a FIFO with
    no writer completed at once (Linux 6.6 and 7.3), so that lane checks for
    no abandonment instead. The lane also checks that `create` built the
    ring: the kernel's polling thread runs before the first request. Where
    the kernel refuses the ring, it says so and skips that check.
- One pinned libuv on both platforms. `scripts/build-libuv.py`, which
  replaces `build-libuv-windows.py`, fetches one source archive once,
  checks its SHA-256, applies the local patches it lists, if any, and
  builds it with CMake into `.build/libuv/pinned/`: on Windows `uv.dll`
  with `uv.lib` as before, on Linux a position-independent static
  `libuv.a`. The `ant_uv` Makefile, Dub (`ant_uv/dub.sdl`), the perf tools
  and `make check` build and link that installation on Linux too; the
  system libuv is no longer used, so a fix the pin carries reaches every
  build. The pin is libuv's `v1.x` branch at `716390f` (1.53.1-dev, 58
  commits past the 1.53.0 release, among them UDP and async fixes) plus
  the SQPOLL wakeup fence of pull request #5409, as the commit
  `nriddick/libuv@a937b3b` of the project's fork; it replaces a first
  version of the pin that applied the fence as a local patch to the 1.53.0
  archive. A release archive takes its place once a release carries the
  fence. The gate's io_uring lane runs under a 900 s timeout.
- Windows x64:
  - `scripts/build-libuv.py` (first as `build-libuv-windows.py`, then one
    script for both platforms, as the pin entry above says) builds the
    pinned libuv with CMake (on PATH or Visual Studio's), checking the
    archive's SHA-256. It installs `uv.dll`, its import library `uv.lib`
    and the headers under `.build/libuv/pinned/`; the DLL carries its own
    C runtime, so D programs keep their static one.
  - `scripts/check-windows.py` gains a `ring` lane, also in `--quick`, and
    an `ant_uv` lane: the suite, with its layout oracle compiled by MSVC
    against that `uv.h`, then both examples. Without libuv the default
    matrix skips the lane and says `ant_uv skipped` in its pass line;
    `--lanes ant_uv` or `--libuv DIR` makes a missing libuv an error.
  - The `ant_uv` suite runs on Windows. It reads CPUs from the thread's
    group affinity, expects `THREAD_PRIORITY_BELOW_NORMAL` on the auxiliary
    threads, declares the oracle's C `long` as `c_long` (32-bit on
    Windows), and gives its counting allocator a path for the Microsoft C
    runtime, which has no `aligned_alloc`. Its uncancellable operation is
    a read of a named pipe before the server writes, since opening a pipe
    does not block on Windows. Its read that fails after allocating is of
    a locked file (`EBUSY`); on Linux it is the loopback device's sysfs
    link speed, which reports a page as its size and then fails to read
    with `EINVAL`. The suite skips that case on a kernel where the file
    does not both report a size and fail.
- Fixed an intermittent failure of the `ant_uv` suite's worker-Fiber case,
  "publications differ from submissions", seen once in ten runs under WSL2.
  The loop runs a request's callback after its trigger or event has woken
  the Fiber, as documented, and the case counted publications in that
  callback. The last Fibers could therefore finish, and the domain drain,
  before the loop thread had counted their requests. The suite now compares
  the counts after `close`, which joins the loop thread.
- Fixed `ant_uv/examples/read_files.d`, which no longer compiled once
  `takeBuffer` returned a `UvBuffer`. It frees the file with
  `UvBuffer.free`, which returns the block to the allocator that made it.
- Fixed two intermittent failures of the `ant_uv` suite, found on the
  5900XT.
  - The timers case failed "timer fired early" twice in about 950 runs,
    under DMD and ThreadSanitizer. It required a timer to fire no more
    than 1 ms early, measured from a precise time taken at submit. libuv's
    loop time is whole milliseconds, and on a 1000 Hz kernel it reads
    `CLOCK_MONOTONIC_COARSE`, so a timer can fire up to a tick plus a
    millisecond early. libuv alone fired 164 of 28,000 timers more than
    1 ms early, and none 2 ms early; the earliest was 1.39 ms. The case
    now allows 2 ms.
  - ThreadSanitizer with `ioUring` reported a race on a file descriptor in
    10 of 90 runs. libuv built its ring inside the first file operation and
    mapped a descriptor number that a `readFile` job had just closed. libuv
    closes descriptors and creates the ring with raw system calls, which
    ThreadSanitizer does not see, so it was a false report. With the ring
    built at `create`, none of 90 such runs reported it.
- An abandoned `readFile` no longer leaks its block, and says when it is
  over. `close` abandons a job still running on libuv's pool after
  `abandonAfter`. Before this, such a job could call its allocator after
  `close` had returned, when nothing checked for the cancel between its
  `fstat` and its allocation, and its block was never freed, since the loop
  thread that would have collected it had exited
  ([record](docs/development/readfile-allocator-after-close-2026-11-02/README.md)).
  Now:
  - The job checks for its cancel before `open`, so it never reads a
    `path` for a request that is already published, and again before
    allocating.
  - The job's end is a handoff with the loop thread. A job that `close`
    abandoned frees its own block when it ends, on libuv's thread, and
    counts itself out of the new `UvLoop.abandonedJobs`; a job that ended
    during the wait, with its callback still posted, is collected as a
    completion rather than abandoned.
  - The contract, in `loop.d`, the README and the guide: an abandoned
    `readFile`'s allocator and buffer stay valid until `abandonedJobs` is
    zero. At most one job per auxiliary thread can be abandoned, since
    queued jobs are cancelled. Any other abandoned operation gives no
    signal, and its buffer must still be leaked.
  - The suite abandons a read inside an allocator that waits for the
    closing thread, then checks that the job frees the block once and
    leaves `abandonedJobs`.
  Under the record's FUSE stall, the allocator is no longer called after
  `close`, and a job abandoned inside its allocator freed its block about
  a millisecond after `close` returned; with `abandonAfter` zero and 64
  reads in flight, every block an abandoned job had allocated was freed,
  and the collection path ran in a third of the runs at a 5 µs delay,
  plain and under ThreadSanitizer. The five `ant_uv` lanes passed, then
  50 LDC, 30 DMD, 50 io_uring, 30 ThreadSanitizer, 30 io_uring
  ThreadSanitizer, 20 mimalloc and 20 io_uring mimalloc runs of the suite,
  and `make check` on the final tree.
- Fixed an intermittent `make check` failure, present since 2.1.1, at
  `tests/ant_fibers/smoke.d:1751`. It failed about 5% of runs under each of
  DMD and LDC. The test waited for `terminated`, then for
  `retirementPending`, which the task's spawn-time `admitted` record had
  already set. A worker pushes a task's completion about a microsecond after
  publishing its terminal phase, so the check could find none. The smoke
  suite now waits for `pendingCompletions` or `drained` at that check and
  at seven more with the same shape. With a 10 ms delay forced into the
  window, each unfixed site fails and the fixed suite passes. Unforced, the
  fixed suite passed 120 runs under each compiler. `FiberDomain.retire`
  documents the window.
- `tools/perf/slot_ring`: the study's harness ported to the shipped ring
  (`--impl ring|vyukov|farm`). The record is
  [slot-ring-shipped-2026-10-30.md](docs/performance/slot-ring-shipped-2026-10-30.md):
  with its real 56-byte element the ring costs 10 to 11 ns single-ended and
  delivers in 40 ns on one CCD.
- `tools/perf/uv_latency`: a request's round trip through the loop. The
  record is [uv-latency-2026-10-30.md](docs/performance/uv-latency-2026-10-30.md):
  0.4 to 0.5 µs for a spinning thread on the loop's CCD, 1.2 µs for a Fiber
  on the loop thread, and 7 µs at p50 for a parked worker Fiber.
- `tools/perf/file_loading` and `file_loading_matrix.py`: cached file
  loading through `ant_uv` and through SDL3's AsyncIO (needs SDL 3.2 or
  later and mimalloc). It is GC-free after start-up, and every process must
  report 0 collections. The record is
  [file-loading-sdl3-2026-11-02.md](docs/performance/file-loading-sdl3-2026-11-02.md).
  - SDL's kernel-ring backends (IoRing, io_uring) open, allocate and copy a
    cached file on the calling thread: 0.9 to 2.8 ms of main-thread time
    per 8 MiB file.
  - `ant_uv`'s submit costs 0.1 to 1.2 µs at any size.
  - SDL's rings keep the lowest single-file latency.
  - `SDL_SetMemoryFunctions` with mimalloc ran stably.
  - Native Linux on the 5900XT, added to the record:
    - `ant_uv` loaded batched 16 KiB files at 7.9 GiB/s against SDL
      io_uring's 3.0, and 8 MiB files at 14.8 against 5.0 (16.7 against
      11.0 with mimalloc).
    - SDL kept the single-file lead, 4.7 against 15 µs at p50.
    - Reads from an open file ran faster through the pool than through
      `ioUring`.
  - The benchmark's first, GC-allocating version showed druntime's 19
    parallel mark threads spinning at full CPU after a collection in some
    processes. That is unexplained and left open.
- Design: [event-loop.md](docs/design/event-loop.md) gains section 9, the
  UDP design, written before its code from the first consumer's netcode:
  a loop-owned socket with a fixed receive window that drops and counts,
  one element per datagram on the application's ring, releases from any
  thread, a transmit stamp the loop writes into the packet, and timestamps
  in nanoseconds for clock sync. One loop serves files and network, placed
  by core and class from the topology.
- `ant_uv` UDP sockets, as section 9 designs them (planned as 2.2.1, landed
  on this branch):
  - `UvRequest.udpOpen(&options)`, `udpSend(socket, bytes, peer)` with
    `stampAt`, `udpClose(socket)` and `resolve(host, port, slice)`;
    `UvAddress` as the one address type, with `UvUdpOptions`,
    `UvDatagram` and `UvUdpStats`.
  - The socket's receive window is fixed at open. When it is exhausted the
    datagram is read into a spare buffer and discarded, so the socket keeps
    going, and the drop is counted; returning libuv an empty buffer would
    instead leave the datagram unread on Linux, a spin, and stop the
    receive on Windows.
  - `udpOpen` refuses, with `UV_ENOBUFS`, a window the ring could not hold
    beside the windows already delivering to it.
  - A held datagram outlives its socket's close; the window is freed by
    the last `release`, from any thread.
  - `UvLoop.nanos()` is the clock of every transport timestamp.
  - The binding gains libuv's UDP, address and `getaddrinfo` functions,
    the socket address types from druntime, and nineteen oracle checks
    against the C headers: error codes, handle and request types, UDP
    flags, `sockaddr_in`/`sockaddr_in6`/`addrinfo` sizes and offsets, and
    the address families.
  - The suite's loopback case: stamped sends through a connected client,
    replies to the datagram's sender, a 24-datagram burst into a window of
    16 with eight dropped and counted, releases from another thread,
    truncation, a datagram held across its socket's close, the ring
    check, malformed sends, resolution into a slice, address text, and a
    socket left open at the loop's close.
  - The suite's ThreadSanitizer build runs with druntime's collector
    disabled. TSan holds the GC's suspend signal until the thread next
    calls an interceptor or an instrumented atomic, which a thread spinning
    on the uninstrumented GC lock or parked in a raw futex never does; once
    the suite's heap grew enough for a collection to begin during the
    worker-Fiber reads, every TSan run deadlocked there. The plain lanes
    collect ([ROADMAP](ROADMAP.md)).

Validation so far, Linux x86-64 (Ryzen 9 5900XT, LDC 1.43.0, DMD 2.113.0,
libuv 1.53.0): `make check` passed with both new suites in it, each under
LDC, DMD and ThreadSanitizer. In repeated runs, 30 LDC, 10 DMD and 10
ThreadSanitizer runs of the `ant_uv` suite and 10 ThreadSanitizer runs of
the ring suite all passed.

Windows x64 (2026-11-01, `68df049` plus the Windows follow-up): Windows 11
build 26200, i7-12700H (20 logical processors, one LLC), LDC 1.42.0, DMD
2.112.1, MSVC 14.51 and the pinned libuv 1.53.0. `python -B
scripts/check-windows.py` passed as one complete invocation under both
compilers, with the `ring` and `ant_uv` lanes and both `ant_uv` examples
in it. The `ant_uv` suite covered the binding's layout against the real
`uv.h` (the 16-byte `uv_buf_t` with its 32-bit length first), the loop pin
and the auxiliary threads' CPUs and priority as read back, ordering,
timers, credits, cancellation, close, failure, Fibers on both sides,
`readFile`'s allocators and abandonment. In repeated runs, 30 LDC and 30
DMD runs of the `ant_uv` suite all passed. Both fork-join admission runs
measured zero idle CPU. As on 2.1.0, the T1 second-group timer and
`farmPerGroup` routing skip on this single-LLC host. Not run on Windows:
ThreadSanitizer, `ant_uv`'s real-mimalloc lane, and the latency
benchmark.

After the directory refusal and the worker-Fiber fix (2026-11-02, same
host): the Windows `ant_uv` lane passed under both compilers, then 30 LDC
and 10 DMD runs of the suite. Linux under WSL2 on the same machine (Ubuntu
24.04, kernel 6.6.87.2, LDC 1.42.0, DMD 2.112.1, libuv 1.53.0 built from the
pinned archive with GCC 13.3) ran the lanes that need no CMake. The ring and
`ant_uv` suites passed under LDC, DMD and ThreadSanitizer, and so did 30
LDC, 10 DMD and 10 ThreadSanitizer runs of `ant_uv`, both examples and the
root `dub test`. The same lanes passed again after the whole-file job, the
constructors and the loop's default allocator, with the io_uring lane and
20 of its repeats added on Linux. That was not the Linux gate, which
follows.

The Linux gate on the 5900XT (2026-11-02): CachyOS with Linux 7.3.1, LDC
1.43.0, DMD 2.113.0, libuv 1.53.0 and glibc 2.44.
- `make check` passed on 619f2cb as pulled from the Windows host, with the
  io_uring lane, and again with the two fixes above.
- Repeated runs of the `ant_uv` suite on 619f2cb:
  - Passed: 100 LDC, 100 io_uring, 30 ThreadSanitizer, 30 mimalloc and
    30 io_uring mimalloc runs.
  - Failed: 1 of 50 DMD runs and 4 of 30 io_uring ThreadSanitizer runs,
    the two failures fixed above.
- With the fixes, every repeated run passed: 50 LDC, 100 DMD, 50 io_uring,
  20 ThreadSanitizer, 90 io_uring ThreadSanitizer, 20 mimalloc and
  20 io_uring mimalloc.
- Also passed: `ant_uv`'s mimalloc lane, both examples through Dub with the
  C runtime and with mimalloc, and `tools/perf/file_loading` natively.
- The pinned libuv archive's SHA-256 matched here too, and its signature
  verified against the key that libuv's `MAINTAINERS.md` lists at v1.53.0.

The UDP sockets (2026-11-02 and 03, Windows host, rebased onto the 5900XT's
fixes above): the Windows `ant_uv` lane passed under both compilers with
the loopback case in it, then 30 LDC and 10 DMD runs of the suite before
the rebase and 10 LDC and 5 DMD after it. Under WSL2 the `ant_uv` suite
passed under LDC, DMD and ThreadSanitizer, with io_uring, with io_uring
under ThreadSanitizer, and with mimalloc, as did both examples and 30 LDC,
10 DMD, 10 ThreadSanitizer, 10 io_uring and 20 io_uring ThreadSanitizer
runs, the last without the descriptor suppression that the ring built at
create made unnecessary. The ThreadSanitizer build ran with the collector
disabled, as above.

The Linux gate on the 5900XT (2026-11-04) ran on the UDP sockets with the
abandoned-`readFile` handoff above rebased on top of them: `make check`
passed, as did 50 LDC, 30 DMD, 30 ThreadSanitizer, 30 io_uring
ThreadSanitizer, 20 mimalloc and 20 io_uring mimalloc runs of the `ant_uv`
suite, and both examples with the mimalloc configuration through Dub. The
plain io_uring lane hung in 3 of 250 runs, and in 2 of 250 runs of the tree
before the UDP sockets, at different cases each time: the libuv submit
fence below, older than both changes.

Found by that gate, in libuv 1.53.0 with `UvLoopOptions.ioUring`: a file
operation through the ring can hang for good, about once in a hundred
runs of the `ant_uv` suite on the 5900XT under Linux 7.3.1. Every hang
looks the same: the kernel's polling thread asleep, the loop thread in
`epoll_wait`, and one submitted request that never completes. libuv's
`uv__iou_submit` stores the ring's tail with release ordering, then loads
the wakeup flag with acquire ordering, and nothing orders that store
before that load: the polling thread sets the flag and re-reads the tail
before it sleeps, with a full fence between, and the submitter needs the
same, as liburing has; x86 lets a load pass an earlier store. libuv 1.53.0
built from its archive with a full fence added at that point hung in 0 of
500 runs against 4 of 500 for the same build without it, the two
alternating under the same load. Reported as
[libuv#5408](https://github.com/libuv/libuv/issues/5408) with
[pull request #5409](https://github.com/libuv/libuv/pull/5409); the
pinned libuv below is the project's fork with that fence until a release
carries it.
[The record](docs/development/libuv-sqpoll-wakeup-2026-11-04/README.md)
has the reproduction and the patch.

## 2.1.1 — 2026-10-28

2.1.1 replaces the Farm's `Sub0` pulse with a per-epoch `Live` bit, raised by
the producer that initializes an epoch and cleared by the consumer that
confirms it, after deterministic schedules showed the pulse could strip the
protection of unpublished work and miss a moving consumer. The subscribe scan
now pins only the newest slot and its candidate, the lifecycle is audited
with schedules, ablations and an RC11 model, and a paired comparison against
the previous commit found it neutral on every existing cell and about half
the cost on subscribe under load. Also here: `spillInline` is the fork-join
default, the ring minimum is 1 MiB after the ring-size study, Fiber lanes
wake on a refused flush, the Farm test suites are condensed and
strengthened, and the interim design reports are recorded in history and
removed from the tree.

- forkjoin: the frame-reuse test warms every participant through a
  `GroupHost` attachment before it checks reuse, closing a spurious
  assertion seen on the Windows host.
- Farm lifecycle: a `Live` bit per epoch replaces the counted `Sub0` pulse
  (SPEC 3, 6b, 6c, 6e).
  - **Protection.** The producer whose reservation initializes an epoch
    raises `Live` before it publishes `Es`; only a consumer that holds the
    epoch and has seen it confirmed clears it. Unfinished work is
    therefore protected whoever is or is not subscribed, and unsubscription
    has neither a last-of-Farm case nor a plant.
  - **Subscription.** A subscriber pins the tail's slot, scans the window
    oldest-first with acquire loads, then pins and re-reads the first `Live`
    epoch and validates it before attaching. A tail that outruns the
    attempt's bounded rounds still returns the recoverable
    `SUBSCRIBE_RETRY`.
  - **Why.** Deterministic schedules reproduced these failures of the old
    protocol:
    - a non-last departure removed the pin that covered a producer's
      unpublished crossing, so another producer could overwrite that
      unpublished table;
    - the subscribe walk missed a consumer moving forward, and a producer
      then lapped work that no member would reach;
    - a last consumer leaving during a walk saw the subscriber already
      counted and left the ring unpinned. Counting the subscriber after its
      walk instead left a late pulse behind every member, which stalled
      producers.

    They are in the new `tests/farm/subscription_live.d`, together with the
    scan-order and stale-window cases found while designing the new scan.
  - **Audit.** Three reviews of the implementation converged on one
    hardening: validation acquire-loads the `Es` of the candidate's `Seqt`
    epoch when that epoch lies beyond the candidate, so a fresh subscriber's
    first advance through a spanning table's interior epochs has a
    happens-before edge to their initialization under the C++ memory model,
    not only on multi-copy-atomic hardware (SPEC 6b-c, 6d, 9); under
    sequential consistency the case was unreachable, and the exhaustive
    RC11 litmus `tests/farm/rc11_spanned_attach.py` finds stale-metadata
    executions only without the acquire, all of them RC11-only. New
    deterministic schedules: J1 to J3 and Q interleave a
    discharge with the subscriber's re-read, validation and attach and with
    a `Sub` landing in the discharge's CAS window; K interleaves two
    subscribers on one candidate; X attaches on an exact boundary landing;
    L and LN attach inside a table spanning three boundaries, the latter
    hiding the successor `Es` as a negative control; R drives every
    supported K until accumulated frontier pins refuse the next grant;
    `farm_ordering.d`'s `spannedAttach` reaches the interior-attach path
    through an idle re-walk finisher and a discharger that never read the
    sentinel. D, E, F and G now fail if they miss their requested
    interleaving, every schedule ends by requiring a detached Farm, and the
    schedules also run under TSan. The design record is
    [docs/design/farm-live-lifecycle.md](docs/design/farm-live-lifecycle.md).
  - **Performance.** Paired against the commit before the change on the
    5900XT, the Live lifecycle is neutral: every Farm, Fiber, loop-table,
    `actor_ready` and actor-gate cell stays inside its pair spread, the one
    single-run difference reversed under a function-alignment control, and
    subscribe and unsubscribe cost is measured directly for the first time.
    The record is
    [docs/performance/live-lifecycle-ab-2026-10-28.md](docs/performance/live-lifecycle-ab-2026-10-28.md).
  - **Tests condensed and strengthened.** Torture tests that duplicated
    `antfarm_test.d` runs with the same geometry (T03, T05, T07, T08, T11,
    T12) were folded into those unit tests; T14's K geometry runs inside
    T04. Oracles are per-payload everywhere (`expectCallRange`), quiescent
    state is an exact drained Farm (`expectDrainedFarm`: one `Live` at the
    frontier, no reference, pin, leaf or member), stable root counts equal
    occupied leaves (`checkStableTallies`), and the former `countLive >= 1`
    checks, which could not fail, are gone. T00 is a harness negative
    control for a lost/duplicated pair with balanced totals; T18 no longer
    waits a fixed three seconds per trial; fatal-contract child waits are
    bounded. `make -C tests/farm sanity` runs the deterministic geometry,
    membership, `Live` and capacity checks (`testLiveMembership` at every
    K); invalid selectors exit 64. T28 runs barrier-gated 16- and 32-member
    subscribe/drain/depart cohorts at K=2 and K=16 with real ring reuse; T29
    runs a 24-thread subscribe herd whose arrivals and departures overlap
    production at the 1 MiB ring minimum over about eight laps, counting
    `RETRY`. The torture suite runs in a few seconds instead of ten.
  - **Removed and renamed.** `LIVE` replaces the internal `SUB0` constant,
    and the `plantIfUnprotected` and `releaseRootLeavePulse` helpers are
    gone. Among the test-only `WriteAuditPhase` hooks, `liveRaised`
    replaces `plantChecked` and `plantPublished`, and `subscriberCounted`,
    `subscriberRead`, `subscriberReadMid`, `subscriberValidating` and
    `liveClearing` are new.
- forkjoin: `DispatcherOptions.spillInline` defaults to `true`, and so does
  the C `af_dispatcher_options_default` field `spill_inline`: deque overflow
  runs inline on the forking thread while the deque's contents stay
  stealable. Spilling into the Farm is opt-in. The fwbench `widetree`
  experiment (a 64-wide, depth-4 tree overflowing a 64- or 128-entry deque)
  measured the Farm path 5 to 80% slower than inline at every thread count
  and leaf weight, with about 85% of the overflow running inline anyway: a
  subtree delivered through the Farm runs inside a Farm callback, where
  nothing spills, so it is private below its first level; a larger ring or
  producer quota does not change that share. The harness benchmarks never
  overflow the default 4,096-entry deque, so their numbers are unchanged.
- `MIN_RING_MIB` is 1 (was 2); `AntFarm.create` accepts a 1 MiB ring. The
  [ring size study](docs/performance/ring-size-2026-10-25.md) found the
  ring's cache footprint is its live window, not its length: the headline
  payload cell is flat from 1 to 32 MiB and 25% slower at 64 MiB, above the
  L3; the fork-join harness, loop tables and the Fiber burst are unchanged
  down to 1 MiB (a 16 MiB `parallelFor` table loses 30% to partial admission
  at 1–2 MiB). The quota rule, not the segment floor, is what bounds a small
  ring's producers.
- Fibers: a `GroupHost` lane wakes its consumers when a flush is refused and
  chain-wakes a parked peer after a written batch
  (`FiberReadyLane.noteFlushed`). With a ring the burst could lap, the
  worker whose flush the full ring refused parked without waking anyone, and
  the parked peers' idle views pinned the segments that would have freed it,
  so every worker ended parked with the ring full (a 1 MiB ring hung the
  warm-burst benchmark at 20,000 tasks, 2 MiB at 100,000). Regression:
  `tests/ant_fibers/group_host.d` drains 60,000 tasks through a 1 MiB ring.
- Docs: the parallel-loops guide states the measured positioning of a Farm
  table against the deque loop (fwbench `forkloop`): asynchronous bulk
  admission from any thread, two to four times cheaper for elements of a few
  nanoseconds within one CCD, slower by up to 2.4x once consumers span both
  CCDs, equal from about 500 ns per element; chunk a short table so at least
  two chunks remain per consumer.

/++
 + The per-group host: the one owner of the pool, caller placement, Farms and
 + tokens that `FarmHost` and the fork-join dispatcher build on.
 +
 + A `GroupHost` resolves workers with `FarmHost`'s planner, creates one Farm
 + per selected LLC group (`farmPerGroup`) or one Farm for all of them, pins
 + or confines the caller, starts the pool with the attached worker hooks
 + and installs one `GroupSlot` per group so a worker finds its Farm with
 + `home!GroupSlot()` and a control thread with `farmOf(llc)`. Every thread
 + gets a lazily registered token per Farm from `token(llc)`; a worker's
 + tokens are released after its stop hook, the caller's in `close`.
 + Teardown is ordered: pool shutdown (stop hooks run), the caller's tokens,
 + the registry, the Farms, the caller's affinity.
 +
 + The worker loop is composed from `GroupAttachment`s. With only `@nogc`
 + attachments the pool runs its raw `WorkerBody` lane, and a single
 + attachment's body is installed as is; an attachment with a GC-enabled
 + per-worker hook (`start`, `serve`, `finish`) selects the pool's managed
 + lane, whose pump runs every attachment and parks until the earliest
 + deadline the service hooks report. A consuming attachment subscribes its
 + own view of the worker's home Farm; when none does, the host consumes it.
 + One host owns the process's single pool; a `FarmHost` and a `GroupHost`
 + exclude each other.
 +/
module threadpool.groups;

import antfarm;
import core.atomic;
import core.stdc.stdlib : malloc, free;
import core.thread : Thread;
import core.time : Duration, msecs;
import std.exception : enforce;
import std.typecons : Rebindable;
import threadpool.bins : at, home, install, uninstall, makeBins;
public import threadpool.plan : autoWorkers, CallerPlacement, defaultHostPoolOptions,
    FarmHostException, FarmHostFailed, FarmHostNotDrained, FarmHostResolveException,
    FarmHostTimeout, FarmSizing, HostGroups, WorkerIdle;
import threadpool.plan : gHostClaimed, HostCoreOptions, HostPlan, planHost;
import threadpool.hybrid : anyArmed, ManagedPumpResult, ManagedWorkerHooks, wakeOneArmed,
    wakeOneArmedIn, WorkerBody, WorkerSelf, WorkerStop;
import threadpool.pin : PinOutcome, ThreadAffinity, WorkerPlacement, confineCallingThread,
    restoreCallingThread;
import threadpool.pool : CacheAwarePool, Director, PoolOptions;
import threadpool.resolution : GroupDisposition, PoolResolution;
import threadpool.topology : liveTopology, ProcessorId, TopologySnapshot;
import threadpool.worker : gRunFlag;

/// One LLC group's Farm, installed on the threadpool registry.
struct GroupSlot
{
    AntFarm* farm;  /// this group's Farm (shared by every group without `farmPerGroup`)
    ushort llc;     /// the group
    uint farmIndex; /// index into `GroupHost.farms`
}

/// What a GC-enabled service hook did in one step.
struct GroupServiceResult
{
    /// Something ran, was published, delivered or retired.
    bool progress;
    /// Earliest deadline the worker should wake for, in `MonoTime` ticks;
    /// `long.max` for none.
    long deadlineTicks = long.max;
}

/// One participant in the host's worker loop. `@nogc` hooks run in either
/// lane; a GC-enabled per-worker hook (`start`, `serve`, `finish`) selects
/// the managed lane. `install`/`uninstall` run on the control thread and
/// select nothing.
struct GroupAttachment
{
    /// For reports.
    string name;
    /// `@nogc` per-worker step; true means it made progress. Keeps the pool's
    /// arm/recheck contract: the pool arms the worker's wait slot and calls
    /// once more before parking.
    WorkerBody body;
    /// `@nogc`, once per worker after its loop, before its tokens are released.
    WorkerStop stop;
    /// `body` subscribes the worker's own view of its home Farm (and `stop`
    /// unsubscribes it). When no attachment consumes, the host does.
    bool consumes;
    /// Control thread, after the Farms and registry exist and before the pool
    /// starts; build per-Farm state here. Either lane.
    void delegate(GroupHost host) install;
    /// Control thread, after the pool stopped and before the Farms are
    /// destroyed. Either lane.
    void delegate(GroupHost host) uninstall;
    /// Once per worker before its first step. Managed lane.
    void delegate(WorkerSelf* worker) start;
    /// Per step, after the `@nogc` bodies. Managed lane.
    GroupServiceResult delegate(WorkerSelf* worker) serve;
    /// Once per worker after its loop, before `stop`. Managed lane.
    void delegate(WorkerSelf* worker) finish;

    /// Needs the pool's managed lane: a GC-enabled hook runs on workers.
    @property bool managed() const @nogc nothrow
    {
        return start !is null || serve !is null || finish !is null;
    }
}

/// Everything `GroupHost` reads. `.init` is one Farm, automatic group,
/// autoWorkers, confined caller, parked workers.
struct GroupHostOptions
{
    /// The worker loop's participants, in step order. Required when
    /// `workers != 0`; the `(options, body, stop)` constructor prepends one.
    GroupAttachment[] attachments;
    /// Pool workers in total across the selected groups. 0 = no pool.
    uint workers = autoWorkers;
    /// Which groups supply workers: `automatic`, `only`, `span`, `all`.
    HostGroups groups;
    /// Caller placement; `callerProcessor` overrides it with one exact CPU.
    CallerPlacement caller = CallerPlacement.confine;
    /// Count the calling thread against the home group's automatic worker
    /// budget (`workers == autoWorkers`), spawning one fewer home worker
    /// (clamped to at least 1) so the group's unstaffed CPU stays free for
    /// other threads. No-op under `CallerPlacement.unchanged`, an explicit
    /// `callerProcessor`, or a masked `CallerPlacement.pin` (which already
    /// removes a CPU from the home set).
    bool callerCounted = false;
    /// Pin the caller to this processor and keep it out of the worker set.
    /// `ProcessorId(ushort.max, ushort.max)` leaves placement to `caller`.
    ProcessorId callerProcessor = ProcessorId(ushort.max, ushort.max);
    /// The caller will subscribe a view (counted in the Farm's consumers).
    bool callerConsumes = false;
    /// Idle policy of pool workers.
    WorkerIdle idle = WorkerIdle.park;
    /// Park bound for `WorkerIdle.park`; `Duration.max` parks until woken.
    Duration idleTimeout = 1.msecs;
    /// CPU filters and QoS. Hooks must be empty; the host installs them.
    PoolOptions pool = defaultHostPoolOptions;
    /// Farm geometry, applied to every Farm. `extraSmallProducers` is on
    /// top of one token per participant per Farm: the caller and, with
    /// `workerTokens`, every worker.
    FarmSizing farm;
    /// Workers may publish through `groupToken`, so every Farm plans one
    /// small-tier token per worker. False plans only the caller's token plus
    /// `extraSmallProducers` (`FarmHost`, whose workers only consume), so the
    /// Farm itself refuses a producer beyond the plan.
    bool workerTokens = true;
    /// One Farm per selected group, consumed only by that group's workers;
    /// false shares one Farm among every selected group.
    bool farmPerGroup = false;
    /// Opt-in cross-group Farm stealing (requires `farmPerGroup`): when a
    /// worker's home Farm is empty, it may temporarily subscribe to a remote
    /// group's Farm whose write tail moved, drain while home stays quiet, and
    /// unsubscribe immediately on leave. Every Farm is sized for worst-case
    /// concurrent consumers (`totalWorkers + external`).
    bool allowCrossGroupSteal = false;
}

private __gshared GroupAttachment[] gAttachments;
private __gshared bool gHostConsumes; // no attachment consumes: the host's view does
package(threadpool) __gshared bool gAllowCrossGroupSteal;
package(threadpool) shared ulong gStealEpoch;
private ulong[32] tStealSeenWt;
private ulong tStealEpoch;
private uint tStealNext;
package(threadpool) ConsumerView tHostView;
package(threadpool) bool tHostSubscribed;

/// Ensure the calling worker holds a subscribed view of its home Farm.
/// Returns 0 if already subscribed, 1 if freshly subscribed, `long.min` if
/// no slot/Farm is installed, or the negative `ConsumerView.subscribe` error.
pragma(inline, true)
package(threadpool) long ensureHostView() @nogc nothrow
{
    if (tHostSubscribed) return 0;
    auto slot = home!GroupSlot();
    if (slot is null || slot.farm is null) return long.min;
    immutable result = tHostView.subscribe(slot.farm);
    if (result < 0) return result;
    tHostSubscribed = true;
    return 1;
}

/// Unsubscribe the calling worker's host-owned Farm view, if subscribed.
package(threadpool) void releaseHostView(WorkerSelf* = null) @nogc nothrow
{
    if (!tHostSubscribed) return;
    tHostView.unsubscribe();
    tHostSubscribed = false;
}

// Raw lane, one attachment: its body is installed directly, so the fork-join
// dispatcher's loop is byte-identical to a pool it ran alone on.
private void groupStop(WorkerSelf* self) @nogc nothrow
{
    foreach (ref a; gAttachments)
        if (a.stop !is null) a.stop(self);
    releaseThreadTokens();
}

// Raw lane, several `@nogc` attachments.
private bool groupRawBody(WorkerSelf* self) @nogc nothrow
{
    bool progress;
    foreach (ref a; gAttachments)
        if (a.body !is null && a.body(self)) progress = true;
    return progress;
}

/// Try to steal work from a remote group's Farm when `allowCrossGroupSteal` is
/// enabled and the calling worker's home Farm is empty. Uses a pinless write-tail
/// hint before temporarily subscribing with `subscribeOnce`, drains while the
/// home Farm stays quiet, and unsubscribes unconditionally before returning so
/// no remote Farm is ever pinned during home work or parking. True only when
/// this call ran work from a remote Farm; a visit that found every table
/// already claimed moves on to the next group and, if none has work, is false.
///
/// Called automatically by `FarmHost` and managed host-consumed `GroupHost`
/// loops; custom consuming `WorkerBody` attachments may call it after their
/// local `consumeNext()` returns `false`.
bool stealRemoteFarm(WorkerSelf* self = null) @nogc nothrow
{
    if (!gAllowCrossGroupSteal || inFarmCallback()) return false;
    auto slot = home!GroupSlot();
    if (slot is null) return false;
    auto farms = gFarms;
    immutable n = farms.length;
    if (n < 2) return false;

    immutable epoch = atomicLoad!(MemoryOrder.acq)(gStealEpoch);
    if (tStealEpoch != epoch)
    {
        tStealSeenWt[] = 0;
        tStealEpoch = epoch;
        tStealNext = self !is null ? self.workerIndex : 0;
    }

    immutable homeIdx = slot.farmIndex;
    auto homeFarm = slot.farm;
    immutable homeWt = homeFarm !is null ? atomicLoad!(MemoryOrder.raw)(homeFarm.Wt) : 0;

    foreach (step; 0 .. n)
    {
        immutable idx = (tStealNext + step) % n;
        if (idx == homeIdx) continue;
        auto rf = farms[idx];
        if (rf is null) continue;
        immutable wt = atomicLoad!(MemoryOrder.raw)(rf.Wt);
        if (idx < tStealSeenWt.length && wt == tStealSeenWt[idx])
            continue;

        ConsumerView view;
        if (view.subscribeOnce(rf) < 0)
            continue;
        scope (exit) view.unsubscribe();

        for (;;)
        {
            if (view.consumeNext())
            {
                if (homeFarm !is null && atomicLoad!(MemoryOrder.raw)(homeFarm.Wt) != homeWt)
                    break;
                if (atomicLoad!(MemoryOrder.acq)(gRunFlag) == 0)
                    break;
                continue;
            }
            // Remote drained and swept; record reached frontier.
            if (idx < tStealSeenWt.length)
                tStealSeenWt[idx] = view.nextSeq;
            break;
        }
        tStealNext = cast(uint)((idx + 1) % n);
        // consumeNext is also true for a table the view only stepped past
        // (complete, or every run claimed by that group's own workers): a
        // visit that claimed nothing is not progress, or a thief would never
        // park while another group publishes work its own workers keep up with.
        if (view.claimedRuns != 0) return true;
        if (homeFarm !is null && atomicLoad!(MemoryOrder.raw)(homeFarm.Wt) != homeWt)
            return false;
    }
    return false;
}

private bool hostConsume(WorkerSelf* self = null) @nogc nothrow
{
    immutable r = ensureHostView();
    if (r == long.min) return false;
    if (r < 0) fatal("GroupHost: worker view subscription failed");
    return tHostView.consumeNext() || stealRemoteFarm(self);
}

// Managed lane: every attachment per step; park until the earliest deadline.
private void groupManagedStart(WorkerSelf* self)
{
    foreach (ref a; gAttachments)
        if (a.start !is null) a.start(self);
}

private ManagedPumpResult groupManagedPump(WorkerSelf* self)
{
    bool progress;
    long deadline = long.max;
    if (gHostConsumes && hostConsume(self)) progress = true;
    foreach (ref a; gAttachments)
        if (a.body !is null && a.body(self)) progress = true;
    foreach (ref a; gAttachments)
        if (a.serve !is null)
        {
            auto r = a.serve(self);
            if (r.progress) progress = true;
            if (r.deadlineTicks < deadline) deadline = r.deadlineTicks;
        }
    if (progress) return ManagedPumpResult.again();
    return deadline != long.max ? ManagedPumpResult.until(deadline) : ManagedPumpResult.idle();
}

private void groupManagedStop(WorkerSelf* self)
{
    foreach (ref a; gAttachments)
        if (a.finish !is null) a.finish(self);
    foreach (ref a; gAttachments)
        if (a.stop !is null) a.stop(self);
    releaseHostView();
    releaseThreadTokens();
}

// Per thread: one lazily registered token per Farm.
private Token* tTokens;
private size_t tTokenCount;
package(threadpool) __gshared AntFarm*[] gFarms;

/// Releases the calling thread's tokens on every Farm. Called for workers
/// after their stop hook and for the caller in `close`; call it yourself
/// on any other thread that used `token` before the host closes.
void releaseThreadTokens() @nogc nothrow
{
    if (tTokens is null) return;
    foreach (i; 0 .. tTokenCount)
        if (tTokens[i].valid && i < gFarms.length && gFarms[i] !is null)
            gFarms[i].unregisterProducer(tTokens[i]);
    free(tTokens);
    tTokens = null;
    tTokenCount = 0;
}

/// The Farm of group `llc` from the installed registry, or null. Usable on
/// a worker before the constructor that started it has returned.
AntFarm* groupFarmOf(ushort llc) @nogc nothrow
{
    auto slot = at!GroupSlot(llc);
    return slot is null ? null : slot.farm;
}

/// The calling thread's small-tier token on group `llc`'s Farm, registered
/// on first use and released by `releaseThreadTokens` (after a worker's stop
/// hook, in `close` for the caller). Fatal when the Farm has no slot left.
ref Token groupToken(ushort llc) @nogc nothrow
{
    import core.lifetime : emplace;
    auto slot = at!GroupSlot(llc);
    if (slot is null) fatal("GroupHost.token: group has no Farm");
    if (tTokens is null)
    {
        tTokenCount = gFarms.length;
        tTokens = cast(Token*) malloc(tTokenCount * Token.sizeof);
        if (tTokens is null) fatal("GroupHost.token: allocation failed");
        foreach (i; 0 .. tTokenCount) emplace(&tTokens[i]);
    }
    auto t = &tTokens[slot.farmIndex];
    if (!t.valid)
    {
        *t = slot.farm.registerProducer(Tier.small);
        if (!t.valid) fatal("GroupHost.token: producer registration failed (extraSmallProducers)");
    }
    return *t;
}

/// The host. Construct it with attachments (or one worker body); `close` it
/// from the same thread.
final class GroupHost
{
    /// The worker selection `options` would start (the test seam is
    /// `FarmHost.resolve` with the mapped options).
    static PoolResolution resolve(const GroupHostOptions options)
    {
        return planHost(liveTopology(), coreOptions(options)).resolution;
    }

    /// As `this(options)` with one consuming `@nogc` attachment, `body`/`stop`,
    /// prepended to `options.attachments`.
    this(GroupHostOptions options, WorkerBody body, WorkerStop stop = null)
    {
        enforce(body !is null, "GroupHost: null worker body");
        options.attachments = GroupAttachment("worker body", body, stop, true) ~ options.attachments;
        this(options);
    }

    /// Plan, create the Farms, install the registry, place the caller, run
    /// the attachments' `install` hooks and start the pool. All or nothing.
    this(GroupHostOptions options)
    {
        this(cast(HostPlan) null, options);
    }

    /// Construct using an already-computed `HostPlan` (used by `FarmHost` to
    /// avoid planning twice).
    package(threadpool) this(HostPlan precomputedPlan, GroupHostOptions options)
    {
        import std.format : format;

        director_ = Director.init;
        options_ = options;
        foreach (ref a; options.attachments)
            enforce(a.body !is null || a.managed, "GroupHost: an attachment needs a body or a managed hook");
        if (options.workers != 0 && options.attachments.length == 0)
            throw new FarmHostException("GroupHost: workers need at least one attachment");
        ref const(TopologySnapshot) snap = liveTopology();
        plan_ = precomputedPlan !is null ? precomputedPlan : planHost(snap, coreOptions(options));
        resolution_ = plan_.resolution;
        control_ = Thread.getThis();
        groups_ = plan_.groups.dup;
        immutable explicitCaller = options.callerProcessor.lp != ushort.max;
        if (groups_.length == 0)
        {
            // No workers: the caller's own group, for the one Farm.
            auto lp = explicitCaller ? snap.byId(options.callerProcessor) : null;
            groups_ = [lp !is null ? lp.llcIndex : cast(ushort) 0];
        }
        callerGroup_ = groups_[0];
        if (explicitCaller)
        {
            auto lp = snap.byId(options.callerProcessor);
            enforce(lp !is null && snap.isEligible(*lp),
                format("GroupHost: callerProcessor %s is unknown or ineligible", options.callerProcessor));
            enforce(resolution_.placement == WorkerPlacement.free
                    || !resolution_.isAccepted(options.callerProcessor),
                "GroupHost: callerProcessor is also a worker CPU");
            callerCpus_ = [options.callerProcessor];
            callerPlacement_ = CallerPlacement.pin;
            callerGroup_ = lp.llcIndex;
            // A caller alone in its group still needs a Farm there.
            bool present;
            foreach (gi; groups_) if (gi == callerGroup_) present = true;
            if (!present) groups_ ~= callerGroup_;
        }
        else
        {
            callerCpus_ = plan_.callerCpus.dup;
            callerPlacement_ = plan_.caller;
        }
        // Claim before the failure guard: undoConstruction releases the
        // calling thread's tokens and clears the Farm registry, which belong
        // to whichever host is open, so a rejected host must leave first.
        // The registry is process-wide even without a pool to claim.
        if (gFarms !is null)
            throw new FarmHostException("GroupHost: another GroupHost is open [" ~ plan_.summary() ~ "]");
        if (plan_.workers != 0)
        {
            if (!cas(&gHostClaimed, false, true))
                throw new FarmHostException("GroupHost: another host owns the pool [" ~ plan_.summary() ~ "]");
            claimed_ = true;
        }
        scope (failure) undoConstruction();

        createFarms();
        installSlots();
        if (callerPlacement_ != CallerPlacement.unchanged)
        {
            immutable outcome = confineCallingThread(callerCpus_, previousAffinity_);
            affinityChanged_ = previousAffinity_.captured;
            if (outcome != PinOutcome.pinned)
                throw new FarmHostException(format("GroupHost: caller %s to %s failed: %s",
                    callerPlacement_, callerCpus_, outcome));
        }
        foreach (i, ref a; options_.attachments)
        {
            if (a.install !is null) a.install(this);
            installedThrough_ = i + 1; // so a failure undoes exactly the installed prefix
        }
        if (plan_.workers != 0)
            startPool();
        open_ = true;
    }

    /// The worker loop's participants.
    @property const(GroupAttachment)[] attachments() const @nogc nothrow { return options_.attachments; }
    /// The pool runs its managed lane (a GC-enabled attachment hook exists).
    @property bool managedLane() const @nogc nothrow
    {
        foreach (ref a; options_.attachments) if (a.managed) return true;
        return false;
    }

    // ---- inspection ----------------------------------------------------------

    /// The started worker selection (the pool's own after start).
    @property const(PoolResolution) resolution() const @nogc nothrow { return resolution_; }
    /// The caller's pin or confine set; empty when unchanged.
    @property const(ProcessorId)[] callerCpus() const @nogc nothrow { return callerCpus_; }
    /// Selected groups, home first.
    @property const(ushort)[] groups() const @nogc nothrow { return groups_; }
    /// The group the caller is placed in (the home group, or the group of
    /// `callerProcessor`).
    @property ushort callerGroup() const @nogc nothrow { return callerGroup_; }
    /// Pool workers started.
    @property uint workers() const @nogc nothrow { return cast(uint) resolution_.workers.length; }
    /// The pool, or null with no workers.
    @property CacheAwarePool pool() @nogc nothrow { return pool_; }
    /// The pool's Director, held for the host's life; empty without workers
    /// or after `stopWorkers`. Lend it; do not `move` it out.
    @property ref Director director() return @nogc nothrow { return director_; }
    /// False once `close` ran.
    @property bool isOpen() const @nogc nothrow { return open_; }
    /// The planner's one-line summary.
    string summary() const { return plan_.summary(); }

    /// The Farms, one per group with `farmPerGroup`, otherwise one.
    @property AntFarm*[] farms() @nogc nothrow { return farms_; }
    /// The Farm group `llc` publishes into and consumes from; null for a
    /// group the host did not select.
    AntFarm* farmOf(ushort llc) @nogc nothrow
    {
        return groupFarmOf(llc);
    }
    /// The calling worker's Farm (`home!GroupSlot`), or the caller's.
    AntFarm* homeFarm() @nogc nothrow
    {
        if (auto slot = home!GroupSlot()) return slot.farm;
        return farmOf(callerGroup_);
    }

    // ---- tokens ---------------------------------------------------------------

    /// The calling thread's small-tier token on group `llc`'s Farm,
    /// registered on first use (`groupToken`). Fatal when the Farm has no
    /// slot left: the planned count is participants plus
    /// `FarmSizing.extraSmallProducers`.
    ref Token token(ushort llc) @nogc nothrow
    {
        return groupToken(llc);
    }

    /// True when cross-group Farm stealing is enabled (`farmPerGroup` +
    /// `allowCrossGroupSteal`).
    @property bool allowCrossGroupSteal() const @nogc nothrow { return options_.allowCrossGroupSteal; }

    // ---- waking -------------------------------------------------------------

    /// Wakes one armed or parked worker; false when none is armed.
    bool wakeOne() @nogc nothrow { return wakeOneArmed(); }
    /// Wakes one armed or parked worker of group `llc`; false when none in
    /// group `llc` is armed. Strict to group `llc`.
    bool wakeOneIn(ushort llc) @nogc nothrow { return wakeOneArmedIn(llc); }
    /// Wakes one armed or parked worker of group `llc` if any; otherwise,
    /// when `allowCrossGroupSteal` is enabled, falls back to waking any armed
    /// worker across groups. False when none is armed.
    bool wakeOnePrefer(ushort llc) @nogc nothrow
    {
        if (wakeOneArmedIn(llc)) return true;
        return options_.allowCrossGroupSteal && wakeOneArmed();
    }
    /// The hot-path test before `wakeOne`.
    bool anyWorkerArmed() @nogc nothrow { return anyArmed(); }
    /// Wakes every worker.
    void wakeAll() @nogc nothrow { if (pool_ !is null) pool_.wakeAll(); }
    /// Wakes the workers of group `llc`.
    void wakeLlc(ushort llc) @nogc nothrow { if (pool_ !is null) pool_.wakeLlc(llc); }

    // ---- teardown -------------------------------------------------------------

    /// Stop and join the workers, keeping the registry and Farms alive so a
    /// native host can return borrowed views/tokens before `close`. Does not
    /// drain application work; establish application completion first. Only
    /// the control thread may call it. Repeated calls are harmless.
    void stopWorkers()
    {
        enforce(Thread.getThis() is control_, "GroupHost.stopWorkers: control thread required");
        if (poolRunning_)
        {
            director_ = Director.init;
            pool_.shutdown();
            poolRunning_ = false;
        }
    }

    /// Shut the pool down (stop hooks run and release worker tokens), release
    /// the caller's tokens, uninstall the registry, destroy the Farms and
    /// restore the caller's affinity. Control thread only; a no-op once closed.
    void close()
    {
        if (!open_) return;
        open_ = false;
        undoConstruction();
    }

    /// `close` that leaks the Farms: stop and join the workers, run the
    /// attachments' `uninstall`, release the caller's tokens, uninstall the
    /// registry, restore the caller's affinity and release the pool claim,
    /// but leave every Farm alive for borrowers that were never drained
    /// (`FarmHost.abandon`). Control thread only; a no-op once closed.
    void abandon()
    {
        if (!open_) return;
        open_ = false;
        leakFarms_ = true;
        undoConstruction();
    }

private:
    GroupHostOptions options_;
    HostPlan plan_;
    Rebindable!(const PoolResolution) resolution_;
    ushort[] groups_;
    ushort callerGroup_;
    CallerPlacement callerPlacement_;
    const(ProcessorId)[] callerCpus_;
    AntFarm*[] farms_;
    GroupSlot[] slots_;
    bool installed_, claimed_, poolRunning_, affinityChanged_, open_, leakFarms_;
    size_t installedThrough_;
    CacheAwarePool pool_;
    Director director_;
    ThreadAffinity previousAffinity_;
    Thread control_;

    static HostCoreOptions coreOptions(const GroupHostOptions o)
    {
        HostCoreOptions m;
        m.workers = o.workers;
        m.groups = cast(HostGroups) o.groups;
        m.farmPerGroup = o.farmPerGroup;
        m.allowCrossGroupSteal = o.allowCrossGroupSteal;
        immutable explicitCaller = o.callerProcessor.lp != ushort.max;
        m.caller = explicitCaller ? CallerPlacement.unchanged : o.caller;
        m.callerCounted = o.callerCounted;
        m.callerConsumes = o.callerConsumes;
        m.idle = o.idle;
        m.idleTimeout = o.idleTimeout;
        m.pool = cast(PoolOptions) o.pool;
        if (explicitCaller && m.pool.processors.length == 0)
        {
            // Keep the caller's CPU out of the worker set when the filter is open.
            const snap = CacheAwarePool.topology();
            ProcessorId[] rest;
            foreach (ref p; snap.processors)
                if (snap.isEligible(p) && ProcessorId.of(p) != o.callerProcessor) rest ~= ProcessorId.of(p);
            m.pool.processors = rest;
        }
        m.farm = o.farm;
        return m;
    }

    void createFarms()
    {
        immutable callerConsumes = options_.callerConsumes || plan_.workers == 0;
        immutable participants = (options_.workerTokens ? cast(uint) resolution_.workers.length : 0) + 1;
        immutable smallProducers = participants + options_.farm.extraSmallProducers;
        // Every consuming attachment subscribes its own view per worker; the
        // host's own view stands in when none does.
        uint viewsPerWorker;
        foreach (ref a; options_.attachments) if (a.consumes) ++viewsPerWorker;
        if (viewsPerWorker == 0) viewsPerWorker = 1;
        const f = options_.farm;
        if (options_.farmPerGroup)
        {
            foreach (g; groups_)
            {
                immutable localWorkers = resolution_.workerCountIn(g);
                immutable remoteStealers = options_.allowCrossGroupSteal
                    ? cast(uint)(resolution_.workers.length - localWorkers) : 0;
                uint consumers = localWorkers * viewsPerWorker + remoteStealers
                    + (callerConsumes && g == callerGroup_ ? 1 : 0) + f.extraConsumers;
                farms_ ~= createOne(consumers == 0 ? 1 : consumers, smallProducers, g);
            }
        }
        else
        {
            uint consumers = cast(uint) resolution_.workers.length * viewsPerWorker
                + (callerConsumes ? 1 : 0) + f.extraConsumers;
            farms_ ~= createOne(consumers == 0 ? 1 : consumers, smallProducers, groups_[0]);
        }
        gFarms = farms_;
    }

    AntFarm* createOne(uint consumers, uint smallProducers, ushort llc)
    {
        import std.format : format;

        const f = options_.farm;
        FarmCreateError error;
        auto farm = AntFarm.tryCreate(f.ringMiB, f.k, consumers, f.bulkProducers, f.quotaBulk,
            smallProducers, f.quotaSmall, f.smallThreshold, f.hugePages, &error);
        if (farm is null)
            throw new FarmHostException(format("GroupHost: Farm for group %s failed (%s): %s",
                llc, error.kind, error.detail));
        return farm;
    }

    void installSlots()
    {
        auto groups = groups_;
        auto farms = farms_;
        immutable perGroup = options_.farmPerGroup;
        slots_ = makeBins!GroupSlot(resolution_, (ref const GroupDisposition g) {
            GroupSlot s;
            s.llc = g.llcIndex;
            foreach (i, llc; groups)
                if (llc == g.llcIndex)
                {
                    s.farmIndex = perGroup ? cast(uint) i : 0;
                    s.farm = farms[s.farmIndex];
                }
            return s;
        });
        install(slots_, resolution_);
        installed_ = true;
    }

    void startPool()
    {
        auto poolOptions = options_.pool;
        gAttachments = options_.attachments;
        gHostConsumes = true;
        foreach (ref a; gAttachments) if (a.consumes) gHostConsumes = false;
        gAllowCrossGroupSteal = options_.allowCrossGroupSteal && farms_.length > 1;
        atomicOp!"+="(gStealEpoch, 1u);
        poolOptions.workerBody = null;
        poolOptions.workerStop = null;
        poolOptions.managedWorker = ManagedWorkerHooks.init;
        if (managedLane)
        {
            poolOptions.managedWorker.start = &groupManagedStart;
            poolOptions.managedWorker.pump = &groupManagedPump;
            poolOptions.managedWorker.stop = &groupManagedStop;
        }
        else
        {
            enforce(!gHostConsumes, "GroupHost: a raw-lane host needs a consuming attachment");
            poolOptions.workerBody = gAttachments.length == 1 ? gAttachments[0].body : &groupRawBody;
            poolOptions.workerStop = &groupStop;
        }
        pool_ = new CacheAwarePool(poolOptions);
        try
            pool_.start(cast(PoolResolution) resolution_);
        catch (Exception e)
            throw new FarmHostException("GroupHost: pool start failed: " ~ e.msg, e);
        poolRunning_ = true;
        director_ = pool_.director();
        resolution_ = pool_.resolution;
        if (options_.idle == WorkerIdle.spin)
            director_.spin();
        else if (options_.idleTimeout == Duration.max)
            director_.wait();
        else
            director_.sleep(options_.idleTimeout);
    }

    void undoConstruction()
    {
        stopWorkers();
        // Reverse order, over the prefix whose install ran.
        foreach_reverse (i; 0 .. installedThrough_)
            if (options_.attachments[i].uninstall !is null) options_.attachments[i].uninstall(this);
        installedThrough_ = 0;
        gAttachments = null;
        gAllowCrossGroupSteal = false;
        releaseThreadTokens(); // the caller's
        if (installed_)
        {
            uninstall!GroupSlot();
            installed_ = false;
        }
        gFarms = null;
        if (!leakFarms_)
            foreach (f; farms_) if (f !is null) f.destroy();
        farms_ = null;
        if (affinityChanged_)
            cast(void) restoreCallingThread(previousAffinity_);
        affinityChanged_ = false;
        if (claimed_)
        {
            claimed_ = false;
            atomicStore!(MemoryOrder.rel)(gHostClaimed, false);
        }
    }
}

/++
 + Shared host planning, option types, sizing and exceptions for `FarmHost` and
 + `GroupHost`. Public types are re-exported by `threadpool.host`,
 + `threadpool.groups` and `threadpool`.
 +/
module threadpool.plan;

import core.time : Duration, msecs;

import antfarm : AntFarm, FarmCreateFailure, DEFAULT_SMALL_TABLE_THRESHOLD, DEFAULT_HUGE_PAGES,
    MAX_CONSUMERS_LIMIT;
import threadpool.pin : WorkerPlacement;
import threadpool.pool : PoolOptions, poolAutoWorkers = autoWorkers;
import threadpool.resolution : GroupTake, PoolResolution, Reject, autoWorkersOf, reasonsText,
    resolvePool;
import threadpool.topology : ProcessorId, TopologySnapshot, formatCpuList;

/// `FarmHostOptions.workers` sentinel: the automatic count of every selected
/// group's set. A set of one or two CPUs is fully staffed; a larger one
/// leaves one CPU in eight, and at least one, without a worker
/// (`autoWorkersOf`). The same sentinel as `PoolOptions.workers` takes.
alias autoWorkers = poolAutoWorkers;

/// What an idle pool worker does after its final empty check.
/// Non-exhaustive: do not `final switch` on it.
enum WorkerIdle : ubyte
{
    /// Park. Host publication wrappers and `wake()` wake workers at once;
    /// raw-token publications are picked up within `idleTimeout`.
    park,
    /// Busy-poll with `pause` (Director `spin`). No wake cost on submit;
    /// every worker burns its CPU for the host's lifetime.
    spin,
}

/// Where the calling (control) thread may run while the host has workers.
/// Non-exhaustive: do not `final switch` on it.
enum CallerPlacement : ubyte
{
    /// Restrict the caller's affinity to the home group's online, in-scope
    /// CPUs, SMT siblings included. By default the caller runs on the CPU the
    /// automatic worker count leaves unstaffed; set `callerCounted` to count
    /// the caller against the home group's automatic worker budget instead,
    /// leaving that unstaffed CPU free for the OS and other threads. Restored
    /// by close.
    confine,
    /// Pin the caller to one CPU. Under `WorkerPlacement.group` or `pin`
    /// that is the home set's last CPU, taken out of the set; a set of one
    /// CPU gives a home-group CPU outside the set, else the shared one.
    /// Under `WorkerPlacement.free` no mask keeps workers off it, which
    /// `FarmHost.toString` notes. Restored by close.
    pin,
    /// Leave the caller's affinity alone. `FarmHost.toString` notes that
    /// the caller is an external participant that may run in another group.
    unchanged,
}

/// Which physical groups (llcIndex) supply workers. `.init` is `automatic`.
struct HostGroups
{
    /// The accepted group with the most accepted CPUs; ties go to the lowest index.
    static HostGroups automatic() pure nothrow @safe
    {
        return HostGroups.init;
    }

    /// Exactly this group. `FarmHostResolveException` if it has no accepted CPU.
    static HostGroups only(ushort llc) pure nothrow @safe
    {
        HostGroups g;
        g.kind = Kind.only;
        g.llcs = [llc];
        return g;
    }

    /// One Farm consumed from several groups: deliberately cross-group.
    /// `llcs[0]` is the home group (caller placement, the Farm's home). Every
    /// worker from another group is a foreign consumer in `FarmHost.summary`.
    static HostGroups span(const(ushort)[] llcs) pure @safe
    {
        HostGroups g;
        g.kind = Kind.span;
        g.llcs = llcs.idup;
        return g;
    }

    /// Every group with an accepted CPU, the one with the most first (home).
    /// With `farmPerGroup` (`GroupHostOptions`, `FarmHostOptions`) each group
    /// gets its own Farm; otherwise every group consumes the one Farm.
    static HostGroups all() pure nothrow @safe
    {
        HostGroups g;
        g.kind = Kind.all;
        return g;
    }

    /// Every group with an accepted CPU, with `home` first (the caller's
    /// placement group and, without `farmPerGroup`, the Farm's home).
    /// `FarmHostResolveException` if `home` does not exist or has no
    /// accepted CPU.
    static HostGroups all(ushort home) pure nothrow @safe
    {
        HostGroups g;
        g.kind = Kind.all;
        g.llcs = [home];
        return g;
    }

    package(threadpool) enum Kind : ubyte { automatic, only, span, all }
    package(threadpool) Kind kind;
    package(threadpool) const(ushort)[] llcs;
}

/// Farm geometry. Participant counts are computed by the host; the fields
/// here only add to them.
struct FarmSizing
{
    uint  ringMiB  = 8;                              /// as AntFarm.create
    uint  k        = 8;                              /// as AntFarm.create
    ulong quotaSmall = 4096;                         /// as AntFarm.create
    uint  extraSmallProducers = 0;                   /// tokens from registerProducer(Tier.small)
    uint  bulkProducers = 0;                         /// maxBulk; 0 disables the bulk tier
    ulong quotaBulk = 0;                             /// as AntFarm.create
    /// Views subscribed outside the host. They must unsubscribe before
    /// `close()`/`abandon()`; the host cannot see them.
    uint  extraConsumers = 0;
    uint  smallThreshold = DEFAULT_SMALL_TABLE_THRESHOLD; /// as AntFarm.create
    bool  hugePages = DEFAULT_HUGE_PAGES;            /// environment-overridable as today
}

/// `PoolOptions.init` with `skipSmtSiblings = true`: one worker per core,
/// siblings left to the confined caller and the OS.
enum PoolOptions defaultHostPoolOptions = () {
    PoolOptions o;
    o.skipSmtSiblings = true;
    return o;
}();

/// A host operation failed. The message carries the plan summary when one
/// exists.
class FarmHostException : Exception
{
    /// `next` is the underlying exception, if any.
    this(string msg, Throwable next = null, string file = __FILE__, size_t line = __LINE__)
        @safe pure nothrow
    {
        super(msg, file, line, next);
    }
}

/// Ordered close was refused before teardown. Repair the precondition and retry.
class FarmHostNotDrained : FarmHostException
{
    /// The host remains open and usable; the message names each busy resource.
    this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
    {
        super(msg, null, file, line);
    }
}

/// The options cannot be satisfied on this topology; nothing was created.
/// Thrown by `FarmHost.resolve` and the constructor.
class FarmHostResolveException : FarmHostException
{
    const(string)[] problems; /// every problem found, in check order

    /// Message: "FarmHost options rejected: " and the problems.
    this(const(string)[] problems, string file = __FILE__, size_t line = __LINE__)
        @safe pure
    {
        import std.array : join;

        super("FarmHost options rejected: " ~ problems.join("; "), null, file, line);
        this.problems = problems;
    }
}

/// A `waitUntil` deadline expired. The host is still open with consumers
/// running: escalate (cancel) and wait again, or `abandon()`.
class FarmHostTimeout : FarmHostException
{
    Duration waited; /// the deadline that expired

    /// `waited` is the timeout that applied.
    this(string msg, Duration waited, string file = __FILE__, size_t line = __LINE__)
        @safe pure nothrow
    {
        super(msg, null, file, line);
        this.waited = waited;
    }
}

/// Pool workers failed (a hook threw); the consumers are gone.
class FarmHostFailed : FarmHostException
{
    Throwable[] workerFailures; /// as `CacheAwarePool.workerFailures`

    /// `next` is the first worker failure, if any.
    this(string msg, Throwable[] workerFailures, string file = __FILE__, size_t line = __LINE__)
        @safe pure nothrow
    {
        super(msg, workerFailures.length ? workerFailures[0] : null, file, line);
        this.workerFailures = workerFailures;
    }
}

/// Process-wide claim on the single live host pool.
package(threadpool) shared bool gHostClaimed;

/// Planning-relevant options shared by `FarmHostOptions` and `GroupHostOptions`.
package(threadpool) struct HostCoreOptions
{
    uint workers = autoWorkers;
    HostGroups groups;
    bool farmPerGroup = false;
    bool allowCrossGroupSteal = false;
    CallerPlacement caller = CallerPlacement.confine;
    bool callerCounted = false;
    bool callerConsumes = false;
    WorkerIdle idle = WorkerIdle.park;
    Duration idleTimeout = 1.msecs;
    Duration waitTimeout = Duration.max;
    PoolOptions pool = defaultHostPoolOptions;
    FarmSizing farm;
    uint maxEmitRounds = 16;
}

/// Internal: the full host placement `planHost` computes. The public views
/// are `FarmHost.resolve`, `resolution`, `callerCpus`, `summary` and
/// `toString`.
package(threadpool) final class HostPlan
{
    const HostCoreOptions options;     /// as given
    const PoolResolution  candidates;  /// user filters over every group
    /// `candidates` narrowed to the selected groups' sets and their worker
    /// counts; every other candidate is `Reject.notSelected`. Never null.
    PoolResolution        resolution;
    ushort                farmGroup;   /// 0 and meaningless when workers == 0
    const(ushort)[]       groups;      /// groups supplying workers, home first
    CallerPlacement       caller;      /// effective (unchanged when workers == 0)
    const(ProcessorId)[]  callerCpus;  /// confine/pin set; empty when unchanged
    bool                  callerSharesWorkerCpu; /// the home set has no CPU without a worker
    bool                  callerConsumes;        /// the caller owns a ConsumerView
    uint nativeConsumers;   /// workers in the home group
    uint foreignConsumers;  /// workers in another group (span only)
    uint externalConsumers; /// caller view + FarmSizing.extraConsumers
    uint expectedConsumers; /// passed to AntFarm.create
    uint maxSmall;          /// control token + extraSmallProducers
    uint maxBulk;           /// FarmSizing.bulkProducers
    const(string)[] notes;  /// e.g. "group 1 not used: osExcluded"

    private this(const HostCoreOptions options, const PoolResolution candidates)
    {
        this.options = options;
        this.candidates = candidates;
    }

    @property uint workers() const @nogc nothrow
    {
        return cast(uint) resolution.workers.length;
    }

    @property bool crossGroup() const @nogc nothrow
    {
        return foreignConsumers != 0;
    }

    string summary() const
    {
        import std.format : format;

        string s = workers == 0
            ? "FarmHost: no workers, the caller consumes"
            : format("FarmHost: %s worker%s on group%s %s (%s)%s, %s, idle %s",
                workers, workers == 1 ? "" : "s", groups.length == 1 ? "" : "s",
                groupsText(groups), setsText(), crossGroup ? " (crossGroup)" : "",
                placementText(), idleText());
        if (workers != 0)
            s ~= format("; caller %s%s%s", caller,
                callerCpus.length ? " {" ~ formatCpuList(callerCpus) ~ "}" : "",
                callerSharesWorkerCpu ? " (shares worker CPUs)" : "");
        s ~= format("; consumers %s native + %s foreign + %s external, producers %s small + %s bulk",
            nativeConsumers, foreignConsumers, externalConsumers, maxSmall, maxBulk);
        s ~= format("; Farm %s MiB, k %s%s", options.farm.ringMiB, options.farm.k,
            options.farmPerGroup && groups.length > 1
                ? (options.allowCrossGroupSteal ? ", one per group (cross-group steal)" : ", one per group")
                : "");
        return s;
    }

    /// `"7 of {0-7}"` per set, in group order.
    private string setsText() const
    {
        import std.format : format;

        string s;
        foreach (ref set; resolution.sets)
            s ~= format("%s%s of {%s}", s.length ? ", " : "", set.workers, formatCpuList(set.processors));
        return s;
    }

    private string placementText() const
    {
        final switch (resolution.placement)
        {
            case WorkerPlacement.automatic:
            case WorkerPlacement.free:  return "unconfined";
            case WorkerPlacement.group: return "masked to their group";
            case WorkerPlacement.pin:   return "pinned";
        }
    }

    private string idleText() const
    {
        import std.format : format;

        if (options.idle == WorkerIdle.spin) return "spin";
        if (options.idleTimeout == Duration.max) return "park (until woken)";
        return format("park (%s)", options.idleTimeout);
    }
}

/// The host placement for `options` on `snap`; throws
/// `FarmHostResolveException` listing every problem found.
package(threadpool) HostPlan planHost(ref const TopologySnapshot snap, const HostCoreOptions options)
{
    import std.format : format;

    string[] problems;
    string[] notes;

    // Hooks belong to the host.
    const hooks = options.pool;
    if (hooks.workerBody !is null) problems ~= "pool.workerBody must be null (the host owns worker hooks)";
    if (hooks.workerStop !is null) problems ~= "pool.workerStop must be null (the host owns worker hooks)";
    if (hooks.managedWorker.start !is null || hooks.managedWorker.pump !is null
        || hooks.managedWorker.stop !is null || hooks.managedWorker.poolStopped !is null)
        problems ~= "pool.managedWorker must be empty (the host owns worker hooks)";
    if (hooks.workers != autoWorkers)
        problems ~= "pool.workers must be autoWorkers (the host's own workers option sets the count)";
    if (options.idle == WorkerIdle.park && options.idleTimeout <= Duration.zero)
        problems ~= "idleTimeout must be positive (Duration.max parks until woken)";
    if (options.maxEmitRounds == 0)
        problems ~= "maxEmitRounds must be positive";
    if (options.allowCrossGroupSteal && !options.farmPerGroup)
        problems ~= "allowCrossGroupSteal requires farmPerGroup";

    const candidates = resolvePool(snap, options.pool);
    immutable callerConsumes = options.callerConsumes || options.workers == 0;
    auto caller = CallerPlacement.unchanged;
    const(ProcessorId)[] callerCpus;
    bool callerShares;
    ushort farmGroup;
    GroupTake[] takes;        // home first
    ProcessorId[] removed;    // a pinned caller's CPU, taken out of the home set
    ushort[] groups;
    if (options.workers != 0)
    {
        groups = selectGroups(candidates, options.groups, problems);
        if (groups.length == 0)
            throw new FarmHostResolveException(problems);
        immutable home = groups[0];
        farmGroup = home;
        immutable masked = candidates.placement != WorkerPlacement.free;
        const homeSet = candidates.processorsIn(home);

        // Home-group CPUs in the frozen OS scope and online.
        ProcessorId[] homeEligible, outsideSet;
        foreach (ref c; candidates.cpus)
            if (c.llcIndex == home && !(c.reasons & (Reject.osExcluded | Reject.offline)))
            {
                homeEligible ~= c.id;
                if (!c.accepted) outsideSet ~= c.id;
            }

        // A pinned caller takes the home set's last CPU out of the set when
        // the workers are held to it by a mask or a pin, unless an explicit
        // worker count needs that CPU.
        if (options.caller == CallerPlacement.pin && masked && homeSet.length >= 2)
        {
            size_t every;
            foreach (g; groups)
                every += candidates.processorsIn(g).length;
            if (options.workers == autoWorkers || options.workers < every)
                removed = [homeSet[$ - 1]];
        }
        size_t sizeOf(ushort g)
        {
            return candidates.processorsIn(g).length - (g == home ? removed.length : 0);
        }

        size_t available;
        foreach (g; groups)
            available += sizeOf(g);
        if (options.workers == autoWorkers)
        {
            foreach (g; groups)
            {
                auto n = autoWorkersOf(sizeOf(g));
                if (g == home && options.callerCounted && options.caller != CallerPlacement.unchanged
                    && removed.length == 0 && n > 1)
                    n--;
                takes ~= GroupTake(g, n);
            }
        }
        else if (options.workers > available)
            problems ~= format("%s workers requested but group%s %s ha%s %s accepted CPU%s; "
                ~ "request fewer workers or opt into HostGroups.span to add a group (cross-group)",
                options.workers, groups.length == 1 ? "" : "s", groupsText(groups),
                groups.length == 1 ? "s" : "ve", available, available == 1 ? "" : "s");
        else
        {
            // An explicit count fills the home group first, then the next.
            size_t left = options.workers;
            foreach (g; groups)
            {
                immutable n = left < sizeOf(g) ? left : sizeOf(g);
                takes ~= GroupTake(g, cast(uint) n);
                left -= n;
            }
        }

        size_t staffed;
        foreach (ref t; takes)
            staffed += t.workers;

        if (groups.length > 1)
        {
            bool first = true, mixed;
            ushort processorGroup;
            foreach (ref t; takes)
            {
                if (t.workers == 0) continue;
                foreach (id; candidates.processorsIn(t.llc))
                {
                    if (first) { processorGroup = id.group; first = false; }
                    else if (id.group != processorGroup) mixed = true;
                }
            }
            if (mixed)
                problems ~= "HostGroups.span/all across Windows processor groups is not supported yet";
        }

        foreach (ref t; takes)
        {
            immutable n = sizeOf(t.llc);
            if (t.workers != 0 && t.workers == n && n > 2)
                notes ~= format("group %s has no unstaffed processor: %s workers on %s CPUs",
                    t.llc, t.workers, n);
        }
        if (!masked && staffed != 0)
        {
            if (candidates.groups.length > 1)
            {
                uint reachable;
                foreach (ref gd; candidates.groups)
                    if (gd.eligible != 0) reachable++;
                if (reachable > 1)
                    notes ~= "workers are not confined to their groups (placement free)";
            }
            bool narrowed;
            foreach (g; groups)
                foreach (ref c; candidates.cpus)
                    if (c.llcIndex == g && !c.accepted
                        && !(c.reasons & (Reject.osExcluded | Reject.offline)))
                        narrowed = true;
            if (narrowed)
                notes ~= "placement free: the processor filters set the worker count only";
        }

        immutable homeWorkers = takes.length ? takes[0].workers : 0;
        if (options.caller != CallerPlacement.unchanged && staffed != 0)
        {
            caller = options.caller;
            if (options.caller == CallerPlacement.confine)
            {
                callerCpus = homeEligible;
                callerShares = homeWorkers >= homeSet.length && outsideSet.length == 0;
                if (callerShares)
                    notes ~= format("caller shares worker CPUs: every CPU of group %s has a worker", home);
            }
            else if (removed.length)
                callerCpus = removed;
            else if (masked && outsideSet.length)
                callerCpus = [outsideSet[$ - 1]];
            else
            {
                callerCpus = [homeSet[$ - 1]];
                callerShares = true;
                notes ~= masked
                    ? format("caller shares worker CPUs: group %s has one accepted CPU", home)
                    : format("caller pinned to %s, which unconfined workers may also use",
                        formatCpuList(callerCpus));
            }
        }
        else if (staffed != 0)
            notes ~= format("caller placement unchanged: the control thread is an external "
                ~ "participant and may run outside group %s", home);

        // Every physical group not supplying workers, with its reason.
        foreach (ref gd; candidates.groups)
        {
            bool used;
            foreach (ref t; takes)
                if (t.llc == gd.llcIndex && t.workers != 0) used = true;
            if (used || gd.physical == 0) continue;
            notes ~= gd.isAccepted
                ? format("group %s not used: %s accepted CPU%s not selected", gd.llcIndex,
                    gd.accepted, gd.accepted == 1 ? "" : "s")
                : format("group %s not used: %s", gd.llcIndex, groupWhy(candidates, gd.llcIndex));
        }
    }
    else if (options.groups.kind != HostGroups.Kind.automatic)
        notes ~= "groups ignored: workers == 0 starts no pool";

    if (problems.length)
        throw new FarmHostResolveException(problems);

    auto result = new HostPlan(options, candidates);
    result.resolution = candidates.narrowedTo(takes, removed);
    result.farmGroup = farmGroup;
    result.groups = groups;
    result.caller = caller;
    result.callerCpus = callerCpus;
    result.callerSharesWorkerCpu = callerShares;
    result.callerConsumes = callerConsumes;

    immutable external = cast(ulong)(callerConsumes ? 1 : 0) + options.farm.extraConsumers;
    immutable workerTotal = result.resolution.workers.length;
    ulong consumers;
    if (options.farmPerGroup)
    {
        // Each group has its own Farm, so every worker is native to its group.
        result.nativeConsumers = cast(uint) workerTotal;
        result.foreignConsumers = 0;
        if (options.allowCrossGroupSteal)
        {
            // Worst case: every worker across all groups steals from one Farm at once.
            consumers = external + workerTotal;
        }
        else if (groups.length == 0)
        {
            consumers = external;
        }
        else
        {
            foreach (g; groups)
            {
                immutable gc = cast(ulong) result.resolution.workerCountIn(g)
                    + (callerConsumes && g == farmGroup ? 1UL : 0UL)
                    + options.farm.extraConsumers;
                if (gc > consumers) consumers = gc;
            }
        }
    }
    else
    {
        foreach (ref w; result.resolution.workers)
        {
            if (w.llcIndex == farmGroup) result.nativeConsumers++;
            else result.foreignConsumers++;
        }
        consumers = external + workerTotal;
    }
    immutable smallProducers = 1UL + options.farm.extraSmallProducers;
    result.externalConsumers = cast(uint) external;

    if (consumers < 1 || consumers > MAX_CONSUMERS_LIMIT)
        problems ~= format("%s consumers (%s workers + %s external) exceed the Farm's %s-view limit",
            consumers, workerTotal, external, MAX_CONSUMERS_LIMIT);
    if (smallProducers > uint.max)
        problems ~= "extraSmallProducers overflows the small producer count";
    if (problems.length)
        throw new FarmHostResolveException(problems);
    result.expectedConsumers = cast(uint) consumers;
    result.maxSmall = cast(uint) smallProducers;
    result.maxBulk = options.farm.bulkProducers;

    const f = options.farm;
    immutable geometry = AntFarm.checkGeometry(f.ringMiB, f.k, result.expectedConsumers,
        result.maxBulk, f.quotaBulk, result.maxSmall, f.quotaSmall);
    if (geometry.kind != FarmCreateFailure.none)
        throw new FarmHostResolveException(["Farm sizing: " ~ geometry.detail]);
    result.notes = notes;
    return result;
}

/// The groups supplying workers, home first; empty plus problems when none.
private ushort[] selectGroups(const PoolResolution candidates, const HostGroups wanted,
    ref string[] problems)
{
    import std.format : format;

    final switch (wanted.kind)
    {
        case HostGroups.Kind.automatic:
        case HostGroups.Kind.all:
            if (wanted.kind == HostGroups.Kind.all && wanted.llcs.length != 0)
            {
                immutable home = wanted.llcs[0];
                if (home >= candidates.groups.length)
                {
                    problems ~= format("group %s does not exist (%s physical groups)",
                        home, candidates.groups.length);
                    return null;
                }
                if (!candidates.groups[home].isAccepted)
                {
                    problems ~= format("group %s has no accepted CPU: %s", home, groupWhy(candidates, home));
                    return null;
                }
                ushort[] every = [home];
                foreach (ref gd; candidates.groups)
                    if (gd.isAccepted && gd.llcIndex != home) every ~= gd.llcIndex;
                return every;
            }
            ushort best;
            uint most;
            foreach (ref gd; candidates.groups)
                if (gd.accepted > most)
                {
                    most = gd.accepted;
                    best = gd.llcIndex;
                }
            if (most == 0)
            {
                problems ~= "no group has an accepted CPU: " ~ candidates.summary();
                return null;
            }
            if (wanted.kind == HostGroups.Kind.automatic)
                return [best];
            ushort[] every = [best];
            foreach (ref gd; candidates.groups)
                if (gd.isAccepted && gd.llcIndex != best) every ~= gd.llcIndex;
            return every;
        case HostGroups.Kind.only:
        case HostGroups.Kind.span:
            if (wanted.llcs.length == 0)
            {
                problems ~= "HostGroups.span needs at least one group";
                return null;
            }
            ushort[] result;
            foreach (i, g; wanted.llcs)
            {
                if (g >= candidates.groups.length)
                    problems ~= format("group %s does not exist (%s physical groups)",
                        g, candidates.groups.length);
                else if (!candidates.groups[g].isAccepted)
                    problems ~= format("group %s has no accepted CPU: %s", g, groupWhy(candidates, g));
                else
                {
                    bool duplicate;
                    foreach (earlier; wanted.llcs[0 .. i])
                        if (earlier == g) duplicate = true;
                    if (duplicate)
                        problems ~= format("group %s is listed twice", g);
                    else
                        result ~= g;
                }
            }
            return result.length == wanted.llcs.length ? result : null;
    }
}

/// Why group `g` has no worker: its common reasons, or every reason seen
/// when its CPUs disagree.
private string groupWhy(const PoolResolution candidates, ushort g)
{
    const gd = candidates.groups[g];
    if (gd.common != Reject.none)
        return reasonsText(gd.common);
    Reject any;
    foreach (ref c; candidates.cpus)
        if (c.llcIndex == g)
            any |= c.reasons;
    return "mixed " ~ reasonsText(any);
}

private string groupsText(const(ushort)[] groups)
{
    import std.conv : to;

    string s;
    foreach (i, g; groups)
        s ~= (i ? "," : "") ~ g.to!string;
    return s;
}

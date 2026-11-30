/++
 + Shared topology selection, Farm quota sizing, and GroupHost/FiberDomain
 + option builders for tools/perf/ant_fibers/ benchmarks.
 +/
module ant_fibers_bench_common;

import antfarm : ringMiBFromUlongs;
import ant_fibers : FiberDomainOptions;
import core.time : Duration;
import std.algorithm.sorting : sort;
import std.exception : enforce;
import threadpool;

/// The LLC group of the first eligible logical processor.
ushort firstEligibleGroup()
{
    auto snap = CacheAwarePool.topology();
    foreach (ref lp; snap.processors)
        if (snap.isEligible(lp)) return lp.llcIndex;
    throw new Exception("no eligible logical processors");
}

/// Up to `maxWorkers` (0 = all) eligible CPUs of `firstEligibleGroup()`,
/// physical cores first and SMT siblings second when `!skipSmt`.
ProcessorId[] pickGroupLps(bool skipSmt, size_t maxWorkers = 0)
{
    auto snap = CacheAwarePool.topology();
    immutable group = firstEligibleGroup();
    ProcessorId[] lps;
    immutable passes = skipSmt ? 1 : 2;
    foreach (pass; 0 .. passes)
    {
        foreach (id; snap.eligibleProcessorsInLlc(group))
        {
            if (snap.byId(id).smtSibling != (pass == 1)) continue;
            lps ~= id;
            if (maxWorkers != 0 && lps.length == maxWorkers) return lps;
        }
    }
    return lps;
}

/// First `count` eligible logical processors in placement order: one LLC group
/// at a time, physical cores (faster classes first) before SMT siblings.
ProcessorId[] orderedWorkers(size_t count)
{
    auto topology = CacheAwarePool.topology();
    auto processors = topology.processors.dup;
    sort!((a, b) => a.llcIndex != b.llcIndex ? a.llcIndex < b.llcIndex
        : a.smtSibling != b.smtSibling ? !a.smtSibling
        : a.efficiencyClass != b.efficiencyClass ? a.efficiencyClass > b.efficiencyClass
        : (a.group != b.group ? a.group < b.group : a.lpIndex < b.lpIndex))(processors);
    ProcessorId[] order;
    foreach (ref p; processors)
        if (topology.isEligible(p)) order ~= ProcessorId.of(p);
    enforce(count <= order.length, "more workers than eligible processors");
    return order[0 .. count];
}

/// Small-tier quota per producer slot, capped at 16384 words.
ulong computeQuotaSmall(ulong ln, uint k, size_t producerSlots)
{
    immutable segCap = ln / k;
    immutable quotaHeadroom = (k - 1) * segCap / producerSlots;
    return quotaHeadroom > 16_384 ? 16_384 : quotaHeadroom;
}

/// Build `GroupHostOptions` binding one Farm to `lps[0]`'s LLC group with
/// pinned workers on `lps` and an unpinned caller.
GroupHostOptions makeGroupHostOptions(ProcessorId[] lps, GroupAttachment attachment,
    ulong ln = 1UL << 22, uint k = 8, uint extraSmallProducers = 0,
    WorkerIdle idle = WorkerIdle.park, Duration idleTimeout = Duration.max,
    bool skipSmtSiblings = false)
{
    immutable group = CacheAwarePool.topology().byId(lps[0]).llcIndex;
    GroupHostOptions options;
    options.workers = cast(uint) lps.length;
    options.groups = HostGroups.only(group);
    options.pool.processors = lps;
    options.pool.skipSmtSiblings = skipSmtSiblings;
    options.pool.placement = WorkerPlacement.pin;
    options.caller = CallerPlacement.unchanged;
    options.idle = idle;
    options.idleTimeout = idleTimeout;
    options.farm.ringMiB = ringMiBFromUlongs(ln);
    options.farm.k = k;
    options.farm.extraSmallProducers = extraSmallProducers;
    options.farm.quotaSmall = computeQuotaSmall(ln, k, lps.length + 1 + extraSmallProducers);
    options.attachments = [attachment];
    return options;
}

/// Lifecycle record ring sized for a burst of `n` unretired tasks.
FiberDomainOptions burstDomainOptions(size_t n)
{
    FiberDomainOptions options;
    options.recordRetention = 4 * n + 4;
    return options;
}

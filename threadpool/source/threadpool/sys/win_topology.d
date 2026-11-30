module threadpool.sys.win_topology;

version (Windows):

import core.stdc.stdlib : malloc, free;
import core.stdc.string : memcpy;
import std.algorithm : sort;
import std.exception : enforce;

import threadpool.os_scope : osScopeKeys;
import threadpool.topology;
import threadpool.sys.win_bindings;

private T load(T)(const(ubyte)* p) @trusted
{
    T v;
    memcpy(&v, p, T.sizeof);
    return v;
}

private struct CpuSetRec
{
    uint   id;
    ushort group;
    ubyte  lp;
    ubyte  core;
    ubyte  llc;
    ubyte  numa;
    ubyte  eff;
    ubyte  flags;
    ubyte  schedClass;
}

private CpuSetRec[] parseCpuSetRecords(const(ubyte)[] buf)
{
    CpuSetRec[] recs;
    size_t off;
    while (off + 8 <= buf.length)
    {
        auto size = load!uint(buf.ptr + off);
        if (size < 24 || off + size > buf.length)
            break;
        auto type = load!uint(buf.ptr + off + 4);
        if (type == CPU_SET_INFORMATION_TYPE.CpuSet && size >= 32)
        {
            CpuSetRec r;
            r.id = load!uint(buf.ptr + off + 8);
            r.group = load!ushort(buf.ptr + off + 12);
            r.lp = buf[off + 14];
            r.core = buf[off + 15];
            r.llc = buf[off + 16];
            r.numa = buf[off + 17];
            r.eff = buf[off + 18];
            r.flags = buf[off + 19];
            r.schedClass = buf[off + 20];
            recs ~= r;
        }
        off += size;
    }
    return recs;
}

private struct AffinityMask
{
    ushort group;
    ulong  mask;
}

/// Decode `GROUP_AFFINITY` array from an SLPIEx relationship payload.
/// `fallbackSingle` handles pre-Windows-11 cache/NUMA records where GroupCount
/// reads as 0 and a single GroupMask follows at `maskOff`.
private AffinityMask[] decodeMasks(size_t countOff, size_t maskOff, bool fallbackSingle)(
    const(ubyte)[] payload)
{
    AffinityMask[] out_;
    if (payload.length < maskOff + GROUP_AFFINITY.sizeof) return out_;
    size_t groupCount = load!ushort(payload.ptr + countOff);
    if (groupCount == 0 || groupCount > 64 || maskOff + groupCount * GROUP_AFFINITY.sizeof > payload.length)
    {
        static if (fallbackSingle)
            groupCount = 1;
        else
            return out_;
    }
    out_.length = groupCount;
    foreach (g; 0 .. groupCount)
    {
        auto base = payload.ptr + maskOff + g * GROUP_AFFINITY.sizeof;
        out_[g] = AffinityMask(
            load!ushort(base + KAFFINITY.sizeof),
            cast(ulong) load!KAFFINITY(base));
    }
    return out_;
}

private alias decodeProcessorMasks = decodeMasks!(22, 24, false);
private alias decodeCacheMasks     = decodeMasks!(30, 32, true);
private alias decodeNumaMasks      = decodeMasks!(22, 24, true);

private void eachBit(ushort group, ulong mask, scope void delegate(ushort group, ushort lp) dg)
{
    foreach (bit; 0 .. 64)
        if (mask & (1UL << bit))
            dg(group, cast(ushort) bit);
}

private void walkSlpiex(const(ubyte)[] buf,
    scope void delegate(uint relationship, const(ubyte)[] payload) dg)
{
    size_t off;
    while (off + 8 <= buf.length)
    {
        auto rel = load!uint(buf.ptr + off);
        auto size = load!uint(buf.ptr + off + 4);
        if (size < 8 || off + size > buf.length)
            break;
        dg(rel, buf[off + 8 .. off + size]);
        off += size;
    }
}

/// Parse captured or live buffers. Does not call Win32.
TopologySnapshot parseWindowsTopology(const(ubyte)[] cpuSets, const(ubyte)[] slpiex,
    const(ulong)[] affinity = null)
{
    enforce(cpuSets.length >= 32, "threadpool: empty CPU-set buffer");

    auto recs = parseCpuSetRecords(cpuSets);
    enforce(recs.length > 0, "threadpool: no CPU-set records");

    LogicalProcessor[] procs;
    procs.length = recs.length;
    size_t[ulong] indexByLp;
    foreach (i, r; recs)
    {
        procs[i].group = r.group;
        procs[i].lpIndex = r.lp;
        procs[i].cpuSetId = r.id;
        procs[i].coreIndex = r.core;
        procs[i].llcIndexInGroup = r.llc;
        procs[i].numaIndex = r.numa;
        procs[i].moduleIndex = ushort.max;
        procs[i].efficiencyClass = r.eff;
        procs[i].perfRank = r.schedClass;
        procs[i].parkedAtDiscovery = (r.flags & SYSTEM_CPU_SET_INFORMATION_PARKED) != 0;
        indexByLp[affinityKey(r.group, r.lp)] = i;
    }

    LogicalProcessor* lpAt(ushort group, ushort lp)
    {
        if (auto ip = affinityKey(group, lp) in indexByLp)
            return &procs[*ip];
        return null;
    }

    ushort nextLlc, maxLine, nextPackage;
    ushort[ulong] llcOfLp;
    GroupingSource[] sourceOfLlc;
    bool[ulong] smtByCoreRel;
    ProcGroup[] groups;
    ushort[ulong] numaOfLp;
    uint nextNuma;

    walkSlpiex(slpiex, (rel, payload) {
        switch (rel)
        {
        case LOGICAL_PROCESSOR_RELATIONSHIP.RelationCache:
            if (payload.length < 12) return;
            auto level = payload[0];
            auto assoc = payload[1];
            auto lineSize = load!ushort(payload.ptr + 2);
            auto cacheSize = load!uint(payload.ptr + 4);
            auto cacheType = load!uint(payload.ptr + 8);
            if (lineSize > maxLine) maxLine = lineSize;

            auto masks = decodeCacheMasks(payload);
            if (level == 3)
            {
                auto llc = nextLlc++;
                sourceOfLlc ~= GroupingSource.l3;
                foreach (m; masks)
                    eachBit(m.group, m.mask, (g, lp) {
                        auto k = affinityKey(g, lp);
                        if (k !in llcOfLp)
                            llcOfLp[k] = llc;
                    });
            }

            CacheKind kind = CacheKind.other;
            if (level == 1 && cacheType == PROCESSOR_CACHE_TYPE.CacheData)
                kind = CacheKind.l1d;
            else if (level == 1 && cacheType == PROCESSOR_CACHE_TYPE.CacheInstruction)
                kind = CacheKind.l1i;
            else if (level == 2)
                kind = CacheKind.l2;
            else if (level == 3)
                kind = CacheKind.l3;

            CacheInfo info = CacheInfo(kind, level, lineSize, cacheSize, assoc);
            foreach (m; masks)
                eachBit(m.group, m.mask, (g, lp) {
                    auto proc = lpAt(g, lp);
                    if (proc is null) return;
                    final switch (kind)
                    {
                    case CacheKind.l1d: proc.l1d = info; break;
                    case CacheKind.l1i: proc.l1i = info; break;
                    case CacheKind.l2:  proc.l2  = info; break;
                    case CacheKind.l3:  proc.l3  = info; break;
                    case CacheKind.other: break;
                    }
                });
            break;

        case LOGICAL_PROCESSOR_RELATIONSHIP.RelationProcessorCore:
            if (payload.length < 1 || !(payload[0] & LTP_PC_SMT)) return;
            foreach (m; decodeProcessorMasks(payload))
                eachBit(m.group, m.mask, (g, lp) {
                    if (auto proc = lpAt(g, lp))
                        smtByCoreRel[(cast(ulong) g << 16) | proc.coreIndex] = true;
                });
            break;

        case LOGICAL_PROCESSOR_RELATIONSHIP.RelationProcessorPackage:
            auto pkg = nextPackage++;
            foreach (m; decodeProcessorMasks(payload))
                eachBit(m.group, m.mask, (g, lp) {
                    if (auto proc = lpAt(g, lp))
                        proc.packageIndex = pkg;
                });
            break;

        case LOGICAL_PROCESSOR_RELATIONSHIP.RelationGroup:
            if (payload.length < 4) return;
            auto maxG = load!ushort(payload.ptr + 0);
            auto actG = load!ushort(payload.ptr + 2);
            enum infoOff = 24;
            foreach (g; 0 .. actG)
            {
                auto base = payload.ptr + infoOff + g * PROCESSOR_GROUP_INFO.sizeof;
                if (base + PROCESSOR_GROUP_INFO.sizeof > payload.ptr + payload.length) break;
                groups ~= ProcGroup(
                    cast(ushort) g,
                    *base,
                    *(base + 1),
                    cast(ulong) load!KAFFINITY(base + 40));
            }
            if (groups.length == 0 && maxG > 0)
                groups ~= ProcGroup(0);
            break;

        case LOGICAL_PROCESSOR_RELATIONSHIP.RelationNumaNode:
        case LOGICAL_PROCESSOR_RELATIONSHIP.RelationNumaNodeEx:
            if (payload.length < 4) return;
            immutable node = load!uint(payload.ptr);
            if (node >= ushort.max) return;
            foreach (m; decodeNumaMasks(payload))
                eachBit(m.group, m.mask, (g, lp) {
                    auto k = affinityKey(g, lp);
                    if (k !in numaOfLp)
                        numaOfLp[k] = cast(ushort) node;
                });
            if (node + 1 > nextNuma) nextNuma = node + 1;
            break;

        default:
            break;
        }
    });

    // Fall back to CPU-set LastLevelCacheIndex for any LP not covered by an L3 record.
    ushort[ulong] clusterToDense;
    foreach (ref p; procs)
    {
        auto k = affinityKey(p.group, p.lpIndex);
        if (k in llcOfLp) continue;
        auto ck = (cast(ulong) p.group << 8) | p.llcIndexInGroup;
        if (ck !in clusterToDense)
        {
            clusterToDense[ck] = nextLlc++;
            sourceOfLlc ~= GroupingSource.cpuSetLlcIndex;
        }
        llcOfLp[k] = clusterToDense[ck];
    }
    foreach (ref p; procs)
    {
        p.llcIndex = llcOfLp.get(affinityKey(p.group, p.lpIndex), cast(ushort) 0);
        if (p.l1d.level) p.l1d.llcIndex = p.llcIndex;
        if (p.l1i.level) p.l1i.llcIndex = p.llcIndex;
        if (p.l2.level)  p.l2.llcIndex  = p.llcIndex;
        if (p.l3.level)  p.l3.llcIndex  = p.llcIndex;
    }

    // SMT from shared CoreIndex, confirmed by RelationProcessorCore flags.
    size_t[][ulong] lpsByCore;
    foreach (i, ref p; procs)
        lpsByCore[(cast(ulong) p.group << 16) | p.coreIndex] ~= i;
    foreach (ck, idxs; lpsByCore)
    {
        idxs.sort!((a, b) => procs[a].lpIndex < procs[b].lpIndex);
        auto smt = idxs.length > 1 || smtByCoreRel.get(ck, false);
        foreach (n, i; idxs)
            procs[i].smtSibling = smt && n != 0;
    }

    // L2 clusters from RelationProcessorModule, falling back to L2 cache records.
    ushort moduleId;
    L2Cluster[] clusters;
    bool[ulong] seenL2;
    void addCluster(const(AffinityMask)[] masks, bool dedupe)
    {
        L2Cluster c;
        c.moduleIndex = moduleId;
        LogicalProcessor*[] members;
        foreach (m; masks)
            eachBit(m.group, m.mask, (g, lp) {
                auto proc = lpAt(g, lp);
                if (proc is null) return;
                members ~= proc;
                c.lpIndices ~= proc.lpIndex;
                c.l2SizeBytes = proc.l2.sizeBytes;
                c.llcIndex = proc.llcIndex;
            });
        c.lpIndices.sort();
        if (dedupe)
        {
            auto k = (cast(ulong) c.llcIndex << 32) ^ c.lpIndices.hashOf;
            if (k in seenL2) return;
            seenL2[k] = true;
        }
        foreach (proc; members)
            proc.moduleIndex = moduleId;
        clusters ~= c;
        moduleId++;
    }

    walkSlpiex(slpiex, (rel, payload) {
        if (rel == LOGICAL_PROCESSOR_RELATIONSHIP.RelationProcessorModule)
            addCluster(decodeProcessorMasks(payload), false);
    });
    if (clusters.length == 0)
        walkSlpiex(slpiex, (rel, payload) {
            if (rel == LOGICAL_PROCESSOR_RELATIONSHIP.RelationCache
                && payload.length >= 12 && payload[0] == 2)
                addCluster(decodeCacheMasks(payload), true);
        });

    // A CPU set's NumaNodeIndex is relative to its processor group: two
    // groups can both report 0 for different nodes, and one node can span
    // several groups. RelationNumaNode records carry the system-wide
    // NodeNumber with its masks, so they decide. An LP no record covers keeps
    // its local index qualified by group: with one group that is the index
    // itself, with several each (group, index) pair gets its own id past the
    // recorded nodes, since nothing says two groups share a node.
    bool oneGroup = true;
    foreach (ref p; procs)
        if (p.group != procs[0].group) oneGroup = false;
    ushort[ulong] numaOfLocal;
    foreach (ref p; procs)
    {
        if (auto np = affinityKey(p.group, p.lpIndex) in numaOfLp)
            p.numaIndex = *np;
        else if (!oneGroup || numaOfLp.length != 0)
        {
            auto lk = (cast(ulong) p.group << 16) | p.numaIndex;
            if (lk !in numaOfLocal)
            {
                enforce(nextNuma < ushort.max, "threadpool: too many NUMA nodes");
                numaOfLocal[lk] = cast(ushort) nextNuma++;
            }
            p.numaIndex = numaOfLocal[lk];
        }
    }

    // Forbidden CPUs are marked affinityExcluded, not removed. Single-group
    // processes only: a multi-group process stays unrestricted, matching
    // GetProcessAffinityMask.
    intersectAffinity(procs, affinity);

    return assembleSnapshot("windows", procs, clusters, groups, nextLlc, maxLine, sourceOfLlc);
}

/// Windows 10 1803+ (`GetSystemCpuSetInformation`). No older-Windows fallback.
TopologySnapshot discoverWindows()
{
    import core.sys.windows.winbase : GetCurrentProcess;

    resolveOptionalApis();

    uint cpuNeed;
    GetSystemCpuSetInformation(null, 0, &cpuNeed, GetCurrentProcess(), 0);
    enforce(cpuNeed > 0, "threadpool: GetSystemCpuSetInformation size query failed");
    auto cpuBuf = cast(ubyte*) malloc(cpuNeed);
    enforce(cpuBuf !is null, "threadpool: malloc cpu-set buffer failed");
    scope (exit) free(cpuBuf);
    uint cpuGot;
    auto cpuOk = GetSystemCpuSetInformation(cpuBuf, cpuNeed, &cpuGot, GetCurrentProcess(), 0);
    enforce(cpuOk && cpuGot > 0, "threadpool: GetSystemCpuSetInformation failed");

    uint slpNeed;
    GetLogicalProcessorInformationEx(LOGICAL_PROCESSOR_RELATIONSHIP.RelationAll, null, &slpNeed);
    enforce(slpNeed > 0, "threadpool: GetLogicalProcessorInformationEx size query failed");
    auto slpBuf = cast(ubyte*) malloc(slpNeed);
    enforce(slpBuf !is null, "threadpool: malloc SLPIEx buffer failed");
    scope (exit) free(slpBuf);
    uint slpGot = slpNeed;
    auto slpOk = GetLogicalProcessorInformationEx(
        LOGICAL_PROCESSOR_RELATIONSHIP.RelationAll, slpBuf, &slpGot);
    enforce(slpOk && slpGot > 0, "threadpool: GetLogicalProcessorInformationEx failed");

    return parseWindowsTopology(cpuBuf[0 .. cpuGot], slpBuf[0 .. slpGot],
        osScopeKeys());
}

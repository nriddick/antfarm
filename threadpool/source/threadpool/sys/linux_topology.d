module threadpool.sys.linux_topology;

version (linux):

import std.algorithm : all, filter, map, sort;
import std.conv : to;
import std.exception : enforce;
import std.file : dirEntries, exists, isDir, readText, SpanMode;
import std.path : baseName, buildPath;
import std.string : strip;

import threadpool.os_scope : osScopeKeys;
import threadpool.topology;

/// Linux cpulist: "0-11", "0,6", "0-3,8-11". Empty / missing → no CPUs.
ushort[] parseLinuxCpuList(const(char)[] s)
{
    if (s.length == 0) return null;
    try
    {
        auto ids = parseCpuList(s);
        auto r = new ushort[ids.length];
        foreach (i, id; ids)
            r[i] = id.lp;
        return r;
    }
    catch (CpuListException)
        return null;
}

/// sysfs cache `size`: "32K", "16384K", "16M", or a bare byte count.
uint parseLinuxCacheSize(const(char)[] s)
{
    s = s.strip;
    if (s.length == 0) return 0;
    ulong mul = 1;
    auto end = s.length;
    auto last = s[$-1];
    if (last == 'K' || last == 'k')
    {
        mul = 1024;
        end--;
    }
    else if (last == 'M' || last == 'm')
    {
        mul = 1024 * 1024;
        end--;
    }
    else if (last == 'G' || last == 'g')
    {
        mul = 1024UL * 1024 * 1024;
        end--;
    }
    auto n = parseInt!ulong(s[0 .. end], 0);
    auto bytes = n * mul;
    if (bytes > uint.max) return uint.max;
    return cast(uint) bytes;
}

/// Parse a sysfs-shaped tree. `cpuRoot` contains `cpuN/`, `present`, `online`.
/// `nodeRoot` is `.../node` (`nodeN/cpulist`); optional.
/// `cpuCoreList` / `cpuAtomList` are Intel hybrid cpulist files (optional).
TopologySnapshot parseSysfsTopology(
    string cpuRoot,
    string nodeRoot = null,
    string cpuCoreList = null,
    string cpuAtomList = null,
    const(ulong)[] affinity = null)
{
    auto cpus = enumerateCpus(cpuRoot);
    enforce(cpus.length > 0, "threadpool: no CPUs found under " ~ cpuRoot);

    ushort[ushort] numaOf;
    fillNuma(nodeRoot, cpuRoot, cpus, numaOf);

    bool[ushort] listedP;
    bool[ushort] listedE;
    if (cpuCoreList.length)
        foreach (c; parseLinuxCpuList(readTrim(cpuCoreList)))
            listedP[c] = true;
    if (cpuAtomList.length)
        foreach (c; parseLinuxCpuList(readTrim(cpuAtomList)))
            listedE[c] = true;
    const useHybridLists = listedP.length > 0 || listedE.length > 0;

    SysfsCpu[] raws;
    raws.length = cpus.length;
    ushort maxLine;

    foreach (i, cpu; cpus)
    {
        auto dir = buildPath(cpuRoot, "cpu" ~ to!string(cpu));
        SysfsCpu r;
        r.cpu = cpu;
        r.online = cpuIsOnline(cpuRoot, cpu);
        r.core = parseInt!ushort(readTrim(buildPath(dir, "topology", "core_id")), cpu);
        r.pkg = parseInt!ushort(readTrim(buildPath(dir, "topology", "physical_package_id")), 0);
        r.siblings = parseLinuxCpuList(readTrim(buildPath(dir, "topology", "thread_siblings_list")));
        if (r.siblings.length == 0)
            r.siblings = [cpu];
        if (auto cap = readTrim(buildPath(dir, "cpu_capacity")))
        {
            r.hasCapacity = true;
            r.capacity = parseInt!uint(cap);
        }
        if (r.online)
        {
            readCaches(dir, r);
            r.perfRank = readPerfRank(dir);
        }
        if (r.maxLine > maxLine) maxLine = r.maxLine;
        raws[i] = r;
    }

    uint maxCap;
    bool mixedCap;
    foreach (ref r; raws)
        if (r.hasCapacity && r.capacity > maxCap)
            maxCap = r.capacity;
    if (maxCap > 0)
        foreach (ref r; raws)
            if (r.hasCapacity && r.capacity < maxCap)
                mixedCap = true;

    LogicalProcessor[] procs;
    procs.length = raws.length;
    size_t[ushort] idxOf;
    foreach (i, ref r; raws)
    {
        LogicalProcessor p;
        p.group = 0;
        p.lpIndex = r.cpu;
        p.cpuSetId = 0;
        p.coreIndex = r.core;
        p.packageIndex = r.pkg;
        p.numaIndex = numaOf.get(r.cpu, cast(ushort) 0);
        p.moduleIndex = ushort.max;
        p.offlineAtDiscovery = !r.online;
        p.llcIndex = p.llcIndexInGroup = noLlcIndex;
        p.l1d = r.l1d;
        p.l1i = r.l1i;
        p.l2 = r.l2;
        p.l3 = r.l3;
        p.efficiencyClass = classOf(r.cpu, r.hasCapacity, r.capacity, maxCap,
            mixedCap, useHybridLists, listedP, listedE);
        p.perfRank = r.perfRank;
        procs[i] = p;
        idxOf[r.cpu] = i;
    }

    // Discovery must not place work on a CPU the process may not run on, so
    // intersect with the process affinity before any consumer reads the
    // snapshot. Forbidden CPUs are marked affinityExcluded, not removed.
    intersectAffinity(procs, affinity);

    // SMT: lowest lpIndex in thread_siblings is the primary; the rest are siblings.
    bool[ushort] smtMarked;
    foreach (ref r; raws)
    {
        ushort[] live;
        foreach (s; r.siblings)
            if (s in idxOf)
                live ~= s;
        live.sort();
        if (live.length <= 1) continue;
        foreach (n, s; live)
        {
            if (s in smtMarked) continue;
            smtMarked[s] = true;
            procs[idxOf[s]].smtSibling = n != 0;
        }
    }

    // Process-wide llcIndex: one dense id per distinct L3 sharing set.
    // Fall back to L2 share, then a singleton, for online CPUs only.
    // Offline CPUs remain discoverable but do not define cache domains.
    ushort nextLlc;
    ushort[string] llcOfSet;
    GroupingSource[] sourceOfLlc;
    foreach (ref r; raws)
    {
        if (!r.online) continue;
        auto share = r.hasL3 ? r.l3Share : (r.hasL2 ? r.l2Share : [r.cpu]);
        share = uniqueSorted(share);
        auto k = setKey(share);
        if (k !in llcOfSet)
        {
            llcOfSet[k] = nextLlc++;
            sourceOfLlc ~= r.hasL3 ? GroupingSource.l3
                : (r.hasL2 ? GroupingSource.l2Fallback : GroupingSource.singletonFallback);
        }
        auto lp = &procs[idxOf[r.cpu]];
        lp.llcIndex = llcOfSet[k];
        lp.llcIndexInGroup = r.hasL3 ? r.l3Id : lp.llcIndex;
    }
    foreach (ref p; procs)
    {
        p.l1d.llcIndex = p.llcIndex;
        p.l1i.llcIndex = p.llcIndex;
        p.l2.llcIndex = p.llcIndex;
        p.l3.llcIndex = p.llcIndex;
    }

    ushort nextMod;
    ushort[string] modOfSet;
    L2Cluster[] clusters;
    foreach (ref r; raws)
    {
        if (!r.hasL2) continue;
        auto share = uniqueSorted(r.l2Share);
        if (share.length == 0) continue;
        auto k = setKey(share);
        if (k in modOfSet)
        {
            procs[idxOf[r.cpu]].moduleIndex = modOfSet[k];
            continue;
        }
        auto mid = nextMod++;
        modOfSet[k] = mid;
        L2Cluster c;
        c.moduleIndex = mid;
        c.l2SizeBytes = r.l2.sizeBytes;
        foreach (s; share)
        {
            if (s !in idxOf) continue;
            if (procs[idxOf[s]].llcIndex == noLlcIndex) continue;
            procs[idxOf[s]].moduleIndex = mid;
            c.lpIndices ~= s;
            c.llcIndex = procs[idxOf[s]].llcIndex;
        }
        c.lpIndices.sort();
        clusters ~= c;
    }

    ProcGroup pg;
    pg.group = 0;
    ushort maxCpu;
    ushort active;
    ulong mask;
    foreach (ref p; procs)
    {
        if (p.lpIndex > maxCpu) maxCpu = p.lpIndex;
        if (p.offlineAtDiscovery || p.affinityExcluded) continue;
        active++;
        if (p.lpIndex < 64)
            mask |= 1UL << p.lpIndex;
    }
    pg.maxProcessors = cast(ushort)(maxCpu + 1);
    pg.activeProcessors = active;
    pg.activeMask = mask;

    return assembleSnapshot("linux", procs, clusters, [pg], nextLlc, maxLine,
        sourceOfLlc);
}

TopologySnapshot discoverLinux()
{
    return parseSysfsTopology(
        "/sys/devices/system/cpu",
        "/sys/devices/system/node",
        "/sys/devices/cpu_core/cpus",
        "/sys/devices/cpu_atom/cpus",
        osScopeKeys());
}

private string readTrim(string path)
{
    if (path.length == 0 || !exists(path)) return null;
    try
        return readText(path).strip;
    catch (Exception)
        return null;
}

private T parseInt(T)(const(char)[] s, T def = 0)
{
    s = s.strip;
    if (s.length == 0) return def;
    try
        return to!T(s);
    catch (Exception)
        return def;
}

private auto scanNumberedDirs(string root, string prefix, bool dirsOnly)
{
    return dirEntries(root, SpanMode.shallow)
        .filter!(e => !dirsOnly || e.isDir)
        .map!(e => baseName(e.name))
        .filter!(name => name.length > prefix.length
            && name[0 .. prefix.length] == prefix
            && name[prefix.length .. $].all!(ch => ch >= '0' && ch <= '9'))
        .map!(name => name[prefix.length .. $]);
}

private ushort[] enumerateCpus(string cpuRoot)
{
    foreach (name; ["present", "possible", "online"])
        if (auto s = readTrim(buildPath(cpuRoot, name)))
        {
            auto cpus = uniqueSorted(parseLinuxCpuList(s));
            if (cpus.length) return cpus;
        }

    ushort[] cpus;
    if (!exists(cpuRoot) || !isDir(cpuRoot)) return cpus;
    foreach (rest; scanNumberedDirs(cpuRoot, "cpu", true))
    {
        try
            cpus ~= to!ushort(rest);
        catch (Exception) {}
    }
    return uniqueSorted(cpus);
}

/// cpu0 usually has no `online` file and is always online.
private bool cpuIsOnline(string cpuRoot, ushort cpu)
{
    auto p = buildPath(cpuRoot, "cpu" ~ to!string(cpu), "online");
    if (!exists(p)) return true;
    auto s = readTrim(p);
    return s != "0";
}

/// Prefer nodeN/cpulist. `cpuN/numa_node` is often missing; fall back to a
/// `cpuN/nodeM` symlink, then node 0.
private void fillNuma(string nodeRoot, string cpuRoot, ushort[] cpus,
                      ref ushort[ushort] numaOf)
{
    if (nodeRoot.length && exists(nodeRoot))
    {
        ushort[] nodes;
        if (auto s = readTrim(buildPath(nodeRoot, "online")))
            nodes = parseLinuxCpuList(s);
        if (nodes.length == 0 && exists(nodeRoot) && isDir(nodeRoot))
        {
            foreach (rest; scanNumberedDirs(nodeRoot, "node", true))
            {
                try
                    nodes ~= to!ushort(rest);
                catch (Exception) {}
            }
        }
        foreach (n; nodes)
        {
            auto list = readTrim(buildPath(nodeRoot, "node" ~ to!string(n), "cpulist"));
            foreach (c; parseLinuxCpuList(list))
                numaOf[c] = n;
        }
        if (numaOf.length) return;
    }

    foreach (c; cpus)
    {
        auto dir = buildPath(cpuRoot, "cpu" ~ to!string(c));
        if (auto s = readTrim(buildPath(dir, "numa_node")))
        {
            if (s.length && s[0] != '-')
            {
                try
                {
                    numaOf[c] = to!ushort(s);
                    continue;
                }
                catch (Exception) {}
            }
        }
        if (!exists(dir) || !isDir(dir)) continue;
        try
        {
            foreach (rest; scanNumberedDirs(dir, "node", false))
            {
                try
                    numaOf[c] = to!ushort(rest);
                catch (Exception) {}
                break;
            }
        }
        catch (Exception) {}
    }
}

private void readCaches(string cpuDir, ref SysfsCpu r)
{
    auto cacheDir = buildPath(cpuDir, "cache");
    if (!exists(cacheDir) || !isDir(cacheDir)) return;
    foreach (e; dirEntries(cacheDir, SpanMode.shallow))
    {
        if (!e.isDir) continue;
        auto name = baseName(e.name);
        if (name.length < 6 || name[0 .. 5] != "index") continue;

        auto level = parseInt!ushort(readTrim(buildPath(e.name, "level")), 0);
        auto typ = readTrim(buildPath(e.name, "type"));
        auto size = parseLinuxCacheSize(readTrim(buildPath(e.name, "size")));
        auto line = parseInt!ushort(readTrim(buildPath(e.name, "coherency_line_size")), 0);
        auto ways = parseInt!ushort(readTrim(buildPath(e.name, "ways_of_associativity")), 0);
        auto share = parseLinuxCpuList(readTrim(buildPath(e.name, "shared_cpu_list")));
        auto id = parseInt!ushort(readTrim(buildPath(e.name, "id")), 0);
        if (line > r.maxLine) r.maxLine = line;
        if (share.length == 0)
            share = [r.cpu];

        CacheKind kind = CacheKind.other;
        if (level == 1 && typ == "Data")
            kind = CacheKind.l1d;
        else if (level == 1 && typ == "Instruction")
            kind = CacheKind.l1i;
        else if (level == 1 && typ == "Unified")
            kind = CacheKind.l1d;
        else if (level == 2)
            kind = CacheKind.l2;
        else if (level == 3)
            kind = CacheKind.l3;

        CacheInfo info;
        info.kind = kind;
        info.level = cast(ubyte) level;
        info.lineSize = line;
        info.sizeBytes = size;
        info.associativity = ways;

        final switch (kind)
        {
        case CacheKind.l1d: r.l1d = info; break;
        case CacheKind.l1i: r.l1i = info; break;
        case CacheKind.l2:
            r.l2 = info;
            r.l2Share = share;
            r.hasL2 = true;
            break;
        case CacheKind.l3:
            r.l3 = info;
            r.l3Share = share;
            r.l3Id = id;
            r.hasL3 = true;
            break;
        case CacheKind.other:
            break;
        }
    }
}

private uint readPerfRank(string cpuDir)
{
    foreach (rel; [["cpufreq", "amd_pstate_prefcore_ranking"], ["acpi_cppc", "highest_perf"]])
        if (auto s = readTrim(buildPath(cpuDir, rel[0], rel[1])))
        {
            auto v = parseInt!uint(s, noPerfRank);
            if (v != noPerfRank) return v;
        }
    return noPerfRank;
}

private struct SysfsCpu
{
    ushort cpu;
    ushort core;
    ushort pkg;
    ushort[] siblings;
    uint capacity;
    bool hasCapacity;
    uint perfRank = noPerfRank;
    bool online;
    CacheInfo l1d, l1i, l2, l3;
    ushort[] l2Share;
    ushort[] l3Share;
    ushort l3Id;
    bool hasL2;
    bool hasL3;
    ushort maxLine;
}

private ubyte classOf(
    ushort cpu, bool hasCapacity, uint capacity, uint maxCap, bool mixedCap,
    bool useHybridLists, const bool[ushort] listedP, const bool[ushort] listedE)
{
    if (useHybridLists)
    {
        if (cpu in listedP) return 1;
        if (cpu in listedE) return 0;

        // Kernels normally expose both cpu_core and cpu_atom. If only one is
        // present, treat the unlisted CPUs as the other class rather than
        // incorrectly defaulting every unlisted CPU to E.
        if (listedP.length > 0 && listedE.length == 0)
            return 0;
        if (listedP.length == 0 && listedE.length > 0)
            return 1;
    }
    if (mixedCap && hasCapacity)
        return capacity >= maxCap ? 1 : 0;
    return 0;
}

private ushort[] uniqueSorted(ushort[] xs)
{
    if (xs.length == 0) return xs;
    xs.sort();
    size_t w = 1;
    foreach (i; 1 .. xs.length)
        if (xs[i] != xs[w - 1])
            xs[w++] = xs[i];
    xs.length = w;
    return xs;
}

private string setKey(const(ushort)[] cpus)
{
    import std.array : appender;
    import std.format : formattedWrite;

    auto ap = appender!string;
    foreach (i, c; cpus)
    {
        if (i) ap.put(',');
        formattedWrite(ap, "%s", c);
    }
    return ap.data;
}

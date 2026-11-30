module threadpool.bins;

/**
 * Physical-group-indexed registry of caller-owned C's.
 *
 * The table is keyed by the physical `llcIndex`, never compacted: build it
 * with `makeBins` from a `PoolResolution` and install it with that
 * resolution, which validates the length and every accepted group's slot.
 *
 * Setup (`install`, `uninstall`, `setLabel`) is **not** thread-safe. Call it
 * from `shared static this()` or one thread before `CacheAwarePool.start`.
 * Lookups (`home`, `search`, `at`, `homeFor`) are thread-safe after that
 * setup has completed, until a matching `uninstall` / re-`install`.
 *
 * Do not race lookups with `install` / `setLabel` / `uninstall`.
 */

import std.traits : isIntegral, isSomeString;
import threadpool.hybrid : WorkerSelf, currentWorker;
import threadpool.resolution : GroupDisposition, PoolResolution;

private struct BinLabel
{
    enum Tag : ubyte { none, num, str }
    Tag    tag;
    long   num;
    string str;

    void set(L)(L v)
    {
        static if (isSomeString!L)
        {
            tag = Tag.str;
            str = v.idup;
            num = 0;
        }
        else static if (isIntegral!L)
        {
            tag = Tag.num;
            num = v;
            str = null;
        }
        else
            static assert(0, "label must be a string or integer");
    }

    bool matches(L)(L v) const
    {
        static if (isSomeString!L)
            return tag == Tag.str && str == v;
        else static if (isIntegral!L)
            return tag == Tag.num && num == v;
        else
            static assert(0, "label must be a string or integer");
    }
}

private struct Registry(C)
{
    static __gshared C[]       bins;
    static __gshared BinLabel[] labels;
    static __gshared ushort    llcCount;
    /// Per physical group: accepted in the validating resolution.
    static __gshared bool[]    staffedMask;
}

private size_t slotIndex(C)(ushort llc) @nogc nothrow
{
    return llc;
}

private bool inTable(C)(size_t idx) @nogc nothrow
{
    return Registry!C.bins.length > 0 && idx < Registry!C.bins.length;
}

/// Build a physical-group-indexed array: `make` runs once per physical group,
/// in `llcIndex` order, and sees that group's disposition. It may return
/// `C.init` / null for groups without accepted workers.
C[] makeBins(C)(const PoolResolution plan, scope C delegate(ref const GroupDisposition g) make)
{
    auto bins = new C[](plan.physicalGroupCount);
    foreach (i, ref g; plan.groups)
        bins[i] = make(g);
    return bins;
}

/// One C per physical group: `bins.length` must equal
/// `plan.physicalGroupCount`. For class or pointer C, every accepted group's
/// slot must be non-null. Not thread-safe. Setup only.
void install(C)(C[] bins, const PoolResolution plan)
{
    import std.conv : to;

    if (plan is null)
        throw new Exception("threadpool: install requires a PoolResolution");
    immutable groups = plan.physicalGroupCount;
    if (groups == 0 || bins.length != groups)
        throw new Exception("threadpool: install!" ~ C.stringof ~ " needs " ~ groups.to!string
            ~ " slots (one per physical group), got " ~ bins.length.to!string
            ~ "; build the table with makeBins from the same resolution");
    static if (is(C == class) || is(C == interface) || is(C == T*, T))
    {
        string missing;
        foreach (ref g; plan.groups)
            if (g.isAccepted && bins[g.llcIndex] is null)
                missing ~= (missing.length ? ", " : "") ~ g.llcIndex.to!string;
        if (missing.length)
            throw new Exception("threadpool: install!" ~ C.stringof
                ~ " has null slots for accepted groups: " ~ missing);
    }
    auto staffed = new bool[](groups);
    foreach (ref g; plan.groups)
        staffed[g.llcIndex] = g.isAccepted;

    uninstall!C();
    Registry!C.bins = bins;
    Registry!C.labels = new BinLabel[](bins.length);
    Registry!C.llcCount = groups;
    Registry!C.staffedMask = staffed;
}

/// True when the installed table's group `llc` was accepted in the
/// validating resolution. Thread-safe after `install!C`.
bool binStaffed(C)(ushort llc) @nogc nothrow
{
    return llc < Registry!C.staffedMask.length && Registry!C.staffedMask[llc];
}

/// Not thread-safe. Setup / teardown only. Do not call while workers use `home` / `search`.
void uninstall(C)()
{
    Registry!C.bins = null;
    Registry!C.labels = null;
    Registry!C.llcCount = 0;
    Registry!C.staffedMask = null;
}

/// Pointer form of `ref C home(C)()` — D refs cannot be null.
/// Thread-safe after `install!C` and until `uninstall!C`. Null if no current worker.
C* home(C)() @nogc nothrow
{
    auto w = currentWorker();
    if (w is null) return null;
    return homeFor!C(w);
}

/// Thread-safe after `install!C`. Null if `w` is null or nothing installed.
C* homeFor(C)(WorkerSelf* w) @nogc nothrow
{
    if (w is null || Registry!C.bins.length == 0) return null;
    auto idx = slotIndex!C(w.llcIndex);
    if (!inTable!C(idx)) return null;
    return &Registry!C.bins[idx];
}

/// Pointer form of `ref C search(C, L)(L label)`.
/// From a pool worker: first NUMA-local match. Otherwise: first match in the set.
/// Thread-safe after `install!C` / `setLabel` and until those run again.
C* search(C, L)(L label) @nogc nothrow
{
    auto w = currentWorker();
    if (w !is null)
        return searchNuma!C(w, label);
    foreach (i; 0 .. Registry!C.bins.length)
    {
        if (Registry!C.labels[i].matches(label))
            return &Registry!C.bins[i];
    }
    return null;
}

private C* searchNuma(C, L)(WorkerSelf* w, L label) @nogc nothrow
{
    if (w is null || Registry!C.bins.length == 0) return null;
    foreach (i; 0 .. w.numaLlcCount)
    {
        auto idx = slotIndex!C(w.numaLlcs[i]);
        if (inTable!C(idx) && Registry!C.labels[idx].matches(label))
            return &Registry!C.bins[idx];
    }
    return null;
}

/// Not thread-safe. Setup only. Do not call concurrently with `search`.
bool setLabel(C, L)(C* c, L label)
{
    if (c is null || Registry!C.bins.length == 0) return false;
    const idx = c - Registry!C.bins.ptr;
    if (idx < 0 || idx >= cast(ptrdiff_t) Registry!C.bins.length) return false;
    Registry!C.labels[idx].set(label);
    return true;
}

/// Not thread-safe. Setup only. Do not call concurrently with `search`.
bool setLabel(C, L)(ushort llc, L label)
{
    if (Registry!C.bins.length == 0) return false;
    auto idx = slotIndex!C(llc);
    if (!inTable!C(idx)) return false;
    Registry!C.labels[idx].set(label);
    return true;
}

/// Direct table access. Null if uninstalled or OOB. Not NUMA-filtered.
/// Thread-safe after `install!C` (SDL / producer threads use this).
C* at(C)(ushort llc) @nogc nothrow
{
    if (Registry!C.bins.length == 0) return null;
    auto idx = slotIndex!C(llc);
    if (!inTable!C(idx)) return null;
    return &Registry!C.bins[idx];
}

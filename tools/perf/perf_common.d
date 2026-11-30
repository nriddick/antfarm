/++
 + Shared timing, statistics, and bounded-slice CLI parsing helpers for
 + tools/perf/ benchmarks. Intentionally Farm-free so standalone benchmarks
 + such as c2c.d do not pull in antfarm.
 +/
module perf_common;

import core.stdc.stdio : snprintf;
import core.stdc.stdlib : atoi, strtoull;
import core.time : MonoTime;
import std.algorithm.sorting : sort;
import std.math : sqrt;
import std.string : toStringz;

long nowTicks() nothrow @nogc @system
{
    return MonoTime.currTime.ticks;
}

long ticksToNs(long dt) nothrow @nogc @system
{
    if (dt < 0) return 0;
    immutable tps = MonoTime.ticksPerSecond;
    return dt / tps * 1_000_000_000L + (dt % tps) * 1_000_000_000L / tps;
}

long nowNs() nothrow @nogc @system
{
    return (MonoTime.currTime - MonoTime.zero).total!"nsecs";
}

struct Quantiles
{
    size_t n;
    long p50, p90, p99, p999, mx;
}

/// Sort `xs` in place and compute p50/p90/p99/p99.9/max quantiles.
Quantiles quantilesOf(long[] xs)
{
    Quantiles q;
    q.n = xs.length;
    if (xs.length == 0)
        return q;
    sort(xs);
    immutable last = xs.length - 1;
    q.p50 = xs[xs.length / 2];
    q.p90 = xs[last * 90 / 100];
    q.p99 = xs[last * 99 / 100];
    q.p999 = xs[last * 999 / 1000];
    q.mx = xs[last];
    return q;
}

void fmtNs(char* buf, size_t n, long ns) nothrow @nogc
{
    if (ns >= 1_000_000)
        snprintf(buf, n, "%.2fms", ns / 1e6);
    else if (ns >= 1000)
        snprintf(buf, n, "%.1fus", ns / 1e3);
    else
        snprintf(buf, n, "%lldns", cast(long) ns);
}

struct Spread
{
    size_t n;
    double mean = 0;
    double stddev = 0;
    double median = 0;
    double min = 0;
    double max = 0;
}

Spread spreadOf(const(double)[] xs)
{
    Spread sp;
    sp.n = xs.length;
    if (xs.length == 0)
        return sp;
    auto s = xs.dup;
    sort(s);
    double sum = 0;
    foreach (x; s)
        sum += x;
    sp.mean = sum / s.length;
    double var = 0;
    foreach (x; s)
        var += (x - sp.mean) * (x - sp.mean);
    sp.stddev = s.length > 1 ? sqrt(var / (s.length - 1)) : 0.0;
    sp.median = s.length % 2 ? s[$ / 2] : (s[$ / 2 - 1] + s[$ / 2]) / 2.0;
    sp.min = s[0];
    sp.max = s[$ - 1];
    return sp;
}

/// Sort `xs` in place by `key` and return the middle element.
T medianBy(alias key, T)(T[] xs)
{
    if (xs.length == 0)
        return T.init;
    sort!((a, b) => key(a) < key(b))(xs);
    return xs[xs.length / 2];
}

/// Bounded-slice integer parsing: copies `s` to a NUL-terminated buffer so
/// non-NUL-terminated slices cannot read following digits.
uint parseUint(string s)
{
    return cast(uint) atoi(toStringz(s));
}

ulong parseUlong(string s)
{
    return strtoull(toStringz(s), null, 0);
}

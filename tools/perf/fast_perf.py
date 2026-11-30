#!/usr/bin/env python3
"""Cross-platform (<30s) performance smoke runner across all 7 AntFarm pillars.

  python3 tools/perf/fast_perf.py
  python3 tools/perf/fast_perf.py --build --out .build/fast-base.json
  python3 tools/perf/fast_perf.py --pillars payload,ring --compare .build/fast-base.json

Runs a tight single-pass smoke matrix covering payload throughput, dual-role
farms, tail latency, autonomous/private actor churn, fork-join + parallel
ranges, slot rings, and multithreaded fibers + scaling.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

_HERE = Path(__file__).resolve().parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))
import _perf_common as _common  # noqa: E402

ROOT = _common.ROOT
PILLARS = ("payload", "dual", "tail", "actors", "forkjoin", "ring", "fibers")
ACTOR_MODES = ("actor", "wave", "private", "private-slab", "tree-refill-slab")

BUILD_SOURCES = {
    "throughput": "tools/perf/throughput.d",
    "dual": "tools/perf/dual.d",
    "tail": "tools/perf/tail.d",
    "actor_churn": "tools/perf/actor_churn.d",
    "actor_churn_mimalloc": "tools/perf/actor_churn.d",
    "forkjoin_bench": "tools/perf/forkjoin_bench.d",
    "parallel": "tools/perf/parallel.d",
    "slot_ring": "tools/perf/slot_ring.d",
    "fiber_mt": "tools/perf/ant_fibers/benchmark_mt.d",
    "scaling": "tools/perf/scaling.d",
}

PARSERS = {
    "throughput": _common.parse_throughput,
    "dual": _common.parse_dual,
    "tail": _common.parse_tail,
    "actor_churn": _common.parse_churn,
    "actor_churn_mimalloc": _common.parse_churn,
    "forkjoin_bench": _common.parse_forkjoin,
    "parallel": _common.parse_parallel,
    "slot_ring": _common.parse_slot_ring,
    "fiber_mt": _common.parse_fiber,
    "scaling": _common.parse_scaling,
}


def resolve_allocator(allocator: str, bin_dir: Path, *, build: bool = False,
                      is_windows: bool | None = None) -> tuple[str, str]:
    """Choose (binary_name, allocator_arg) for actor_churn cells."""
    if allocator == "crt":
        return "actor_churn", "crt"
    if allocator == "mimalloc":
        return "actor_churn_mimalloc", "mimalloc"
    exe = _common.executable_path(bin_dir, "actor_churn_mimalloc", is_windows=is_windows)
    if exe.is_file() or (build and _common.mimalloc_archive(is_windows=is_windows).is_file()):
        return "actor_churn_mimalloc", "mimalloc"
    return "actor_churn", "crt"


def _cell(pillar: str, name: str, binary: str, cmd: list[str], unit: str,
          *, scale: float = 1.0, higher_is_better: bool = True) -> dict:
    return {
        "pillar": pillar, "name": name, "binary": binary, "cmd": cmd,
        "unit": unit, "scale": scale, "higher_is_better": higher_is_better,
    }


def cells_for(pillars, *, bin_dir: Path = _common.PERFTEST, cpus: int | None = None,
              order: list[int] | None = None, allocator: str = "auto",
              no_pin: bool = False, build: bool = False,
              is_windows: bool | None = None) -> list[dict]:
    """Build the ordered list of smoke cells for the requested pillars."""
    if order is None:
        order = list(range(max(1, cpus))) if cpus is not None else _common.cpu_order()
    c_count = max(1, cpus if cpus is not None else len(order))
    if len(order) < c_count:
        order = list(range(c_count))

    def exe(name: str) -> str:
        return str(_common.executable_path(bin_dir, name, is_windows=is_windows))

    out: list[dict] = []
    for pillar in pillars:
        if pillar == "payload":
            total = min(12, max(2, c_count))
            ns = max(1, total // 3)
            nc = max(1, total - ns)
            out.append(_cell(
                "payload", "payload_peak", "throughput",
                [exe("throughput"), "--once", "--nc", str(nc), "--nb", "0", "--ns", str(ns),
                 "--body", "1", "--batch", "1700", "--ac", "0", "--n", "50000000",
                 "--repeats", "1", "--constant-callandlength"],
                "Mpps",
            ))
            out.append(_cell(
                "payload", "payload_default", "throughput",
                [exe("throughput"), "--once", "--nc", str(min(4, max(1, c_count - 1))),
                 "--nb", "1", "--ns", "0", "--body", "16", "--batch", "80",
                 "--n", "4000000", "--repeats", "1"],
                "Mpps",
            ))
        elif pillar == "dual":
            out.append(_cell(
                "dual", "dual_default", "dual",
                [exe("dual"), "--nd", str(min(6, c_count)), "--body", "16", "--batch", "256",
                 "--consume", "1", "--ac", "3", "--n", "2000000", "--repeats", "1"],
                "Mpps",
            ))
        elif pillar == "tail":
            tail_nc = min(6, max(1, c_count - 1))
            pin_flags = ["--no-pin"] if (no_pin or c_count < 3) else []
            out.append(_cell(
                "tail", "tail_idle", "tail",
                [exe("tail"), "--nc", str(tail_nc), "--idle-only",
                 "--samples", "1000", "--warmup", "50", "--repeats", "1", *pin_flags],
                "p99 us", scale=1e-3, higher_is_better=False,
            ))
            out.append(_cell(
                "tail", "tail_mid", "tail",
                [exe("tail"), "--nc", str(tail_nc), "--mid-only", "--single-mid",
                 "--tlen", "256", "--spin", "1000", "--samples", "500",
                 "--warmup", "50", "--repeats", "1", *pin_flags],
                "p99 us", scale=1e-3, higher_is_better=False,
            ))
        elif pillar == "actors":
            ac_bin, ac_alloc = resolve_allocator(
                allocator, bin_dir, build=build, is_windows=is_windows)
            ac_cons = min(6, max(0, c_count - 1))
            pins = ("-" if (no_pin or ac_cons + 1 > len(order))
                    else ",".join(str(x) for x in order[:ac_cons + 1]))
            for mode in ACTOR_MODES:
                out.append(_cell(
                    "actors", f"actor_{mode}", ac_bin,
                    [exe(ac_bin), mode, "4096", "0.5", str(ac_cons), "256", "2",
                     ac_alloc, pins, "small", "16384"],
                    "Mcycles/s",
                ))
        elif pillar == "forkjoin":
            workers = min(8, c_count)
            out.append(_cell(
                "forkjoin", "forkjoin", "forkjoin_bench",
                [exe("forkjoin_bench"), "--fib", "35", "--reduce-n", "4000000",
                 "--grain", "1024", "--workers", str(workers), "--rounds", "3"],
                "ms", higher_is_better=False,
            ))
            out.append(_cell(
                "forkjoin", "parallel", "parallel",
                [exe("parallel"), f"--workers={workers}", "--n=100000",
                 "--grain=64", "--cost=16", "--rounds=5"],
                "ms/round", higher_is_better=False,
            ))
        elif pillar == "ring":
            pin_flags = ["--no-pin"] if no_pin else []
            out.append(_cell(
                "ring", "ring_mpsc", "slot_ring",
                [exe("slot_ring"), "--impl", "ring", "--mode", "mpsc",
                 "--threads", str(min(4, max(1, c_count - 1))),
                 "--n", "2000000", "--repeats", "1", *pin_flags],
                "Mops/s",
            ))
            out.append(_cell(
                "ring", "ring_dual", "slot_ring",
                [exe("slot_ring"), "--impl", "ring", "--mode", "dual",
                 "--threads", str(min(4, c_count)),
                 "--n", "2000000", "--repeats", "1", *pin_flags],
                "Mops/s",
            ))
        elif pillar == "fibers":
            out.append(_cell(
                "fibers", "fiber_mt", "fiber_mt",
                [exe("fiber_mt"), "50000", "private", str(min(8, c_count))],
                "Mfibers/s", scale=1e-6,
            ))
            out.append(_cell(
                "fibers", "scaling_create", "scaling",
                [exe("scaling"), "create", "16384"],
                "ms", higher_is_better=False,
            ))
            out.append(_cell(
                "fibers", "scaling_lifecycle", "scaling",
                [exe("scaling"), "lifecycle", "16384", "32"],
                "ms", higher_is_better=False,
            ))
        else:
            raise ValueError(f"unknown pillar {pillar!r}")
    return out


def build_command(name: str, bin_dir: Path, compiler: str = "ldc2",
                  *, is_windows: bool | None = None) -> list[str]:
    """Direct compiler invocation for one binary with isolated -od."""
    win = (os.name == "nt") if is_windows is None else is_windows
    target = _common.executable_path(bin_dir, name, is_windows=win)
    obj_dir = Path(bin_dir) / f".obj-{name}"
    opt = ["-O2", "-release"] if compiler == "ldc2" else ["-O", "-release"]
    cmd = [
        compiler, *opt, "-i",
        f"-I{ROOT}", f"-I{ROOT / 'threadpool/source'}",
        f"-I{ROOT / 'ant_fibers/source'}", f"-I{ROOT / 'forkjoin/source'}",
        f"-I{ROOT / 'tools/perf'}", f"-I{ROOT / 'tools/perf/ant_fibers'}",
        f"-od={obj_dir}", f"-of={target}",
        str(ROOT / BUILD_SOURCES[name]),
    ]
    if name == "fiber_mt":
        cmd.append(str(ROOT / "tools/perf/ant_fibers/bench_common.d"))
    if name == "actor_churn_mimalloc":
        archive = _common.mimalloc_archive(is_windows=win)
        ver_flag = "-d-version=AntfarmMimallocV3" if compiler == "ldc2" else "-version=AntfarmMimallocV3"
        cmd.append(ver_flag)
        if win and compiler == "ldc2":
            cmd.append("-mscrtlib=libcmt")
        cmd.append(str(archive))
        if not win:
            cmd += ["-L-lpthread", "-L-lrt", "-L-latomic"]
    return cmd


def build_binaries(names, bin_dir: Path, compiler: str = "ldc2", *, runner=None) -> list[str]:
    """Build missing requested binaries; returns list of failed binary names."""
    Path(bin_dir).mkdir(parents=True, exist_ok=True)
    failed: list[str] = []
    for name in dict.fromkeys(names):
        if _common.executable_path(bin_dir, name).is_file():
            continue
        cmd = build_command(name, bin_dir, compiler)
        print(f"building {name} ({compiler})...", flush=True)
        if runner is not None:
            rc = runner(cmd, cwd=str(ROOT))
        else:
            res = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True)
            rc = res.returncode
            if rc != 0:
                print(res.stderr.strip() or res.stdout.strip(), file=sys.stderr)
        if rc != 0:
            failed.append(name)
    return failed


def run_cell(cell: dict, *, runs: int = 1, timeout: float = 30.0, runner=None) -> dict:
    """Execute one smoke cell `runs` times and parse its primary metric."""
    run_fn = _common.run_cmd if runner is None else runner
    parse = PARSERS[cell["binary"]]
    env = {**os.environ, "ANTFARM_HUGE_PAGES": "0"}
    values: list[float] = []
    last_parsed = None
    reason = None
    wall_total = 0.0
    if runner is None and not Path(cell["cmd"][0]).is_file():
        return {
            **cell, "status": "failed", "reason": "missing binary (pass --build)",
            "metric": None, "values": [], "wall_s": 0.0, "parsed": None,
        }
    for _ in range(runs):
        t0 = time.monotonic()
        out, err, rc = run_fn(cell["cmd"], cwd=str(ROOT), env=env, timeout=timeout)
        wall_total += time.monotonic() - t0
        if rc != 0:
            reason = "timeout" if rc == "timeout" else f"rc={rc}"
            continue
        try:
            parsed = parse(out)
        except (ValueError, KeyError) as exc:
            reason = f"parse: {exc}"
            continue
        val = parsed.get("metric")
        if val is None:
            reason = "parse: missing metric"
            continue
        values.append(val * cell["scale"])
        last_parsed = parsed
    st = _common.sample_stats(values)
    ok = len(values) == runs and st is not None
    return {
        "pillar": cell["pillar"], "name": cell["name"], "binary": cell["binary"],
        "cmd": cell["cmd"], "unit": cell["unit"],
        "higher_is_better": cell["higher_is_better"],
        "status": "ok" if ok else "failed",
        "reason": None if ok else (reason or "incomplete"),
        "metric": st["median"] if st else None,
        "values": values, "wall_s": wall_total, "parsed": last_parsed,
    }


def load_baseline(path: Path) -> dict[str, float]:
    """Load baseline cell name -> metric mapping from a fast_perf JSON file."""
    data = json.loads(Path(path).read_text())
    rows = data["cells"] if isinstance(data, dict) and "cells" in data else data
    return {
        r["name"]: r["metric"]
        for r in rows
        if r.get("status") == "ok" and r.get("metric") is not None
    }


def _fmt_metric(value: float | None) -> str:
    if value is None:
        return "-"
    if abs(value) >= 100:
        return f"{value:,.1f}"
    if abs(value) >= 10:
        return f"{value:,.2f}"
    return f"{value:,.3f}"


def format_table(results: list[dict], *, baseline: dict[str, float] | None = None,
                 total_wall_s: float | None = None) -> str:
    """Render an aligned plain-text summary table with optional % delta."""
    show_delta = baseline is not None
    headers = ["Pillar", "Cell", "Metric", "Unit", "Wall"]
    if show_delta:
        headers.append("Delta")
    rows: list[list[str]] = []
    for r in results:
        if r["status"] == "ok":
            metric_s = _fmt_metric(r["metric"])
        else:
            metric_s = f"FAIL ({r.get('reason') or 'error'})"
        row = [r["pillar"], r["name"], metric_s, r["unit"], f"{r['wall_s']:.2f}s"]
        if show_delta:
            base = baseline.get(r["name"])
            if r["status"] == "ok" and base:
                pct = (r["metric"] - base) / base * 100.0
                row.append(f"{pct:+.1f}%")
            else:
                row.append("n/a")
        rows.append(row)
    widths = [max(len(h), *(len(r[i]) for r in rows)) if rows else len(h)
              for i, h in enumerate(headers)]
    align = ("<", "<", ">", "<", ">", ">")
    def fmt_row(cols):
        return "  ".join(f"{c:{align[i]}{widths[i]}}" for i, c in enumerate(cols))
    lines = [fmt_row(headers), "  ".join("-" * w for w in widths)]
    lines += [fmt_row(r) for r in rows]
    passed = sum(1 for r in results if r["status"] == "ok")
    elapsed = sum(r["wall_s"] for r in results) if total_wall_s is None else total_wall_s
    lines.append(f"\nTotal: {elapsed:.2f}s ({passed}/{len(results)} cells ok)")
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--build", action="store_true",
                    help="compile missing requested binaries directly with ldc2/dmd -i")
    ap.add_argument("--compiler", choices=("ldc2", "dmd"), default="ldc2")
    ap.add_argument("--pillars", default=",".join(PILLARS),
                    help="comma-separated subset of: " + ",".join(PILLARS))
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--allocator", choices=("auto", "crt", "mimalloc"), default="auto")
    ap.add_argument("--no-pin", action="store_true")
    ap.add_argument("--out", type=Path, help="write JSON results to PATH")
    ap.add_argument("--compare", type=Path, help="compare against baseline JSON")
    ap.add_argument("--timeout", type=float, default=30.0)
    ap.add_argument("--bin-dir", type=Path, default=_common.PERFTEST)
    return ap


def main(argv=None, *, runner=None, build_runner=None) -> int:
    ap = build_parser()
    args = ap.parse_args(argv)
    if args.runs < 1:
        ap.error("--runs must be at least 1")
    pillars = list(dict.fromkeys(p.strip() for p in args.pillars.split(",") if p.strip()))
    bad = [p for p in pillars if p not in PILLARS]
    if not pillars or bad:
        ap.error(f"unknown pillar(s): {', '.join(bad) if bad else 'none'}")
    baseline = load_baseline(args.compare) if args.compare else None
    order = _common.cpu_order()
    cells = cells_for(
        pillars, bin_dir=args.bin_dir, order=order, allocator=args.allocator,
        no_pin=args.no_pin, build=args.build,
    )
    if args.build:
        failed_builds = build_binaries(
            [c["binary"] for c in cells], args.bin_dir, args.compiler, runner=build_runner)
        if failed_builds:
            print(f"fast_perf: build failed for {', '.join(failed_builds)}", file=sys.stderr)
    t_start = time.monotonic()
    results = [run_cell(c, runs=args.runs, timeout=args.timeout, runner=runner) for c in cells]
    total_wall = time.monotonic() - t_start
    print(format_table(results, baseline=baseline, total_wall_s=total_wall))
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        _, ac_alloc = resolve_allocator(args.allocator, args.bin_dir, build=args.build)
        _common.write_json(args.out, {
            "schema": 1, "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "git_rev": _common.git_rev(), "cpu_model": _common.cpu_model(),
            "logical_cpus": len(order), "allocator": ac_alloc,
            "no_pin": args.no_pin, "runs": args.runs,
            "total_wall_s": total_wall, "cells": results,
        })
    return 0 if all(r["status"] == "ok" for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())

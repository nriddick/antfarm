"""Shared helpers and output parsers for tools/perf/ Python harnesses."""
from __future__ import annotations

import hashlib
import json
import math
import os
import platform
import re
import signal
import statistics
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PERFTEST = ROOT / "tools/perf"


def mimalloc_archive(*, is_windows: bool | None = None, root: Path = ROOT) -> Path:
    """Path to the pinned mimalloc static library for the active platform."""
    win = (os.name == "nt") if is_windows is None else is_windows
    base = Path(root) / "tests/actors/.build"
    if win:
        return base / "mimalloc-v3.7.0-windows-release/lib/mimalloc.lib"
    return base / "mimalloc-v3.7.0/libmimalloc.a"


def executable_path(bin_dir: str | Path, name: str, *, is_windows: bool | None = None) -> Path:
    """Native executable path for a compiled benchmark binary."""
    win = (os.name == "nt") if is_windows is None else is_windows
    return Path(bin_dir) / (name + ".exe" if win else name)


def as_text(data) -> str:
    """Decode bytes with replacement; coerce None to empty string."""
    if data is None:
        return ""
    if isinstance(data, bytes):
        return data.decode("utf-8", errors="replace")
    return data


def kill_process_group(proc, *, strict_windows: bool = True,
                       os_mod=os, subprocess_mod=subprocess) -> None:
    """Terminate a child process tree and reap the leader."""
    if os_mod.name == "nt":
        if proc.poll() is not None:
            return
        if strict_windows:
            result = subprocess_mod.run(
                ["taskkill", "/PID", str(proc.pid), "/T", "/F"],
                capture_output=True, text=True, timeout=15,
            )
            if result.returncode != 0 and proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
                raise RuntimeError(
                    "taskkill could not terminate the process tree: "
                    + result.stderr.strip()
                )
        else:
            subprocess_mod.run(
                ["taskkill", "/PID", str(proc.pid), "/T", "/F"],
                capture_output=True,
            )
        proc.wait(timeout=5)
        return
    for sig, wait in ((signal.SIGTERM, 2), (signal.SIGKILL, 5)):
        try:
            os_mod.killpg(proc.pid, sig)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=wait)
        except subprocess.TimeoutExpired:
            if sig == signal.SIGKILL:
                raise
        # The leader exiting does not imply its descendants exited. Always
        # send KILL to the remaining group, including an already-exited leader.


def run_cmd(cmd, *, cwd=None, env=None, timeout: float = 600.0, on_proc=None,
            popen_fn=subprocess.Popen, kill_fn=None):
    """Run one benchmark in its own session. Returns (stdout, stderr, rc|'timeout')."""
    kill = kill_process_group if kill_fn is None else kill_fn
    proc = popen_fn(
        cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, env=env, start_new_session=True,
    )
    if on_proc is not None:
        on_proc(proc)
    try:
        try:
            out, err = proc.communicate(timeout=timeout)
            return as_text(out), as_text(err), proc.returncode
        except subprocess.TimeoutExpired:
            kill(proc)
            try:
                out, err = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                out, err = b"", b""
            return as_text(out), as_text(err), "timeout"
    finally:
        if on_proc is not None:
            on_proc(None)


def sha256_file(path: str | Path) -> str:
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def read_text(path: str | Path, default=None):
    try:
        return Path(path).read_text().strip()
    except OSError:
        return default


def write_json(path: str | Path, obj, *, exclusive: bool = False, default=None) -> None:
    text = json.dumps(obj, indent=2, default=default) + "\n"
    p = Path(path)
    if exclusive:
        with p.open("x") as out:
            out.write(text)
    else:
        p.write_text(text)


def sample_stats(values, *, include_cv: bool = False):
    """Summary statistics over numeric samples; ignores None and NaN."""
    xs = [x for x in values if x is not None and not (isinstance(x, float) and math.isnan(x))]
    if not xs:
        return None
    med = statistics.median(xs)
    sd = statistics.stdev(xs) if len(xs) > 1 else 0.0
    out = {"median": med, "min": min(xs), "max": max(xs), "stddev": sd, "n": len(xs)}
    if include_cv:
        mean = statistics.fmean(xs)
        out["cv"] = sd / mean if mean else 0.0
    return out


def format_cpu_list(cpus) -> str:
    """Compact sysfs CPU list: [0, 1, 2, 8] -> '0-2,8'."""
    out = []
    start = prev = None
    for cpu in sorted(set(cpus)):
        if start is None:
            start = prev = cpu
        elif cpu == prev + 1:
            prev = cpu
        else:
            out.append(f"{start}-{prev}" if start != prev else str(start))
            start = prev = cpu
    if start is not None:
        out.append(f"{start}-{prev}" if start != prev else str(start))
    return ",".join(out)


def parse_cpuinfo(text: str) -> list[dict[str, str]]:
    procs = []
    for block in text.strip().split("\n\n"):
        fields = {
            k.strip(): v.strip()
            for line in block.splitlines() if ":" in line
            for k, v in [line.split(":", 1)]
        }
        if "processor" in fields:
            procs.append(fields)
    return procs


def cpu_order(sys_root: Path = Path("/sys"), *, os_mod=os) -> list[int]:
    """Logical CPUs in placement order: one LLC group at a time, its cores
    (one CPU each) before its SMT siblings. Falls back to numeric order where
    sysfs is unavailable."""
    count = os_mod.cpu_count() or 1
    base = Path(sys_root) / "devices/system/cpu"
    groups: dict[str, list[int]] = {}
    cores: dict[tuple[str, str], list[int]] = {}
    try:
        for cpu in range(count):
            topo = base / f"cpu{cpu}/topology"
            core = (topo / "core_id").read_text().strip()
            llc_path = base / f"cpu{cpu}/cache/index3/shared_cpu_list"
            llc = llc_path.read_text().strip() if llc_path.exists() else "all"
            groups.setdefault(llc, []).append(cpu)
            cores.setdefault((llc, core), []).append(cpu)
    except OSError:
        return list(range(count))
    order: list[int] = []
    for llc in sorted(groups, key=lambda key: min(groups[key])):
        members = sorted(groups[llc])
        primaries = sorted(min(cpus) for (g, _), cpus in cores.items() if g == llc)
        order += primaries + [cpu for cpu in members if cpu not in primaries]
    return order if len(order) == count else list(range(count))


def cpu_model() -> str:
    for line in (read_text("/proc/cpuinfo", "") or "").splitlines():
        if line.startswith("model name"):
            return line.split(":", 1)[1].strip()
    return platform.processor() or platform.machine()


def loadavg():
    try:
        return list(os.getloadavg())
    except (AttributeError, OSError):
        return None


def try_cmd(cmd, timeout: float = 20, *, cwd=None):
    try:
        r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout or "") + (r.stderr or "")
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, str(exc)


def git_rev(root: Path = ROOT):
    rc, out = try_cmd(["git", "-C", str(root), "rev-parse", "HEAD"])
    return out.strip() if rc == 0 else None


# ---------------------------------------------------------------- parsers


def _num(s: str) -> float:
    return float(s)


_ROW_RE = re.compile(
    r"^\s*(\d+)\s+(\d+)\s+(\S+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+"
    r"([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+(\d+)\s*$"
)


def parse_throughput(out: str) -> dict:
    """First successful throughput row."""
    for line in out.splitlines():
        m = _ROW_RE.match(line)
        if m:
            return {
                "k": int(m[1]), "nc": int(m[2]), "nb_or_nd": int(m[3]),
                "ns": int(m[4]), "body": int(m[5]), "batch": int(m[6]),
                "n": int(m[7]), "sec": _num(m[8]), "Mpps": _num(m[9]),
                "MiB_s": _num(m[10]), "stalls": int(m[11]),
                "metric": _num(m[9]),
            }
    raise ValueError("no throughput row")


def parse_dual(out: str) -> dict:
    """First successful dual-role row."""
    for line in out.splitlines():
        m = _ROW_RE.match(line)
        if m:
            return {
                "k": int(m[1]), "nd": int(m[2]), "tier": m[3], "body": int(m[4]),
                "batch": int(m[5]), "consume": int(m[6]), "n": int(m[7]),
                "sec": _num(m[8]), "Mpps": _num(m[9]), "MiB_s": _num(m[10]),
                "stalls": int(m[11]), "metric": _num(m[9]),
            }
    raise ValueError("no dual row")


def parse_churn(out: str) -> dict:
    d: dict = {}
    for key, pat, conv in (
        ("Mactor_cycles_s", r"Mactor_cycles/s=([\d.]+)", _num),
        ("Mselected_callbacks_s", r"Mselected_callbacks/s=([\d.]+)", _num),
        ("ns_per_cycle", r"ns/actor_cycle=([\d.]+)", _num),
        ("ns_per_wave", r"ns/wave=([\d.]+)", _num),
        ("dispatched_fraction", r"dispatched_fraction=([\d.]+)", _num),
        ("cross_thread_frees", r"cross_thread_frees=(\d+)", int),
        ("cross_thread_free_bytes", r"cross_thread_free_bytes=(\d+)", int),
        ("peak_rss_kib", r"peak_rss_kib=(\d+)", int),
    ):
        m = re.search(pat, out)
        if m:
            d[key] = conv(m[1])
    m = re.search(
        r"root_hint=(\S+) root_cost_hint=(\d+) root_hint_table=(\d+) root_hint_claims=(\d+)",
        out,
    )
    if m:
        d["root_cost_hint"] = int(m[2])
        d["root_hint_table"] = int(m[3])
        d["root_hint_claims"] = int(m[4])
    if "Mactor_cycles_s" in d:
        d["metric"] = d["Mactor_cycles_s"]
    elif "Mselected_callbacks_s" in d:
        d["metric"] = d["Mselected_callbacks_s"]
    else:
        raise ValueError("no churn metric")
    return d


def parse_ready(out: str) -> dict:
    m = re.search(r"Mactor/s=([\d.]+)", out)
    if not m:
        raise ValueError("no actor_ready metric")
    return {"Mactor_s": _num(m[1]), "metric": _num(m[1])}


def parse_scaling(out: str) -> dict:
    m = re.search(r"ms=([\d.]+)", out)
    if not m:
        raise ValueError("no scaling metric")
    return {"ms": _num(m[1]), "metric": _num(m[1])}


def _parse_tail_ns(text: str):
    if text in ("-", ""):
        return None
    m = re.match(r"([\d.]+)(ns|us|ms)", text)
    if not m:
        return None
    return float(m[1]) * {"ns": 1.0, "us": 1e3, "ms": 1e6}[m[2]]


def parse_tail(out: str) -> dict:
    """All scene rows -> list of dicts; metric is p99 in ns."""
    rows = []
    pat = re.compile(
        r"^\s*(idle|mid-drain|burst|near-full)\s+(\d+)\s+(\d+)\s+(\S+)\s+"
        r"(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\d+)\s+(\d+)"
    )
    for line in out.splitlines():
        m = pat.match(line)
        if not m:
            continue
        rows.append({
            "scene": m[1], "nc": int(m[2]), "tlen": int(m[3]), "spin": m[4],
            "n": m[5], "p50_ns": _parse_tail_ns(m[6]), "p99_ns": _parse_tail_ns(m[7]),
            "p999_ns": _parse_tail_ns(m[8]), "max_ns": _parse_tail_ns(m[9]),
            "miss": int(m[10]), "zero": int(m[11]),
        })
    if not rows:
        raise ValueError("no tail rows")
    prim = next(
        (r for r in rows if r["scene"] == "mid-drain" and r["tlen"] == 256 and r["spin"] == "1us"),
        rows[0],
    )
    return {"rows": rows, "metric": prim["p99_ns"]}


def parse_fiber(out: str) -> dict:
    d: dict = {}
    for label, pat in (
        ("create_fibers_s", r"^create:\s+\d+ fibers in [\d.]+ s: ([\d.]+) fibers/s"),
        ("run_fibers_s", r"^run\s*:\s+\d+ fibers in [\d.]+ s: ([\d.]+) fibers/s"),
        ("warm_run_fibers_s", r"^run\s+\(warm pool\):\s+\d+ fibers in [\d.]+ s: ([\d.]+) fibers/s"),
    ):
        m = re.search(pat, out, re.M)
        if m:
            d[label] = _num(m[1])
    for label, suffix in (("total_fibers_s", ""), ("warm_total_fibers_s", r"\s+\(warm pool\)")):
        total_prefix = r"^total" + suffix + r"\s*:"
        total = re.search(total_prefix + r"\s+(\d+) fibers in ([\d.]+) s:", out, re.M)
        rate_only_st = not re.search(r"^workers:", out, re.M) and re.search(
            total_prefix + r"\s+\d+(?:\.\d+)? fibers/s\s*$", out, re.M
        )
        if re.search(total_prefix, out, re.M) and not rate_only_st:
            if not total:
                raise ValueError("invalid fiber burst timing/count")
            count, seconds = int(total[1]), float(total[2])
            stage_counts = re.findall(r"^(?:create|run)" + suffix + r"\s*:\s+(\d+) fibers", out, re.M)
            if count <= 0 or seconds <= 0 or any(int(n) != count for n in stage_counts):
                raise ValueError("invalid fiber burst timing/count")
            d[label] = count / seconds
            continue
        stages = [
            re.search(r"^" + stage + suffix + r"\s*:\s+(\d+) fibers in ([\d.]+) s:", out, re.M)
            for stage in ("create", "run")
        ]
        if all(stages):
            create, run = stages
            count = int(create[1])
            seconds = float(create[2]) + float(run[2])
            if count <= 0 or count != int(run[1]) or seconds <= 0:
                raise ValueError("invalid fiber burst timing/count")
            d[label] = count / seconds
    if re.search(r"^workers:", out, re.M):
        if "total_fibers_s" not in d or "warm_total_fibers_s" not in d:
            raise ValueError("no complete multithread fiber burst timings")
        return d | {"metric": d["total_fibers_s"], "metric_kind": "spawn_and_drain"}
    if "run_fibers_s" not in d:
        raise ValueError("no fiber metric")
    return d | {"metric": d["run_fibers_s"], "metric_kind": "drain"}


_SLOT_RING_TP_RE = re.compile(
    r"^\s*(vyukov32|ring|farm)\s+(same|dual|spmc|mpsc)\s+(\d+)\s+(\d+)\s+(\S+)\s+"
    r"(\d+)\s+(\d+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+(\d+)\s+(\d+)\s*$"
)
_SLOT_RING_LAT_RE = re.compile(
    r"^\s*(vyukov32|ring|farm)\s+(latency)\s+(\d+)\s+(\d+)\s+(\S+)\s+"
    r"(\d+)\s+(\d+)\s+([\d.]+)\s+-\s+-\s+(\d+)\s+(\d+)\s+"
    r"([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$"
)


def parse_slot_ring(out: str) -> dict:
    """First successful slot_ring throughput or latency row."""
    for line in out.splitlines():
        m = _SLOT_RING_TP_RE.match(line)
        if m:
            mops = _num(m[9])
            return {
                "impl": m[1], "mode": m[2], "threads": int(m[3]), "rings": int(m[4]),
                "policy": m[5], "cap_or_qs": int(m[6]), "n": int(m[7]),
                "sec": _num(m[8]), "Mops": mops, "ns_per_op": _num(m[10]),
                "stalls": int(m[11]), "foreign": int(m[12]), "metric": mops,
            }
        m = _SLOT_RING_LAT_RE.match(line)
        if m:
            p50 = _num(m[11])
            return {
                "impl": m[1], "mode": m[2], "threads": int(m[3]), "rings": int(m[4]),
                "policy": m[5], "cap_or_qs": int(m[6]), "n": int(m[7]),
                "sec": _num(m[8]), "stalls": int(m[9]), "target_ring": int(m[10]),
                "p50_ns": p50, "p90_ns": _num(m[12]), "p99_ns": _num(m[13]),
                "max_ns": _num(m[14]), "metric": p50,
            }
    raise ValueError("no slot_ring row")


_PARALLEL_ROW_RE = re.compile(
    r"^\s*(\d+),(\d+),(\d+),(\d+),(\d+),(\d+),(\d+),([\d.]+),([\d.]+)\s*$"
)


def parse_parallel(out: str) -> dict:
    """CSV output from tools/perf/parallel; metric is ms_per_round."""
    for line in out.splitlines():
        m = _PARALLEL_ROW_RE.match(line)
        if m:
            workers, n, grain = int(m[1]), int(m[2]), int(m[3])
            cost, cost_class, embedded, rounds = int(m[4]), int(m[5]), int(m[6]), int(m[7])
            ns_per_round = _num(m[8])
            ring_words = _num(m[9])
            ms_per_round = ns_per_round / 1e6
            return {
                "workers": workers, "n": n, "grain": grain, "cost": cost,
                "cost_class": cost_class, "embedded": embedded, "rounds": rounds,
                "ns_per_round": ns_per_round, "ms_per_round": ms_per_round,
                "ring_words_per_round": ring_words,
                "Mitems_s": ((n + embedded) * 1e3 / ns_per_round) if ns_per_round > 0 else None,
                "metric": ms_per_round,
            }
    raise ValueError("no parallel CSV row")


def parse_forkjoin(out: str) -> dict:
    """Output from tools/perf/forkjoin_bench; metric is fib_ms (or reduce_ms)."""
    d: dict = {}
    for line in out.splitlines():
        low = line.strip().lower()
        ms_match = re.search(r"\b(?:median_ms|ms)=([\d.]+)", line)
        if low.startswith("fib") and ms_match:
            d["fib_ms"] = _num(ms_match[1])
        elif low.startswith("reduce") and ms_match:
            d["reduce_ms"] = _num(ms_match[1])
    for key, pat, conv in (
        ("fib_ms", r"\bfib_ms=([\d.]+)", _num),
        ("reduce_ms", r"\breduce_ms=([\d.]+)", _num),
        ("reduce_Mitems_s", r"\breduce_Mitems/s=([\d.]+)", _num),
        ("workers", r"\bworkers=(\d+)", int),
    ):
        if key not in d:
            m = re.search(pat, out)
            if m:
                d[key] = conv(m[1])
    if "fib_ms" in d and "reduce_ms" in d:
        d["total_ms"] = d["fib_ms"] + d["reduce_ms"]
    if "fib_ms" in d:
        d["metric"] = d["fib_ms"]
    elif "reduce_ms" in d:
        d["metric"] = d["reduce_ms"]
    else:
        m = re.search(r"\b(?:median_ms|ms)=([\d.]+)", out)
        if not m:
            raise ValueError("no forkjoin metric")
        d["ms"] = _num(m[1])
        d["metric"] = d["ms"]
    return d

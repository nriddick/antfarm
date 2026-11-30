#!/usr/bin/env python3
"""Off-CCD measurement runner and summarizer for tools/perf/offccd and tools/perf/c2c.

  python3 -B offccd_sweep.py --suite smoke --out /tmp/offccd-smoke --runs 2 --window-ms 300
  python3 -B offccd_sweep.py --suite calib,main-c,main-p --out DIR --probe-perf
  python3 -B offccd_sweep.py --summarize DIR [DIR ...]

Cells run in seeded-shuffled interleaved rounds (no quiescence waits, nothing
discarded for noise); cells with CV or range above the thresholds get top-up
runs. Placement comes from the drivers (threadpool eligible L3 groups); the
runner never computes topology. It records the first driver run's topology
in metadata.json and refuses to merge runs from different CPU models, OS
scopes or grouping sources. Skipped and invalid runs never enter statistics.
"""
import argparse
import hashlib
import json
import os
import pathlib
import platform
import random
import re
import subprocess
import sys
import tempfile
import time

P = pathlib.Path
HERE = P(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import _perf_common as _common  # noqa: E402
from _offccd_report import (  # noqa: E402, F401
    MixedRunsError,
    OFF_SWEEPS,
    _m,
    answers,
    cell_stats,
    check_mergeable,
    combo_of,
    derive,
    find,
    fmt,
    group_cells,
    med,
    num,
    pct,
    plan_key,
    ratio,
    render_markdown,
    run_metrics,
    select_topup,
    sensitive,
    stats,
    summarize,
    summarize_calib,
    table,
)

ROOT = _common.ROOT

COMBOS4 = [('touch', 1700, 'stream'), ('touch', 1700, 'phased'),
           ('touch', 16, 'stream'), ('touch', 16, 'phased')]
COMBOS8 = [(cost, batch, mode) for cost in ('touch', 'w100') for batch in (16, 1700)
           for mode in ('stream', 'phased')]
SUITES = ('calib', 'main-c', 'main-p', 'combined', 'ctl-equal', 'ctl-small', 'ctl-pack',
          'ctl-mirror', 'ctl-rolesplit', 'smt', 'layouts', 'perf', 'lat', 'smoke')


# ---- suites -----------------------------------------------------------------

def cell(suite, sweep, args, k=0, role=None, arm=None, kp=None, cost='touch', batch=1700,
         mode='stream', layout='uniform', driver='offccd'):
    labels = dict(suite=suite, sweep=sweep, k=k, role=role, arm=arm, kp=kp,
                  cost=cost, batch=batch, mode=mode, layout=layout)
    cid = '/'.join(str(x) for x in (suite, sweep, arm or '-', role or '-',
                                     f'k{k}' if kp is None else f'kp{kp}kc{k}',
                                     cost, batch, mode, layout))
    return dict(id=cid, driver=driver, labels=labels, args=list(args))


def suite_cells(name, mirror_llc=1):
    """Pure: the cells of one suite. `mirror_llc` is the group the mirror
    controls use as home (the plan's remote group); None marks them skipped."""
    cells = []
    mirror = ['--home-llc', str(mirror_llc)] if mirror_llc is not None else None
    if name == 'calib':
        return [cell('calib', 'calib', ['--mode', m] + (['--pairs', 'all'] if m == 'pingpong' else []),
                     arm=m, driver='c2c') for m in ('pingpong', 'rmw', 'pull')]
    if name == 'main-c':
        for k in range(9):
            for cost, batch, mode in COMBOS8:
                cells.append(cell(name, 'S_C', ['--off-c', str(k)], k, 'consumer',
                                  cost=cost, batch=batch, mode=mode))
    elif name == 'main-p':
        for k in range(1, 9):
            for cost, batch, mode in COMBOS8:
                cells.append(cell(name, 'S_P', ['--off-p', str(k)], k, 'producer',
                                  cost=cost, batch=batch, mode=mode))
    elif name == 'combined':
        for kk in (1, 2, 4):
            for cost, batch, mode in COMBOS4:
                cells.append(cell(name, 'combined', ['--off-p', str(kk), '--off-c', str(kk)],
                                  kk, 'both', kp=kk, cost=cost, batch=batch, mode=mode))
    elif name == 'ctl-equal':
        for cost, batch, mode in COMBOS4:
            cells.append(cell(name, 'equal', ['--home-extra-c', '1'], 1, 'consumer', 'on',
                              cost=cost, batch=batch, mode=mode))
    elif name == 'ctl-small':
        small = ['--home-p', '1', '--home-c', '2']
        for cost, batch, mode in (('touch', 1700, 'stream'), ('touch', 1700, 'phased'),
                                  ('touch', 16, 'stream')):
            cells.append(cell(name, 'small', small, 0, None, 'base', cost=cost, batch=batch, mode=mode))
            for role, flag in (('consumer', 'c'), ('producer', 'p')):
                for k in (1, 3, 5):
                    for arm, where in (('off', f'--off-{flag}'), ('on', f'--home-extra-{flag}')):
                        cells.append(cell(name, 'small', small + [where, str(k)], k, role, arm,
                                          cost=cost, batch=batch, mode=mode))
    elif name == 'ctl-pack':
        for n in range(1, 7):
            for batch in (1700, 16):
                cells.append(cell(name, 'pack', ['--home-c', str(n)], n, 'consumer',
                                  batch=batch))
    elif name == 'ctl-mirror':
        placements = [(0, None, [])]
        placements += [(k, 'consumer', ['--off-c', str(k)]) for k in (1, 4, 8)]
        placements += [(k, 'producer', ['--off-p', str(k)]) for k in (1, 4, 8)]
        for k, role, extra in placements:
            for cost, batch, mode in COMBOS4:
                c = cell(name, 'mirror', (mirror or []) + extra, k, role, 'mirror',
                         cost=cost, batch=batch, mode=mode)
                if mirror is None:
                    c['skip'] = 'single-llc'
                cells.append(c)
    elif name == 'ctl-rolesplit':
        split = ['--home-p', '2', '--home-c', '0', '--off-c', '5']
        for arm, extra in (('main', []), ('mirror', mirror)):
            for cost, batch, mode in COMBOS4:
                c = cell(name, 'rolesplit', (extra or []) + split, 5, 'consumer', arm,
                         cost=cost, batch=batch, mode=mode)
                if extra is None:
                    c['skip'] = 'single-llc'
                cells.append(c)
    elif name == 'smt':
        for role, flag, ks in (('consumer', 'c', (1, 3, 5)), ('producer', 'p', (1, 2))):
            for k in ks:
                for batch in (1700, 16):
                    cells.append(cell(name, 'smt', [f'--smt-{flag}', str(k)], k, role, batch=batch))
    elif name == 'layouts':
        for layout in ('compact',):
            for mode in ('stream', 'phased'):
                for k in (0, 1, 4, 8):
                    cells.append(cell(name, 'S_C', ['--off-c', str(k)], k, 'consumer', batch=256,
                                      mode=mode, layout=layout))
                for k in (1, 4, 8):
                    cells.append(cell(name, 'S_P', ['--off-p', str(k)], k, 'producer', batch=256,
                                      mode=mode, layout=layout))
    elif name == 'perf':
        for k in (0, 1, 4, 8):
            for batch in (16, 1700):
                c = cell(name, 'perf', ['--off-c', str(k)], k, 'consumer', batch=batch)
                c['perf'] = True
                cells.append(c)
    elif name == 'lat':
        for k in (0, 1, 4, 8):
            cells.append(cell(name, 'lat', ['--off-c', str(k), '--lat-every', '64'], k, 'consumer'))
    elif name == 'smoke':
        for mode in ('stream', 'phased'):
            for k in (0, 1, 8):
                cells.append(cell(name, 'S_C', ['--off-c', str(k)], k, 'consumer', mode=mode))
            for k in (1, 8):
                cells.append(cell(name, 'S_P', ['--off-p', str(k)], k, 'producer', mode=mode))
        cells.append(cell(name, 'equal', ['--home-extra-c', '1'], 1, 'consumer', 'on'))
        cells.append(cell(name, 'calib', ['--mode', 'pingpong', '--pairs', 'classes'],
                          arm='pingpong', driver='c2c'))
    else:
        raise ValueError(f'unknown suite {name}')
    return cells


def executable_path(bin_dir, name):
    return _common.executable_path(bin_dir, name, is_windows=(sys.platform == 'win32'))


def offccd_argv(c, bin_dir, window_ms, seed):
    lb = c['labels']
    return [str(executable_path(bin_dir, 'offccd'))] + c['args'] + [
        '--cost', lb['cost'], '--batch', str(lb['batch']), '--mode', lb['mode'],
        '--layout', lb['layout'], '--window-ms', str(window_ms), '--seed', str(seed)]


# ---- process helpers --------------------------------------------------------

def sha(path):
    return _common.sha256_file(path)


def kill_process_group(proc):
    return _common.kill_process_group(
        proc, strict_windows=False, os_mod=os, subprocess_mod=subprocess)


def run_cmd(cmd, timeout, cwd=None):
    """One driver in its own session. Returns (stdout, stderr, rc|'timeout')."""
    return _common.run_cmd(
        cmd, cwd=cwd, timeout=timeout, popen_fn=subprocess.Popen, kill_fn=kill_process_group)


def try_cmd(cmd, timeout=20):
    return _common.try_cmd(cmd, timeout=timeout)


read_text = _common.read_text
loadavg = _common.loadavg
cpu_model = _common.cpu_model


def online_cpus():
    spec = read_text('/sys/devices/system/cpu/online', '')
    cpus = []
    for part in filter(None, spec.split(',')):
        a, _, b = part.partition('-')
        cpus += list(range(int(a), int(b or a) + 1))
    return cpus


# ---- host metadata and perf probe --------------------------------------------

PERF_EVENT_RE = re.compile(r'fills_from_sys|ext_cache|l3_', re.I)


def probe_perf():
    """Record perf availability; never changes perf_event_paranoid."""
    probe = dict(paranoid=read_text('/proc/sys/kernel/perf_event_paranoid'),
                 event_source_visible=P('/sys/bus/event_source/devices').exists(),
                 ibs_op=P('/sys/bus/event_source/devices/ibs_op').exists())
    rc, out = try_cmd(['perf', '--version'])
    probe['version'] = out.strip() if rc == 0 else None
    if rc != 0:
        probe.update(stat='unavailable', c2c='unavailable', events=[], reason='perf not found')
        return probe
    rc, out = try_cmd(['perf', 'stat', '-x,', '-e', 'cycles:u', '--', 'true'])
    probe['stat_generic'] = 'available' if rc == 0 and 'not supported' not in out else 'unavailable'
    rc, out = try_cmd(['perf', 'list'], timeout=60)
    names = {ln.split()[0] for ln in out.splitlines() if ln.strip()} if rc == 0 else set()
    events = sorted((n for n in names if PERF_EVENT_RE.search(n) and not n.endswith(':')),
                    key=lambda n: ('fills_from_sys' not in n, 'ext_cache' not in n, n))
    probe['events'] = events
    probe['event'] = events[0] if events else None
    if events:
        rc, out = try_cmd(['perf', 'stat', '-x,', '-e', events[0] + ':u', '--', 'true'])
        ok = rc == 0 and 'not supported' not in out and '<not counted>' not in out
        probe['stat'] = 'available' if ok else 'unavailable'
        probe['stat_output'] = out.strip()[-400:]
    else:
        probe['stat'] = 'unavailable'
        probe['stat_output'] = 'no matching remote-fill event in perf list'
    with tempfile.TemporaryDirectory() as d:
        rc, out = try_cmd(['perf', 'c2c', 'record', '-o', str(P(d) / 'c2c.data'), '--', 'sleep', '0.05'])
    probe['c2c'] = 'available' if rc == 0 else 'unavailable'
    probe['c2c_output'] = out.strip()[-400:]
    return probe


def git_state():
    rc, head = try_cmd(['git', '-C', str(ROOT), 'rev-parse', 'HEAD'])
    _, status = try_cmd(['git', '-C', str(ROOT), 'status', '--porcelain', '--untracked-files=no'])
    _, diff = try_cmd(['git', '-C', str(ROOT), 'diff', 'HEAD'])
    return dict(head=head.strip() if rc == 0 else None, dirty=bool(status.strip()),
                diff_sha256=hashlib.sha256(diff.encode()).hexdigest())


def host_metadata(bin_dir, seed, host_note, perf):
    cpus = online_cpus()

    def per_cpu(name):
        return {c: read_text(f'/sys/devices/system/cpu/cpu{c}/cpufreq/{name}', 'unavailable')
                for c in cpus}

    binaries = {n: sha(path) for n in ('offccd', 'c2c')
                if (path := executable_path(bin_dir, n)).is_file()}
    tools = {}
    for tool in ('ldc2', 'dmd'):
        rc, out = try_cmd([tool, '--version'])
        tools[tool] = out.splitlines()[0] if rc == 0 and out else None
    affinity = sorted(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else None
    return dict(
        cpu_model=cpu_model(), uname=' '.join(platform.uname()), tools=tools, git=git_state(),
        binaries=binaries, governors=per_cpu('scaling_governor'),
        epp=per_cpu('energy_performance_preference'),
        thp=read_text('/sys/kernel/mm/transparent_hugepage/enabled'),
        perf_event_paranoid=read_text('/proc/sys/kernel/perf_event_paranoid'),
        runner_affinity=affinity, seed=seed, perf=perf, host_note=host_note,
        topology=None)


# ---- running ----------------------------------------------------------------

def parse_driver(out):
    for line in reversed(out.strip().splitlines()):
        try:
            return json.loads(line)
        except ValueError:
            continue
    return None


def run_cell(c, a, round_idx, order, topup, cpu_model_, perf_event=None, perf_dir=None):
    """Run one offccd cell; returns the runs.jsonl row."""
    argv = offccd_argv(c, a.bin_dir, a.window_ms, a.seed)
    perf_file = None
    if perf_event:
        perf_file = P(perf_dir) / f'{len(list(P(perf_dir).iterdir())):05d}.csv'
        argv = ['perf', 'stat', '-x,', '-o', str(perf_file), '-e', perf_event + ':u', '--'] + argv
    la0 = loadavg()
    t0 = time.monotonic()
    out, err, rc = run_cmd(argv, a.timeout)
    wall = time.monotonic() - t0
    result = parse_driver(out)
    if result is None:
        result = dict(status='invalid', reason='timeout' if rc == 'timeout' else 'driver-error')
    row = dict(cell=c['id'], labels=c['labels'], argv=argv, rc=rc, wall_s=wall,
               loadavg_start=la0, loadavg_end=loadavg(), round=round_idx, order=order,
               topup=topup, cpu_model=cpu_model_, result=result, stderr=err[-2000:])
    if perf_file is not None and perf_file.exists():
        row['perf'] = parse_perf_stat(perf_file.read_text())
    return row


def parse_perf_stat(text):
    counts = {}
    for line in text.splitlines():
        f = line.split(',')
        if len(f) >= 3 and not line.startswith('#'):
            try:
                counts[f[2]] = float(f[0])
            except ValueError:
                counts[f[2]] = None
    return counts


def skip_row(c, reason, cpu_model_):
    return dict(cell=c['id'], labels=c['labels'], argv=None, rc=None, wall_s=0.0, round=0,
                order=0, topup=False, cpu_model=cpu_model_,
                result=dict(status='skipped', reason=reason))


def run_calib(c, a, out_dir):
    argv = [str(executable_path(a.bin_dir, 'c2c'))] + c['args']
    out, err, rc = run_cmd(argv, max(a.timeout, 600))
    lines = []
    for ln in out.splitlines():
        try:
            lines.append(json.loads(ln))
        except ValueError:
            pass
    (P(out_dir) / 'calib').mkdir(exist_ok=True)
    with (P(out_dir) / 'calib' / f"{c['labels']['arm']}.jsonl").open('a') as f:
        for ln in lines:
            f.write(json.dumps(ln) + '\n')
    return dict(cell=c['id'], argv=argv, rc=rc, lines=len(lines), stderr=err[-2000:])


def mirror_group(topo):
    """Pure: the group the mirror controls use as home, or None. Only the
    plan's own remote group qualifies, and never on a single-LLC scope, where
    a "mirror" would be a second home-only run."""
    if not topo or topo.get('single_llc'):
        return None
    return topo.get('remote_llc')


def run_suites(a):
    out = P(a.out)
    if out.exists():
        raise SystemExit(f'--out {out} must not exist (evidence is never overwritten)')
    out.mkdir(parents=True)
    (out / 'raw').mkdir()
    perf = probe_perf() if a.probe_perf or 'perf' in a.suites else None
    meta = host_metadata(a.bin_dir, a.seed, a.host_note, perf)
    meta['arguments'] = {k: v for k, v in vars(a).items() if k != 'func'}

    def dump_meta():
        _common.write_json(out / 'metadata.json', meta, default=str)

    dump_meta()

    probe_out, _, _ = run_cmd(
        [str(executable_path(a.bin_dir, 'offccd')), '--plan-only', '--off-c', '1'], a.timeout)
    first = parse_driver(probe_out) or {}
    topo = first.get('topology')
    meta['topology'] = topo
    dump_meta()
    mirror_llc = mirror_group(topo)

    cells = []
    for s in a.suites:
        cells += suite_cells(s, mirror_llc)
    calib = [c for c in cells if c['driver'] == 'c2c']
    runs_cells = [c for c in cells if c['driver'] == 'offccd']
    perf_event = perf.get('event') if perf and perf.get('stat') == 'available' else None
    perf_dir = out / 'perf'
    if any(c.get('perf') for c in runs_cells) and perf_event:
        perf_dir.mkdir()

    meta['calib_runs'] = [run_calib(c, a, out) for c in calib]
    dump_meta()

    rows_path = out / 'raw' / 'runs.jsonl'
    rows = []
    model = meta['cpu_model']
    with rows_path.open('w') as log:
        def write(row):
            rows.append(row)
            log.write(json.dumps(row) + '\n')
            log.flush()

        settled = {}
        for c in runs_cells:
            if c.get('skip'):
                settled[c['id']] = c['skip']
            elif c.get('perf') and not perf_event:
                settled[c['id']] = 'perf-unavailable'
        for c in runs_cells:
            if c['id'] in settled:
                write(skip_row(c, settled[c['id']], model))

        def one_round(todo, round_idx, topup):
            order = list(todo)
            random.Random(a.seed * 1000 + round_idx).shuffle(order)
            for pos, c in enumerate(order):
                if c['id'] in settled:
                    continue
                row = run_cell(c, a, round_idx, pos, topup, model,
                               perf_event if c.get('perf') else None, perf_dir)
                write(row)
                if row['result'].get('status') == 'skipped':
                    settled[c['id']] = row['result'].get('reason')
                print(f"[{round_idx}:{pos + 1}/{len(order)}] {c['id']} "
                      f"{row['result'].get('status')} {row['result'].get('reason') or ''} "
                      f"{row['wall_s']:.1f}s", flush=True)

        for r in range(a.runs):
            one_round(runs_cells, r, False)
        if a.topup_runs:
            noisy = select_topup(rows, a.cv_threshold, a.range_threshold)
            todo = [c for c in runs_cells if c['id'] in noisy]
            for r in range(a.topup_runs):
                one_round(todo, a.runs + r, True)
            meta['topup_cells'] = sorted(noisy)
            dump_meta()
    write_summary(out, rows, load_calib(out), meta, a)


def load_calib(out):
    lines = []
    for f in sorted((P(out) / 'calib').glob('*.jsonl')) if (P(out) / 'calib').exists() else []:
        lines += [json.loads(ln) for ln in f.read_text().splitlines() if ln.strip()]
    return lines


def write_summary(out, rows, calib, meta, a):
    summary = summarize(rows, calib, meta, a.cv_threshold, a.range_threshold)
    _common.write_json(P(out) / 'summary.json', summary, default=str)
    (P(out) / 'summary.md').write_text(render_markdown(summary))
    return summary


# ---- CLI ----------------------------------------------------------------------

def summarize_dirs(dirs, a):
    rows, calib, meta = [], [], None
    for d in dirs:
        rows += [json.loads(ln) for ln in (P(d) / 'raw' / 'runs.jsonl').read_text().splitlines() if ln.strip()]
        calib += load_calib(d)
        meta = meta or json.loads((P(d) / 'metadata.json').read_text())
    target = P(dirs[0])
    return write_summary(target, rows, calib, meta, a)


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--suite', default='smoke', help='comma-separated: ' + ','.join(SUITES))
    p.add_argument('--out')
    p.add_argument('--runs', type=int, default=5)
    p.add_argument('--topup-runs', type=int, default=6)
    p.add_argument('--cv-threshold', type=float, default=0.03)
    p.add_argument('--range-threshold', type=float, default=0.06)
    p.add_argument('--seed', type=int, default=1)
    p.add_argument('--window-ms', type=int, default=1000)
    p.add_argument('--probe-perf', action='store_true')
    p.add_argument('--bin-dir', default=str(HERE))
    p.add_argument('--timeout', type=float, default=30)
    p.add_argument('--host-note', default=None, help='free text: BIOS/PBO/CPPC state')
    p.add_argument('--summarize', nargs='+', metavar='DIR')
    a = p.parse_args(argv)
    if a.summarize:
        try:
            summarize_dirs(a.summarize, a)
        except MixedRunsError as e:
            print(f'offccd_sweep: {e}', file=sys.stderr)
            return 2
        return 0
    a.suites = [s for s in a.suite.split(',') if s]
    bad = [s for s in a.suites if s not in SUITES]
    if bad or not a.out:
        p.error(f'unknown suite(s) {bad}' if bad else '--out is required')
    run_suites(a)
    return 0


if __name__ == '__main__':
    sys.exit(main())

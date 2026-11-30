#!/usr/bin/env python3
"""Run the staffing matrix: tools/perf/staffing.d over sets of processors and
worker counts, in shuffled rounds, and collect its RESULT lines.

  python -B tools/perf/staffing_matrix.py [--rounds 3] [--seconds 10]
      [--sat-seconds 3] [--out DIR] [--cells full|pilot|shape] [--streams 3]

Each cell is a set (free, p, p+smt, p+e) and a worker count. A cell runs a
light burst and a heavy burst at 240 Hz and a saturated run. The order of the
cells is shuffled in every round, each run waits for one thread's unit time to
come back near its value on the rested machine, and every line carries the
wall-clock times of its run so that power samples can be joined to it.

The counts are for a machine with 6 P-cores with two processors each and 8
E-cores. Windows: the package power is sampled once a second if the RAPL
counter is there.
"""
import argparse
import os
import platform
import random
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
WINDOWS = platform.system() == 'Windows'

# set -> worker counts. Below the set's physical cores, at them, at its
# processors where those differ, a few above, and the pool's automatic count
# for the filters that give the set (5 of 6, 11 of 12, 13 of 14, 18 of 20).
FULL = {
    'free': [5, 8, 11, 12, 13, 14, 16, 18, 20],
    'p': [4, 5, 6, 7, 8],
    'p+smt': [5, 6, 8, 10, 11, 12, 14],
    'p+e': [10, 12, 13, 14, 16, 18],
}
CROSS_CHECK = [('p+e', 13, 'group')]
PILOT = {'free': [13, 20], 'p': [5, 8]}
SHAPE = {'free': [13, 18, 20], 'p': [5, 6], 'p+smt': [6, 11, 12], 'p+e': [13, 14]}
# Iterations that make one unit about 100 us on a P-core alone, by streams.
ITERS = {2: 60000, 3: 48000, 4: 36000}
LIGHT, HEAVY = 8, 64


def sh(cmd, **kw):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **kw).stdout


def build(out):
    exe = os.path.join(out, 'staffing.exe' if WINDOWS else 'staffing')
    cmd = ['ldc2', '-O2', '-release', '-I.', '-Ithreadpool/source', 'tools/perf/staffing.d', '-i',
           '-od=' + os.path.join(out, 'obj'), '-of=' + exe]
    if WINDOWS:
        cmd.insert(3, '-mscrtlib=libcmt')
    r = subprocess.run(cmd, cwd=ROOT)
    if r.returncode != 0:
        sys.exit('staffing_matrix: build failed')
    return exe


def conditions(out):
    lines = ['date ' + time.strftime('%Y-%m-%d %H:%M:%S %z'), 'platform ' + platform.platform(),
             'processor ' + platform.processor(), 'compiler ' + sh(['ldc2', '--version']).splitlines()[0]]
    if WINDOWS:
        lines.append('power scheme: ' + sh(['powercfg', '/getactivescheme']).strip())
        lines.append('battery status (2 = on AC): ' + sh(
            ['powershell', '-NoProfile', '-Command', '(Get-CimInstance Win32_Battery).BatteryStatus']).strip())
    with open(os.path.join(out, 'conditions.txt'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(lines) + '\n')
    print('\n'.join(lines), flush=True)


def start_power(out):
    """One line a second: epoch milliseconds, package milliwatts."""
    if not WINDOWS:
        return None
    script = ("Get-Counter -Counter '\\Energy Meter(rapl_package0_pkg)\\Power' -SampleInterval 1 -Continuous | "
              "ForEach-Object { '{0},{1}' -f [DateTimeOffset]::Now.ToUnixTimeMilliseconds(), "
              "[int]$_.CounterSamples[0].CookedValue }")
    f = open(os.path.join(out, 'power.csv'), 'w', encoding='utf-8')
    try:
        return subprocess.Popen(['powershell', '-NoProfile', '-Command', script], stdout=f,
                                stderr=subprocess.DEVNULL)
    except OSError:
        return None


def calib(exe, out, name, streams):
    text = sh([exe, 'calib', 'streams=%d' % streams, 'iters=%d' % ITERS[streams]], cwd=ROOT)
    with open(os.path.join(out, name), 'a', encoding='utf-8') as f:
        f.write(text)
    print(text, flush=True)
    for line in text.splitlines():
        if 'scen=onePrimary' in line:
            # unitUsP=p10/p50/p90/p99
            return float(line.split('unitUsP=')[1].split()[0].split('/')[1])
    sys.exit('staffing_matrix: no calibration')


def run(exe, results, args, tags):
    t0 = time.time()
    try:
        text = sh([exe] + args, cwd=ROOT, timeout=300)
    except subprocess.TimeoutExpired:
        text = 'TIMEOUT'
    t1 = time.time()
    line = next((l for l in text.splitlines() if l.startswith('RESULT ')), None)
    with open(results, 'a', encoding='utf-8') as f:
        if line:
            f.write('%s t0=%.3f t1=%.3f %s\n' % (tags, t0, t1, line[len('RESULT '):]))
        else:
            f.write('%s t0=%.3f t1=%.3f FAIL args=%s output=%r\n' % (tags, t0, t1, '_'.join(args), text[-400:]))
    return line


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--rounds', type=int, default=3)
    ap.add_argument('--seconds', type=float, default=10)
    ap.add_argument('--sat-seconds', type=float, default=3)
    ap.add_argument('--rest', type=float, default=3)
    ap.add_argument('--out', default=None)
    ap.add_argument('--cells', default='full', choices=['full', 'pilot', 'shape'])
    ap.add_argument('--streams', type=int, nargs='+', default=[3])
    ap.add_argument('--seed', type=int, default=20261122)
    a = ap.parse_args()

    out = a.out or os.path.join(ROOT, '.build', 'staffing', time.strftime('%Y%m%d-%H%M%S'))
    os.makedirs(out, exist_ok=True)
    exe = build(out)
    conditions(out)
    power = start_power(out)
    results = os.path.join(out, 'results.txt')
    try:
        table = {'full': FULL, 'pilot': PILOT, 'shape': SHAPE}[a.cells]
        cells = [(s, w, 'self') for s, ws in table.items() for w in ws]
        if a.cells == 'full':
            cells += CROSS_CHECK
        cool = {s: calib(exe, out, 'calib.txt', s) for s in a.streams}
        started = time.time()
        for rnd in range(a.rounds):
            order = [(c, s) for c in cells for s in a.streams]
            random.Random(a.seed + rnd).shuffle(order)
            for n, ((cset, workers, via), streams) in enumerate(order):
                common = ['via=' + via, 'streams=%d' % streams, 'iters=%d' % ITERS[streams],
                          'cool=%.1f' % cool[streams], 'cooltol=1.08', 'coolmax=60']
                modes = [('sat', ['sat', cset, str(workers), str(a.sat_seconds)])]
                if a.cells != 'shape':
                    modes.append(('light', ['tick', cset, str(workers), str(LIGHT), str(a.seconds)]))
                modes.append(('heavy', ['tick', cset, str(workers), str(HEAVY), str(a.seconds)]))
                random.Random(a.seed * 31 + rnd * 1009 + n).shuffle(modes)
                for load, args in modes:
                    tags = 'round=%d seq=%d load=%s' % (rnd, n, load)
                    line = run(exe, results, args + common, tags)
                    print('%5.0fs r%d %2d/%d %-6s %-5s %2d %-5s s%d %s' % (
                        time.time() - started, rnd, n + 1, len(order), cset, via, workers, load, streams,
                        'ok' if line else 'FAIL'), flush=True)
                    time.sleep(a.rest)
        for s in a.streams:
            calib(exe, out, 'calib_end.txt', s)
    finally:
        if power:
            power.terminate()
    print('results in ' + out, flush=True)


if __name__ == '__main__':
    main()

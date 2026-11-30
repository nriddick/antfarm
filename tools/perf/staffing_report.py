#!/usr/bin/env python3
"""Summarise a staffing matrix: read results.txt and power.csv from a
tools/perf/staffing_matrix.py output directory, print one table per set and
write summary.json beside them.

  python -B tools/perf/staffing_report.py DIR [--streams 3]

Each figure is the median of the rounds; the table gives the range over the
rounds for the burst's completion time.
"""
import argparse
import json
import os
import statistics
import sys

LOOK_BOUNDS = [5, 10, 25, 50, 100, 250, 500, 1000, 2000]  # microseconds; a tenth bucket holds the rest


def parse(path):
    runs, fails = [], 0
    with open(path, encoding='utf-8') as f:
        for line in f:
            if ' FAIL ' in line:
                fails += 1
                continue
            d = dict(kv.split('=', 1) for kv in line.split() if '=' in kv)
            if 'mode' in d:
                runs.append(d)
    return runs, fails


def power_rows(path):
    rows = []
    if os.path.exists(path):
        with open(path, encoding='utf-8-sig', errors='replace') as f:
            for line in f:
                p = line.strip().replace('\x00', '').split(',')
                if len(p) == 2 and p[0].isdigit():
                    try:
                        rows.append((int(p[0]) / 1000.0, int(p[1]) / 1000.0))
                    except ValueError:
                        pass
    return rows


def watts(rows, d):
    """Mean package power over the measured part of a run: each sample covers the second before it."""
    end = float(d['t1']) - 0.2
    start = end - float(d['seconds'])
    v = [w for t, w in rows if start + 1.0 <= t <= end + 0.3]
    return sum(v) / len(v) if v else None


def derive(d, rows):
    o = {'round': int(d['round']), 'quietUs': float(d['quietUs']), 'cooled': float(d['cooled']),
         'timer100ns': int(d['timer100ns']), 'cpuCores': float(d['cpuCores']), 'watts': watts(rows, d)}
    units = [int(d['unitsP']), int(d['unitsS']), int(d['unitsE'])]
    total = sum(units) or 1
    o['shareP'], o['shareS'], o['shareE'] = (100.0 * u / total for u in units)
    for k in 'PSE':
        v = d['unitUs' + k]
        o['unitUs' + k] = None if v == '-' else float(v.split('/')[1])
    o['workerUnitsMin'], o['workerUnitsMax'] = int(d['workerUnitsMin']), int(d['workerUnitsMax'])
    if d['mode'] == 'sat':
        o['unitsPerSec'] = float(d['unitsPerSec'])
        return o
    span = [float(x) for x in d['spanUs'].split('/')]
    o['spanP50'], o['spanP90'], o['spanP99'], o['spanP999'], o['spanMax'] = span
    pub = [float(x) for x in d['pubLateUs'].split('/')]
    o['pubLateP99'], o['pubLateMax'] = pub[1], pub[2]
    look = [int(x) for x in d['look'].split(',')]
    missed = int(d['missedBursts'])
    n = sum(look) + missed or 1
    o['looks'] = n
    o['late100'] = 100.0 * (sum(look[5:]) + missed) / n   # first look more than 100 us after publication
    o['late1ms'] = 100.0 * (sum(look[8:]) + missed) / n
    o['worstLookUs'] = int(d['worstLookUs'])
    expected = int(d['expected']) or 1
    o['parkedLate'] = 100.0 * int(d['parkedLate']) / expected      # the pool's own record
    o['missedWindows'] = 100.0 * int(d['missed']) / expected
    o['overLead'], o['overPeriod'], o['skipped'] = int(d['overLead']), int(d['overPeriod']), int(d['skipped'])
    o['ticks'] = int(d['ticks'])
    pub_on = [int(d['pubOnP']), int(d['pubOnS']), int(d['pubOnE'])]
    o['pubOnE'] = 100.0 * pub_on[2] / (sum(pub_on) or 1)
    return o


def med(values):
    v = [x for x in values if x is not None]
    return statistics.median(v) if v else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('dir')
    ap.add_argument('--streams', type=int, default=None)
    a = ap.parse_args()
    runs, fails = parse(os.path.join(a.dir, 'results.txt'))
    rows = power_rows(os.path.join(a.dir, 'power.csv'))
    cells = {}
    for d in runs:
        if a.streams is not None and int(d['streams']) != a.streams:
            continue
        key = (int(d['streams']), d['set'], d['via'], int(d['workers']), d['load'])
        cells.setdefault(key, []).append(derive(d, rows))

    summary = []
    for (streams, cset, via, workers, load), rs in sorted(cells.items()):
        row = {'streams': streams, 'set': cset, 'via': via, 'workers': workers, 'load': load, 'rounds': len(rs)}
        for k in rs[0]:
            if k == 'round':
                continue
            row[k] = med([r.get(k) for r in rs])
        for k in ('spanP50', 'spanP99', 'unitsPerSec', 'late100', 'watts'):
            v = [r[k] for r in rs if r.get(k) is not None]
            if v:
                row[k + 'Min'], row[k + 'Max'] = min(v), max(v)
        for k in ('overLead', 'overPeriod', 'skipped'):
            if k in rs[0]:
                row[k + 'Sum'] = sum(r[k] for r in rs)
        summary.append(row)
    with open(os.path.join(a.dir, 'summary.json'), 'w', encoding='utf-8') as f:
        json.dump(summary, f, indent=1)

    by = {(r['streams'], r['set'], r['via'], r['workers'], r['load']): r for r in summary}
    print('%d runs, %d failed, %d power samples' % (len(runs), fails, len(rows)))

    def f(v, fmt='%.0f'):
        return '-' if v is None else fmt % v

    for streams in sorted({r['streams'] for r in summary}):
        for cset, via in sorted({(r['set'], r['via']) for r in summary if r['streams'] == streams}):
            print('\nstreams=%d set=%s via=%s' % (streams, cset, via))
            print('  W | heavy p50 (range)   p99 (range)    late>100us  >1ms  parkedLate | light p50  p99  late>100us'
                  ' | sat units/s (range)      P/S/E %    | W heavy  sat | cores heavy')
            for workers in sorted({r['workers'] for r in summary
                                   if (r['streams'], r['set'], r['via']) == (streams, cset, via)}):
                h = by.get((streams, cset, via, workers, 'heavy'), {})
                l = by.get((streams, cset, via, workers, 'light'), {})
                s = by.get((streams, cset, via, workers, 'sat'), {})
                print(' %2d | %5s (%4s-%4s) %5s (%4s-%4s)  %6s%% %5s%% %6s%%    | %5s %5s %6s%%     '
                      '| %7s (%6s-%6s) %3s/%3s/%3s | %4s %4s | %5s' % (
                          workers, f(h.get('spanP50')), f(h.get('spanP50Min')), f(h.get('spanP50Max')),
                          f(h.get('spanP99')), f(h.get('spanP99Min')), f(h.get('spanP99Max')),
                          f(h.get('late100'), '%.2f'), f(h.get('late1ms'), '%.2f'), f(h.get('parkedLate'), '%.2f'),
                          f(l.get('spanP50')), f(l.get('spanP99')), f(l.get('late100'), '%.2f'),
                          f(s.get('unitsPerSec')), f(s.get('unitsPerSecMin')), f(s.get('unitsPerSecMax')),
                          f(s.get('shareP')), f(s.get('shareS')), f(s.get('shareE')),
                          f(h.get('watts')), f(s.get('watts')), f(h.get('cpuCores'), '%.1f')))
    return 0


if __name__ == '__main__':
    sys.exit(main())

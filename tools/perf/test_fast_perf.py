#!/usr/bin/env python3
"""Unit tests for fast_perf.py and new _perf_common parsers.

Run: python3 -B -m unittest tools/perf/test_fast_perf.py -v
"""
import contextlib
import io
import json
import pathlib
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
from _test_helpers import load_perf_module  # noqa: E402

common = load_perf_module("_perf_common")
fp = load_perf_module("fast_perf")


SLOT_RING_MPSC_OUT = """\
impl      mode     thr rings pol   cap/qs          N     sec      Mops    ns/op     stalls    foreign       p50      p90      p99       max
ring      mpsc       5     1 own     4096    2000000   0.125    16.000     62.5       1234          0
"""

SLOT_RING_LAT_OUT = """\
impl      mode     thr rings pol   cap/qs          N     sec      Mops    ns/op     stalls    foreign       p50      p90      p99       max
ring      latency    2     1 tgt     4096     200000   0.045         -        -          0          0      42.5     51.0     64.0     128.0
"""

PARALLEL_OUT = """\
workers,n,grain,cost,cost_class,embedded,rounds,ns_per_round,ring_words_per_round
8,100000,64,16,3,0,5,1250000.0,8192.0
"""

FORKJOIN_OUT = """\
fib n=35 result=9227465 workers=8 rounds=3 ms=14.250
reduce n=4000000 grain=1024 workers=8 rounds=3 ms=2.500 reduce_Mitems/s=1600.0
"""


class ParserTests(unittest.TestCase):
    def test_parse_slot_ring_throughput_and_latency(self):
        tp = common.parse_slot_ring(SLOT_RING_MPSC_OUT)
        self.assertEqual((tp["impl"], tp["mode"], tp["threads"]), ("ring", "mpsc", 5))
        self.assertEqual(tp["metric"], 16.0)
        self.assertEqual(tp["stalls"], 1234)
        lat = common.parse_slot_ring(SLOT_RING_LAT_OUT)
        self.assertEqual(lat["mode"], "latency")
        self.assertEqual((lat["p50_ns"], lat["p99_ns"], lat["metric"]), (42.5, 64.0, 42.5))
        with self.assertRaises(ValueError):
            common.parse_slot_ring("ring mpsc 5 1 own 4096 2000000 TIMEOUT\n")

    def test_parse_parallel_csv(self):
        d = common.parse_parallel(PARALLEL_OUT)
        self.assertEqual((d["workers"], d["n"], d["grain"], d["rounds"]), (8, 100000, 64, 5))
        self.assertAlmostEqual(d["ms_per_round"], 1.25)
        self.assertAlmostEqual(d["metric"], 1.25)
        self.assertAlmostEqual(d["Mitems_s"], 80.0)
        with self.assertRaises(ValueError):
            common.parse_parallel("workers,n,grain,cost\n")

    def test_parse_forkjoin_lines_and_kv(self):
        d = common.parse_forkjoin(FORKJOIN_OUT)
        self.assertAlmostEqual(d["fib_ms"], 14.25)
        self.assertAlmostEqual(d["reduce_ms"], 2.5)
        self.assertAlmostEqual(d["total_ms"], 16.75)
        self.assertEqual(d["workers"], 8)
        self.assertAlmostEqual(d["metric"], 14.25)
        kv = common.parse_forkjoin("fib_ms=9.5 reduce_ms=1.5\n")
        self.assertAlmostEqual(kv["metric"], 9.5)
        only_red = common.parse_forkjoin("reduce n=1000 ms=0.75\n")
        self.assertAlmostEqual(only_red["metric"], 0.75)
        with self.assertRaises(ValueError):
            common.parse_forkjoin("no timings here\n")


class CellGenerationTests(unittest.TestCase):
    def test_all_seven_pillars_generate_expected_cells(self):
        with tempfile.TemporaryDirectory() as tmp:
            cells = fp.cells_for(fp.PILLARS, bin_dir=pathlib.Path(tmp), cpus=16, is_windows=False)
        self.assertEqual(len(cells), 17)
        by_name = {c["name"]: c for c in cells}
        self.assertEqual(by_name["payload_peak"]["cmd"][3], "8")
        self.assertEqual(by_name["payload_peak"]["cmd"][7], "4")
        self.assertEqual(by_name["payload_default"]["cmd"][3], "4")
        self.assertEqual(by_name["dual_default"]["cmd"][2], "6")
        self.assertNotIn("--no-pin", by_name["tail_idle"]["cmd"])
        self.assertIn("--single-mid", by_name["tail_mid"]["cmd"])
        self.assertEqual(by_name["actor_actor"]["cmd"][4], "6")
        self.assertEqual(by_name["actor_actor"]["cmd"][7], "crt")
        self.assertEqual(by_name["actor_actor"]["cmd"][8], "0,1,2,3,4,5,6")
        self.assertEqual(by_name["forkjoin"]["cmd"][8], "8")
        self.assertIn("--workers=8", by_name["parallel"]["cmd"])
        self.assertEqual(by_name["ring_mpsc"]["cmd"][6], "4")
        self.assertEqual(by_name["ring_dual"]["cmd"][6], "4")
        self.assertEqual(by_name["fiber_mt"]["cmd"][1:], ["50000", "private", "8"])
        self.assertEqual(by_name["scaling_create"]["cmd"][1:], ["create", "16384"])
        self.assertEqual(by_name["scaling_lifecycle"]["cmd"][1:], ["lifecycle", "16384", "32"])

    def test_low_cpu_clamping_and_no_pin(self):
        with tempfile.TemporaryDirectory() as tmp:
            cells = fp.cells_for(("payload", "tail", "actors", "ring", "fibers"),
                                 bin_dir=pathlib.Path(tmp), cpus=2, is_windows=False)
            by = {c["name"]: c for c in cells}
            self.assertIn("--no-pin", by["tail_idle"]["cmd"])
            self.assertIn("--no-pin", by["tail_mid"]["cmd"])
            self.assertEqual(by["actor_actor"]["cmd"][4], "1")
            self.assertEqual(by["ring_mpsc"]["cmd"][6], "1")
            self.assertEqual(by["ring_dual"]["cmd"][6], "2")
            self.assertEqual(by["fiber_mt"]["cmd"][-1], "2")

            unpinned = fp.cells_for(("tail", "actors", "ring"),
                                    bin_dir=pathlib.Path(tmp), cpus=12, no_pin=True, is_windows=False)
            uby = {c["name"]: c for c in unpinned}
            self.assertIn("--no-pin", uby["tail_idle"]["cmd"])
            self.assertEqual(uby["actor_wave"]["cmd"][8], "-")
            self.assertIn("--no-pin", uby["ring_mpsc"]["cmd"])
            self.assertIn("--no-pin", uby["ring_dual"]["cmd"])

    def test_allocator_auto_picks_mimalloc_when_binary_present(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "actor_churn_mimalloc").write_bytes(b"fake")
            cells = fp.cells_for(("actors",), bin_dir=root, cpus=8, allocator="auto", is_windows=False)
            self.assertEqual(cells[0]["binary"], "actor_churn_mimalloc")
            self.assertEqual(cells[0]["cmd"][7], "mimalloc")
            crt_cells = fp.cells_for(("actors",), bin_dir=root, cpus=8, allocator="crt", is_windows=False)
            self.assertEqual(crt_cells[0]["binary"], "actor_churn")
            self.assertEqual(crt_cells[0]["cmd"][7], "crt")

    def test_build_command_uses_isolated_od(self):
        cmd = fp.build_command("slot_ring", pathlib.Path("/tmp/bins"), "ldc2", is_windows=False)
        self.assertEqual(cmd[:4], ["ldc2", "-O2", "-release", "-i"])
        self.assertIn(f"-od={pathlib.Path('/tmp/bins/.obj-slot_ring')}", cmd)
        self.assertIn(f"-of={pathlib.Path('/tmp/bins/slot_ring')}", cmd)


class CompareAndFailureTests(unittest.TestCase):
    def test_compare_delta_table_and_json_roundtrip(self):
        with tempfile.TemporaryDirectory() as tmp:
            base_path = pathlib.Path(tmp) / "base.json"
            out_path = pathlib.Path(tmp) / "cur.json"
            base_path.write_text(json.dumps({
                "cells": [
                    {"name": "ring_mpsc", "status": "ok", "metric": 10.0},
                    {"name": "ring_dual", "status": "ok", "metric": 20.0},
                ]
            }))

            def fake_runner(cmd, **kw):
                return (SLOT_RING_MPSC_OUT, "", 0)

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = fp.main(["--pillars", "ring", "--compare", str(base_path),
                              "--out", str(out_path)], runner=fake_runner)
            self.assertEqual(rc, 0)
            text = buf.getvalue()
            self.assertIn("Delta", text)
            self.assertIn("+60.0%", text)
            self.assertIn("-20.0%", text)
            self.assertIn("2/2 cells ok", text)
            saved = json.loads(out_path.read_text())
            self.assertEqual(len(saved["cells"]), 2)
            self.assertEqual(saved["cells"][0]["metric"], 16.0)

    def test_failures_reported_and_exit_nonzero(self):
        def failing_runner(cmd, **kw):
            if "--mode" in cmd and "mpsc" in cmd:
                return ("bad output", "", 0)
            return ("", "boom", 1)

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = fp.main(["--pillars", "ring"], runner=failing_runner)
        self.assertEqual(rc, 1)
        text = buf.getvalue()
        self.assertIn("FAIL (parse:", text)
        self.assertIn("FAIL (rc=1)", text)
        self.assertIn("0/2 cells ok", text)

    def test_unknown_pillar_rejected(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            fp.main(["--pillars", "bogus"])


if __name__ == "__main__":
    unittest.main()

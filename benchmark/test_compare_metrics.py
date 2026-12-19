import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "compare_metrics", Path(__file__).resolve().parent / "compare-metrics.py"
)
compare_metrics = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(compare_metrics)

STORM = {
    "workers": 16,
    "seconds": 120,
    "agent_restarts": 0,
    "oom_killed": False,
    "canary_injected": 5,
    "canary_fired": 5,
    "memory_peak_mib": 210.5,
    "dropped_events": None,
}


def write_dir(base: Path, name: str, cpu: float, mem: float, storm: dict | None = None) -> Path:
    d = base / name
    d.mkdir()
    pod = "node-agent-abcde"
    rows = "".join(f"2026-01-01 00:0{i}:00+00:00,{pod},{{v}}\n" for i in range(5))
    (d / "cpu_metrics.csv").write_text("Time,Pod,Value\n" + rows.format(v=cpu))
    (d / "memory_metrics.csv").write_text("Time,Pod,Value\n" + rows.format(v=mem))
    if storm is not None:
        (d / "storm.json").write_text(json.dumps(storm))
    return d


def render(fn, *args) -> str:
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        fn(*args)
    return buf.getvalue()


class CompareMetricsStormTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.base = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def dirs(self, before_storm=None, after_storm=None, after_cpu=0.1):
        before = write_dir(self.base, "before", 0.1, 200.0, before_storm)
        after = write_dir(self.base, "after", after_cpu, 200.0, after_storm)
        return before, after

    def test_no_storm_json_keeps_failures(self):
        before, after = self.dirs(after_cpu=0.2)
        failures = compare_metrics.check_degradation(before, after, 10.0)
        self.assertEqual(len(failures), 2)
        self.assertTrue(failures[0].startswith("Avg CPU: +100.0%"))
        self.assertTrue(failures[1].startswith("Peak CPU (p95): +100.0%"))
        self.assertEqual(render(compare_metrics.print_storm_table_text, before, after), "")
        self.assertEqual(render(compare_metrics.print_storm_table_md, before, after), "")

    def test_storm_json_on_one_side_only_is_ignored(self):
        before, after = self.dirs(after_storm=dict(STORM, agent_restarts=3, canary_fired=0))
        self.assertEqual(compare_metrics.check_degradation(before, after, 10.0), [])
        self.assertEqual(render(compare_metrics.print_storm_table_text, before, after), "")
        self.assertEqual(render(compare_metrics.print_storm_table_md, before, after), "")

    def test_restart_regression_fails(self):
        before, after = self.dirs(STORM, dict(STORM, agent_restarts=1))
        failures = compare_metrics.check_degradation(before, after, 10.0)
        self.assertEqual(len(failures), 1)
        self.assertIn("restarts", failures[0])

    def test_canary_regression_fails(self):
        before, after = self.dirs(STORM, dict(STORM, canary_fired=4))
        failures = compare_metrics.check_degradation(before, after, 10.0)
        self.assertEqual(len(failures), 1)
        self.assertIn("canary", failures[0])

    def test_equal_passes(self):
        before, after = self.dirs(STORM, dict(STORM))
        self.assertEqual(compare_metrics.check_degradation(before, after, 10.0), [])

    def test_drops_and_memory_peak_are_report_only(self):
        before, after = self.dirs(
            dict(STORM, dropped_events=0),
            dict(STORM, dropped_events=5000, memory_peak_mib=900.0, oom_killed=True),
        )
        self.assertEqual(compare_metrics.check_degradation(before, after, 10.0), [])

    def test_null_drops_tolerated(self):
        before, after = self.dirs(STORM, dict(STORM, memory_peak_mib=None))
        self.assertEqual(compare_metrics.check_degradation(before, after, 10.0), [])
        text = render(compare_metrics.print_storm_table_text, before, after)
        self.assertIn("Process storm", text)
        self.assertIn("n/a", text)
        md = render(compare_metrics.print_storm_table_md, before, after)
        self.assertIn("Process storm", md)
        self.assertIn("| Dropped events | n/a | n/a |", md)
        self.assertIn("| Canary alerts | 5/5 | 5/5 |", md)


if __name__ == "__main__":
    unittest.main()

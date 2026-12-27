"""A completed video alone cannot prove an adapter or a particular edition."""
import importlib.util
from pathlib import Path
import unittest

path = Path(__file__).resolve().parents[1] / "review_windows_release.py"
spec = importlib.util.spec_from_file_location("review_windows_release", path)
review = importlib.util.module_from_spec(spec)
spec.loader.exec_module(review)


class ObserverTests(unittest.TestCase):
    def setUp(self):
        self.build = dict(stock=False, plan="same", case=4, observer="a" * 64,
                          baseline="b" * 64, inputs="c" * 64, selection="d" * 64,
                          app="e" * 64, code="f" * 64, bundle="0" * 64)
        self.nic = dict(stage="finished", samples=240, direct=4, other=0, synthetic=0,
                        external_loopback=0, errors=0, stock=False)
        self.events = [dict(event="init", release=True, inputs="c" * 64, selection="d" * 64), dict(event="catalog", episode=2),
                       dict(event="first", first_ms=3420, duration_ms=900350, height=720,
                            opens=1, label="源C-3", format="mp4", animation_route=True),
                       dict(event="complete", passed=True, picture_changed=True, stall_ms=0,
                            wall_ms=20100, progress_ms=20043, framework_errors=0,
                            unexpected_mirrors=0, saved_progress=True)]

    def observe(self, **replace):
        return review.assess(self.build, self.events, {**self.nic, **replace}, episode=2)

    def test_current_release_requires_motion_clock_and_exact_saved_checkpoint(self):
        self.events[0]["watch_version"] = 2
        end = self.events[-1]
        fields = dict(picture_samples=7, picture_changes=6, lit_sample_ms=3790,
                      max_tick_ms=203, max_frozen_ms=150, saved_s=15)
        end.update(fields)
        result = self.observe()
        self.assertTrue(result["clean"])
        for key, bad in (
            ("picture_samples", 2), ("picture_changes", 1), ("picture_changes", 7),
            ("lit_sample_ms", None), ("lit_sample_ms", 1), ("saved_s", 0), ("saved_s", True),
            ("max_tick_ms", 1900), ("max_frozen_ms", 2050), ("wall_ms", 40100),
        ):
            with self.subTest(key=key, value=bad):
                actual = end[key]
                end[key] = bad
                self.assertFalse(self.observe()["clean"])
                end[key] = actual
        self.events[0]["watch_version"] = 3
        self.assertFalse(self.observe()["clean"])
        self.events[0].pop("watch_version")
        end.pop("max_tick_ms")
        self.assertFalse(self.observe()["clean"])
        self.assertEqual(result["saved_s"], 15)

    def test_network_evidence_is_separate_from_playback(self):
        self.assertTrue(self.observe()["bound_pass"])
        for side in [dict(stock=True), dict(stage="observing"), dict(other=1),
                     dict(synthetic=1), dict(external_loopback=1), dict(direct=0),
                     dict(errors=1), dict(samples=0)]:
            with self.subTest(side=side):
                row = self.observe(**side)
                self.assertTrue(row["played"])
                self.assertFalse(row["bound_pass"])

    def test_old_binary_or_changed_plan_cannot_certify_a_bound_run(self):
        for field in ("selection", "inputs", "baseline", "bundle", "app", "code"):
            with self.subTest(field=field):
                old = self.build.pop(field)
                self.assertFalse(self.observe()["bound_pass"])
                self.build[field] = old
        for field in ("inputs", "selection"):
            with self.subTest(field=field):
                old = self.events[0][field]
                self.events[0][field] = "1" * 64
                self.assertFalse(self.observe()["bound_pass"])
                self.events[0][field] = old

    def test_stock_synthetic_peer_is_not_a_direct_comparison(self):
        self.build["stock"] = True
        row = self.observe(stock=True, direct=0, other=12, synthetic=6)
        self.assertTrue(row["observed"])
        self.assertFalse(row["bound_pass"])
        self.assertFalse(row["only_physical"])

    def test_missing_sample_cannot_be_promoted_to_success(self):
        self.events.pop()
        self.assertFalse(self.observe()["played"])
        self.events.append(dict(event="failed", stage="decode"))
        self.assertFalse(self.observe()["played"])

    def test_different_episode_or_failed_open_is_not_a_clean_run(self):
        self.events[1]["episode"] = 1
        self.assertFalse(self.observe()["played"])
        self.events[1]["episode"] = 2
        self.events[2]["opens"] = 2
        self.assertTrue(self.observe()["played"])
        self.assertFalse(self.observe()["clean"])
        self.events[2]["opens"] = 1
        self.events[3]["stall_ms"] = 1200
        self.assertFalse(self.observe()["clean"])

    def test_no_address_or_arbitrary_labels_in_summary(self):
        self.events[2]["label"] = "not-public"
        self.assertIsNone(self.observe()["label"])

    def test_mismatched_or_unidentified_editions_cannot_be_paired(self):
        a = self.observe()
        self.build["stock"] = True
        self.events[0]["inputs"] = self.build["inputs"] = "9" * 64
        b = self.observe(stock=True, direct=0, other=7)
        self.assertTrue(review.same_metadata(a, b))
        for change in [dict(height=1080), dict(duration_ms=905000), dict(label=None),
                       dict(plan="other"), dict(case=1), dict(stock=False), dict(observed=False),
                       dict(observer="b" * 64), dict(baseline="3" * 64),
                       dict(selection="4" * 64), dict(inputs=a["inputs"]), dict(episode=1), dict(clean=False)]:
            self.assertFalse(review.same_metadata(a, {**b, **change}))

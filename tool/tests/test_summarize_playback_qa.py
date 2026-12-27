"""The evidence report must retain failed attempts and reject incomplete runs."""
import importlib.util
import unittest
from pathlib import Path

path = Path(__file__).resolve().parents[1] / "summarize_playback_qa.py"
spec = importlib.util.spec_from_file_location("report", path)
report = importlib.util.module_from_spec(spec)
spec.loader.exec_module(report)


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.case = dict(case=1, subject="bangumi:231261", episode=1, source="combined")
        self.plan = dict(label="example", rows=[self.case], flags="")
        self.nic = dict(stage="finished", direct=7, other=0, errors=0)
        self.events = [
            dict(inventory="quick", animation=True, enabled_mirrors=["源A-3", "sensitive"]),
            dict(event="line_open_requested", route_label="源A-3"),
            dict(event="first_frame", elapsed=726, route_label="源A-3"),
            dict(watch="final", watch_episode=1, wall_ms=64020, complete=True, route_label="源A-3"),
            dict(finished=True, passed=True, unexpected_mirrors=0),
        ]

    def summary(self):
        return report.summarize(self.plan, {1: self.events}, self.nic)["cases"][0]

    def test_only_the_initial_playback_is_counted(self):
        self.events.insert(3, dict(event="first_frame", route_label="源B", elapsed=19))
        row = self.summary()
        self.assertEqual((row["first_ms"], row["label"]), (726, "源A-3"))
        self.assertTrue(row["automatic"])
        self.assertTrue(row["passed"])
        self.assertNotIn("sensitive", str(row))

    def test_offered_and_opens_do_not_count_as_decoded(self):
        self.events.pop(2)
        self.assertIsNone(self.summary()["label"])
        self.assertFalse(self.summary()["passed"])
        self.events.clear()
        self.assertFalse(self.summary()["attempted"])

    def test_failed_attempts_and_manual_edition_stay_out_of_auto_passes(self):
        self.plan["flags"] = "--dart-define=ZELUNA_LIVE_MATCH_MS=6423921"
        self.assertFalse(self.summary()["automatic"])
        self.events[-1]["passed"] = False
        self.assertFalse(self.summary()["passed"])

    def test_incomplete_nic_observation_or_lost_scope_is_not_a_pass(self):
        for field, value in (("other", 1), ("stage", "sample"), ("errors", 1), ("direct", 0)):
            with self.subTest(field=field):
                before = self.nic[field]
                self.nic[field] = value
                self.assertFalse(self.summary()["passed"])
                self.nic[field] = before
        self.events[-1]["unexpected_mirrors"] = 1
        self.assertFalse(self.summary()["passed"])

    def test_default_network_and_external_proxies_are_not_bound_evidence(self):
        for k in ("stock", "external_loopback"):
            self.nic[k] = 1
            self.assertFalse(self.summary()["passed"])
            self.nic.pop(k)

    def test_wrong_episode_and_reported_errors_stay_visible(self):
        self.events[3]["watch_episode"] = 2
        self.assertFalse(self.summary()["passed"])
        self.events[3]["watch_episode"] = 1
        self.events[-1]["native_errors"] = 1
        self.assertFalse(self.summary()["passed"])

    def test_inventory_probe_attempts_and_played_route_are_distinct(self):
        self.events[0].update(family_rows=14, mirror_count=3, family_status=["search_timeout", "sensitive"])
        self.events[1:1] = [
            dict(checked_mirror=True, checked_label="源A-2", probe_passed=False, problem_kind="http_404"),
            dict(checked_mirror=True, checked_label="源A-2", probe_passed=True),
            dict(checked_mirror=True, checked_label="private", probe_passed=False, problem_kind="sensitive"),
            dict(checked_mirror=False, checked_label="源B", probe_passed=True),
        ]
        row = self.summary()
        self.assertEqual((row["family_rows"], row["mirrors"], row["label"]), (14, 3, "源A-3"))
        self.assertEqual(row["checked_ok"], ["源A-2"])
        self.assertEqual(row["checked_failed"], ["源A-2"])
        self.assertEqual(row["family_status"], ["search_timeout"])
        self.assertEqual(row["probe_errors"], {"http_404": 1})
        self.assertNotIn("sensitive", str(row))
        self.assertNotIn("private", str(row))

    def test_probe_targets_follow_warmup_not_the_episode_on_screen(self):
        for shown, target, label, request in [
            (1, 2, "源A", 8), (1, None, "源C", 9), (2, 1, "源B", 8),
            (2, 1, "源B", 8), (2, 1, "源B", 11), (1, True, "源D", 3),
        ]:
            self.events.append(dict(episode=shown, checked_mirror=True, checked_label=label,
                                    probe_target=target, probe_request=request,
                                    probe_passed=False, problem_kind="http_404"))
        row = self.summary()
        self.assertEqual(row["checked_failed"], ["源B"])
        self.assertEqual(row["probe_errors"], {"http_404": 3})
        self.assertEqual((row["probe_attempts"], row["probe_requests"]), (3, 2))
        self.assertEqual(row["unscoped_probes"], 2)

    def test_legacy_probes_are_explicitly_unscoped_and_never_identify_requests_by_label(self):
        self.events.append(dict(checked_mirror=True, checked_label="源D", probe_passed=True))
        row = self.summary()
        self.assertEqual(row["checked_ok"], ["源D"])
        self.assertIsNone(row["probe_requests"])
        self.assertEqual(row["unscoped_probes"], 1)

    def test_a_sampled_stall_cannot_pass_as_clean_even_when_a_run_finishes(self):
        self.events[-1].update(sampled_stalls=1)
        self.assertFalse(self.summary()["passed"])

    def test_missing_label_or_timing_does_not_invent_a_fallback_cause(self):
        self.events[2].pop("route_label")
        self.events.insert(0, dict(event="line_lookup_completed", elapsed=300))
        self.events[2]["elapsed"] = 400
        row = self.summary()
        self.assertEqual((row["lookup_ms"], row["open_ms"]), (300, 326))
        self.assertIsNone(row["label"])
        self.assertIsNone(row["family_rows"])
        self.assertEqual(row["family_status"], [])
        self.assertIsNone(row["longest_gap_ms"])

    def test_evidence_failure_cannot_pass_even_after_a_valid_first_frame(self):
        self.events += [dict(frame_write_failed=True, failure_file="secret")]
        row = self.summary()
        self.assertFalse(row["passed"])
        self.assertTrue(row["capture_failed"])
        self.assertNotIn("secret", str(row))

    def test_seek_result_must_include_a_progressing_frame_for_every_jump(self):
        self.plan["flags"] = "--dart-define=ZELUNA_LIVE_WATCH=scenes"
        self.events.pop(3)
        self.events.insert(3, dict(scene_samples=5, same_open=True))
        self.assertFalse(self.summary()["passed"])
        self.events.append(dict(visit=1, serial=1, picture_changed=True, video_height=1080, duration_s=6500))
        for i in (2, 17, 46, 79):
            self.events.append(dict(seek_percent=i, seek_ms=500+i, landing_error_ms=-13))
            self.events.append(dict(resumed_visit=1, serial=1, picture_changed=True, progress_ms=7520))
        row = self.summary()
        self.assertTrue(row["passed"])
        self.assertEqual((row["height"], row["duration_ms"]), (1080, 6500000))
        self.assertEqual(row["seek_ms"], [502, 517, 546, 579])
        self.assertEqual(row["landing_error_ms"], [-13]*4)
        self.events[-1]["picture_changed"] = False
        self.assertFalse(self.summary()["passed"])

    def test_sensitive_strings_do_not_pass_via_metrics_or_flags(self):
        self.events[3].update(duration_ms=True, clock_gaps=-1, video_height="secret")
        self.events[4].update(stage="secret")
        self.events.append(dict(failure_file="secret", failure_line="secret", error_kind="secret"))
        row = self.summary()
        self.assertIsNone(row["duration_ms"])
        self.assertIsNone(row["clock_gaps"])
        self.assertFalse(row["passed"])
        self.assertNotIn("secret", str(row))


if __name__ == "__main__":
    unittest.main()

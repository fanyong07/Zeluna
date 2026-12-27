"""Extract only public QA metrics from named, anonymous Windows runs."""
import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import re

LABEL = re.compile(r"源[A-Za-z](?:-\d{1,3})?")
RUN = re.compile(r"[A-Za-z0-9][-A-Za-z0-9_]{0,64}")


FAMILY_STATUS = {
    "search_timeout", "search_miss", "search_error", "search_hit_no_match", "matched_no_episode",
    "route_unavailable", "unsupported_content_type", "circuit_suppressed", "matched", "not_queried",
    "server_verified", "client_probe_required", "searching", "source_disabled",
}
PROBE_PROBLEM = re.compile(
    r"short_clip|invalid_media|manifest_invalid|hls_segment_failed|dash_segment_failed|http_[0-9]{3}|"
    r"timeout|tls|policy|connection|probe_failed|incomplete_episode"
)


def first_time(items, event):
    return next((number(v, "elapsed") for v in items if v.get("event") == event), None)


def valid_labels(labels):
    return sorted({s for s in labels if isinstance(s, str) and LABEL.fullmatch(s)})


def inspect_family(inv, items, episode):
    # Public names need not be unique. Do not equate catalogue rows, mirror
    # labels, repeated probe attempts or decoded frames with one another.
    checks = [v for v in items if v.get("checked_mirror") is True]
    # A probe can belong to the next episode while the original is playing.
    # Older traces have no target. Keep their labels, but disclose the gap.
    unscoped = sum(not number(v, "probe_target") for v in checks)
    probes = [v for v in checks if "probe_target" not in v or number(v, "probe_target") == episode]
    requests = {number(v, "probe_request") for v in probes}
    statuses = {s for v in inv for s in v.get("family_status", [])
                if isinstance(s, str) and s in FAMILY_STATUS}
    errors = Counter(v["problem_kind"] for v in probes if v.get("probe_passed") is False
                     and isinstance(v.get("problem_kind"), str) and PROBE_PROBLEM.fullmatch(v["problem_kind"]))
    return dict(
        family_rows=max((n for v in inv if (n := number(v, "family_rows")) is not None), default=None),
        family_status=sorted(statuses),
        checked_ok=valid_labels(v.get("checked_label") for v in probes if v.get("probe_passed") is True),
        checked_failed=valid_labels(v.get("checked_label") for v in probes if v.get("probe_passed") is False),
        probe_errors=dict(sorted(errors.items())),
        probe_attempts=len(probes),
        probe_requests=len(requests) if all(requests) else None,
        unscoped_probes=unscoped,
    )


def scene_metrics(items, ep):
    visits = [v for v in items if "visit" in v]
    returns = [v for v in items if "resumed_visit" in v]
    seeks = [v for v in items if "seek_percent" in v]
    initial = visits[0] if visits else {}
    percents = [number(v, "seek_percent") for v in seeks]
    complete = (
        any(v.get("scene_samples") == 5 and v.get("same_open") is True for v in items)
        and len(visits) == 1 and len(returns) == 4 and percents in ([2, 17, 46, 79], [9, 17, 46, 79])
        and all(number(v, "seek_ms") is not None for v in seeks)
        and all(v.get("picture_changed") is True and v.get("episode", ep) == ep for v in visits + returns)
        and all((number(v, "progress_ms") or 0) > 0 and number(v, "serial") is not None for v in returns)
        and len({v["serial"] for v in returns}) == 1
    )
    seconds = number(initial, "duration_s")
    return complete, dict(
        height=number(initial, "video_height"), duration_ms=seconds * 1000 if seconds else None,
        seek_percent=percents, seek_ms=[number(v, "seek_ms") for v in seeks],
        landing_error_ms=[v["landing_error_ms"] if type(v.get("landing_error_ms")) is int else None for v in seeks],
        scene_samples=len(visits) + len(returns),
    )


def number(row, key):
    value = row.get(key)
    return value if type(value) is int and value >= 0 else None


def summarize(plan, events, nic):
    """Keep the plan denominator, first start and final verdict independent."""
    bound = (not nic.get("stock") and not nic.get("external_loopback")
             and nic.get("stage") == "finished" and (number(nic, "direct") or 0) > 0
             and number(nic, "other") == 0 and number(nic, "errors") == 0)
    flags = plan["flags"]
    auto = not any(flag in flags for flag in ("MATCH_MS=", "SWITCH_ROUTE=", "ROUTE_TEST=", "CHANGE_ROUTE=true", "MANUAL_ONLY=true"))
    cases = []
    for entry in plan["rows"]:
        key = entry["case"]
        subject, source, ep = entry["subject"], entry["source"], entry["episode"]
        if not (type(key) is int and type(ep) is int and ep > 0
                and source in ("combined", "server", "1", "2")
                and re.fullmatch(r"(bangumi|tmdb:tv|tmdb:movie):\d+", subject)):
            raise ValueError("Invalid public case")
        items = events.get(key, [])
        first = next((v for v in items if v.get("event") == "first_frame"), {})
        watches = [v for v in items if v.get("watch") == "final"]
        sample = watches[0] if watches else {}
        states = [v for v in items if v.get("finished") is True]
        final = states[0] if len(states) == 1 else {}
        capture_failed = any(v.get("frame_write_failed") is True or v.get("failure_file") == "review_frame_writer"
                             for v in items)
        verdict = (bound and not capture_failed and not any("error_kind" in v for v in items)
                   and final.get("passed") is True and number(first, "elapsed") is not None
                   and first.get("episode", ep) == ep and final.get("unexpected_mirrors") == 0
                   and not any(final.get(k) for k in ("auto_switches", "native_errors", "runtime_failures", "sampled_stalls")))
        scenes = {}
        if "LIVE_WATCH=scenes" in flags:
            complete, scenes = scene_metrics(items, ep)
            verdict &= complete
        else:
            verdict &= sample.get("complete") is True and sample.get("watch_episode") == ep
        inv = [v for v in items if "inventory" in v and v.get("target", ep) == ep]
        offered = valid_labels(label for v in inv for label in v.get("enabled_mirrors", []))
        start, frame = first_time(items, "line_open_requested"), number(first, "elapsed")
        open_ms = frame - start if frame is not None and start is not None and frame >= start else None
        label = first.get("route_label")
        row = dict(case=key, subject=subject, episode=ep, source=source, attempted=bool(items),
                   automatic=auto, passed=bool(verdict), first_ms=frame, open_ms=open_ms,
                   lookup_ms=first_time(items, "line_lookup_completed"), capture_failed=capture_failed,
                   duration_mismatch=any(v.get("duration_mismatch") is True for v in items),
                   label=label if isinstance(label, str) and LABEL.fullmatch(label) else None,
                   animation=next((v["animation"] for v in inv if type(v.get("animation")) is bool), None),
                   offered=offered, mirrors=max((number(v, "mirror_count") or 0 for v in inv), default=0))
        for k in ("height", "wall_ms", "stall_ms", "clock_gaps", "duration_ms", "verified_breaks",
                  "longest_gap_ms", "segment_retries", "segment_recoveries", "reopens", "resumed_ranges",
                  "output_drops", "decode_drops", "media_kib", "avsync_max_ms"):
            row[k] = number(sample, k)
        row.update(inspect_family(inv, items, ep))
        row.update(scenes)
        cases.append(row)
    keys = {c["case"] for c in cases}
    if len(keys) != len(cases) or not set(events) <= keys:
        raise ValueError("Unexpected case or duplicate plan")
    return dict(physical=bound, direct=number(nic, "direct"), other=number(nic, "other"),
                min_free_mib=number(nic, "min_free_mib"), peak_player_mib=number(nic, "peak_player_mib"),
                peak_sample_gap_ms=number(nic, "peak_sample_gap_ms"),
                planned=len(cases), started=sum(c["first_ms"] is not None for c in cases),
                passed=sum(c["passed"] for c in cases), cases=cases)


def read_run(root, name):
    if not RUN.fullmatch(name):
        raise ValueError("Use a run name, not a path")
    plan = json.loads((root / (name + "-plan.json")).read_text("utf-8-sig"))
    if plan["label"] != name:
        raise ValueError("Wrong plan")
    events = defaultdict(list)
    with (root / (name + ".log")).open(encoding="utf-8-sig", errors="replace") as f:
        for line in f:
            if line.startswith("LIVE_SWITCH {"):
                row = json.loads(line.split(" ", 1)[1])
                events[row["case"]].append(row)
    nic = {}
    path = root / (name + "-nic.log")
    if path.exists():
        for line in path.read_text("utf-8-sig").splitlines():
            if line.startswith("{"):
                nic = json.loads(line)
    return summarize(plan, events, nic)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runs", nargs="+")
    parser.add_argument("--root", type=Path, default=Path("output/zeluna-lab"))
    args = parser.parse_args()
    print(json.dumps({n: read_run(args.root, n) for n in args.runs}, ensure_ascii=False, indent=2))

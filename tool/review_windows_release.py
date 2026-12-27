"""Recheck release evidence. A normal control never qualifies as a bound test."""
import argparse
import hashlib
import json
from pathlib import Path
import re


def positive(value):
    return type(value) is int and value > 0


def assess(build, events, nic, *, episode):
    by = {row.get("event"): row for row in events}
    first = by.get("first", {})
    end = by.get("complete", {})
    observed = (
        nic.get("stage") == "finished" and type(build.get("stock")) is bool
        and nic.get("stock") is build["stock"] and nic.get("errors") == 0
        and positive(nic.get("samples"))
        and all(type(nic.get(k)) is int and nic[k] >= 0 for k in ("direct", "other", "synthetic", "external_loopback"))
        and nic["other"] >= nic["synthetic"] and nic["direct"] + nic["other"] > 0
    )
    physical = observed and nic["direct"] > 0 and not (nic["other"] or nic["external_loopback"])
    played = (
        [e.get("event") for e in events] == ["init", "catalog", "first", "complete"]
        and by["init"].get("release") is True and by["catalog"].get("episode") == episode
        and positive(first.get("first_ms")) and positive(first.get("height"))
        and end.get("passed") is True and end.get("picture_changed") is True
        and positive(end.get("progress_ms")) and end["progress_ms"] >= 20000
        and end.get("framework_errors") == 0
        and end.get("unexpected_mirrors") == 0
    )
    verified = all(
        re.fullmatch(r"[0-9a-f]{64}", str(build.get(k)))
        for k in ("inputs", "selection", "observer", "baseline", "bundle", "app", "code")
    ) and all(build[k] == by.get("init", {}).get(k) for k in ("inputs", "selection"))
    clean = played and first.get("opens") == 1 and end.get("stall_ms") == 0 and end.get("saved_progress") is True
    metrics = {k: end.get(k) for k in ("saved_s", "lit_sample_ms", "picture_samples",
                                       "picture_changes", "max_tick_ms", "max_frozen_ms")}
    # Earlier receipts only established that two frames differed. Do not
    # downgrade a newer partial record to that weaker proof.
    watch = by.get("init", {}).get("watch_version")
    if watch is not None or any(k in end for k in metrics):
        clean = (
            clean and type(watch) is int and watch == 2
            and all(type(v) is int and v >= 0 for v in metrics.values())
            and positive(end.get("wall_ms"))
            and abs(end["wall_ms"] - end["progress_ms"]) <= 1500
            and 0 < metrics["saved_s"]
            and metrics["lit_sample_ms"] >= first["first_ms"]
            and metrics["picture_samples"] >= 6
            and 2 <= metrics["picture_changes"] < metrics["picture_samples"]
            and 0 < metrics["max_tick_ms"] <= 1500
            and metrics["max_frozen_ms"] <= 1500
        )
    name = first.get("label", "")
    fmt = first.get("format")
    label = name if first.get("animation_route") is True and isinstance(name, str) and re.fullmatch(r"源[A-D](?:-\d{1,3})?", name) else None
    return {
        **{k: build.get(k) for k in ("plan", "case", "observer", "stock", "baseline", "inputs", "selection")},
        **{k: nic.get(k) for k in ("direct", "other", "synthetic", "external_loopback", "samples", "errors")},
        **{k: first.get(k) for k in ("first_ms", "duration_ms", "height", "opens", "community", "server_playlist")},
        **{k: end.get(k) for k in ("progress_ms", "wall_ms", "stall_ms", "saved_progress")},
        "watch_version": watch, **metrics,
        "format": fmt if fmt in ("hls", "mp4", "dash") else None,
        "episode": episode, "label": label, "played": played, "observed": observed, "clean": clean,
        "only_physical": physical, "verified_build": verified,
        "bound_pass": played and verified and physical and not build["stock"],
    }


def same_metadata(a, b):
    # Even matching metadata cannot prove identical bytes or picture identity.
    fields = ("plan", "case", "episode", "observer", "duration_ms", "height", "label", "format",
              "baseline", "selection")
    return (
        a["stock"] is not b["stock"] and (a["bound_pass"] or b["bound_pass"])
        and a["inputs"] != b["inputs"]
        and all(r["observed"] and r["clean"] and r["verified_build"] for r in (a, b))
        and all(a[k] == b[k] and a[k] is not None for k in fields)
        and positive(a["duration_ms"])
    )


def read_run(lab, name):
    def safe_id(value):
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,60}", value):
            raise ValueError("Expected a QA identifier")
        return value

    folder = lab / "release-observer" / safe_id(name)
    meta = json.loads((folder / "build.json").read_text("utf8"))
    plan = safe_id(meta["plan"])
    source = json.loads((lab / (plan + "-plan.json")).read_text("utf-8-sig"))
    if source["label"] != plan or not re.fullmatch(r"[0-9a-f]{64}", meta["observer"]):
        raise ValueError("Plan or observer mismatch")
    row, = [item for item in source["rows"] if item["case"] == meta["case"]]

    if "selection" in meta:
        selected = "/".join(str(row[k]) for k in ("query", "subject", "episode", "source"))
        if meta["selection"] != hashlib.sha256(selected.encode()).hexdigest():
            raise ValueError("Test case changed after recording")

    def records(file):
        path = folder / file
        return [json.loads(s) for s in path.read_text("utf8").splitlines()] if path.exists() else []

    events, samples = records("playback.ndjson"), records("nic.ndjson")
    return assess(meta, events, samples[-1] if samples else {}, episode=row["episode"])


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("runs", nargs="+")
    cli.add_argument("--root", type=Path, default=Path("output/zeluna-lab"))
    args = cli.parse_args()
    if len(set(args.runs)) != len(args.runs):
        cli.error("Do not count the same run twice")
    data = {n: read_run(args.root, n) for n in args.runs}
    print(json.dumps(data, ensure_ascii=False, indent=2))

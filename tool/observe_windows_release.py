"""Run one anonymous, isolated release observation. No OS routing changes."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
LAB = ROOT / "output/zeluna-lab"
ID = re.compile(r"[a-z0-9][a-z0-9-]{1,60}")
ENTRY = "integration_test/observe_release_playback.dart"


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def _index(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def _input_proof(work, stock):
    expected = ROOT / "build" / ("zeluna-verify-opt" if stock else "zeluna-direct-qa")
    stamp = work / (".qa-source.json" if stock else ".direct-qa.json")
    if work != expected or not stamp.is_file() or stamp.resolve() != stamp:
        raise ValueError("Missing isolated source manifest")
    manifest = json.loads(stamp.read_text("utf8"))
    fixed = {ENTRY, "integration_test/support/live_switch_account.dart", "pubspec.yaml",
             "pubspec.lock", "windows/CMakeLists.txt"}
    keys = fixed | {k for k in manifest if k.startswith(("lib/", "third_party/", "windows/", "assets/"))}
    original, prepared = {}, {}
    for key in keys:
        src, dst = ROOT / key, work / key
        if (key not in manifest or not src.is_relative_to(ROOT) or not dst.is_relative_to(work)
                or src.resolve() != src or dst.resolve() != dst or not src.is_file() or not dst.is_file()
                or digest(src) != manifest[key]):
            raise ValueError("Stale source. Prepare this QA copy again")
        original[key], prepared[key] = manifest[key], digest(dst)
        if (stock or not key.startswith("lib/")) and original[key] != prepared[key]:
            raise ValueError("Unexpected source modification")
    if not stock:
        adapter = "lib/src/core/network/physical_qa.dart"
        src = ROOT / "tool/windows_physical_network.dart"
        dst = work / adapter
        if (dst.resolve() != dst or not dst.is_file() or digest(src) != digest(dst)
                or manifest.get("tool/windows_physical_network.dart") != digest(src)):
            raise ValueError("Stale physical network adapter")
        prepared[adapter] = digest(dst)
        prepared["adapter"] = digest(ROOT / "tool/prepare_windows_direct_qa.py")
    for parent, entries in [(ROOT, original), (work, prepared)]:
        found = {x.relative_to(parent).as_posix() for x in (parent / "lib").rglob("*.dart")}
        if found != {k for k in entries if k.startswith("lib/") and k.endswith(".dart")}:
            raise ValueError("Unaccounted Dart source")
    return dict(stock=stock, baseline=_index(original), inputs=_index([stock, prepared]),
                observer=original[ENTRY])


def _bundle_proof(work, inputs):
    base = work / "build/windows/x64/runner/Release"
    files = {}
    for path in base.rglob("*"):
        if path.resolve() != path:
            raise ValueError("Unexpected release link")
        if path.is_file():
            files[path.relative_to(base).as_posix()] = digest(path)
    if not {"Zeluna.exe", "data/app.so"} <= files.keys():
        raise ValueError("Missing isolated Release build")
    proof = dict(inputs, app=files["Zeluna.exe"], code=files["data/app.so"], bundle=_index(files))
    receipt = work / ".observers" / (_index(proof) + ".json")
    if receipt.resolve() != receipt:
        raise ValueError("Unexpected build receipt link")
    return proof, receipt


def build_observer(work, stock):
    flutter = shutil.which("flutter") or "flutter"
    if not stock:
        subprocess.run([sys.executable, "-I", "-B", str(ROOT / "tool/prepare_windows_direct_qa.py")],
                       check=True, cwd=ROOT)
    before = _input_proof(work, stock)
    subprocess.run([flutter, "--no-version-check", "pub", "get", "--offline", "--enforce-lockfile",
                    "--suppress-analytics"], cwd=work, check=True)
    subprocess.run([flutter, "--no-version-check", "build", "windows", "--release", "--no-pub",
                    "--target=" + ENTRY, "--dart-define=ZELUNA_NETWORK_OBSERVER=true",
                    "--dart-define=ZELUNA_QA_INPUT=" + before["inputs"], "--suppress-analytics"],
                   cwd=work, check=True)
    if before != _input_proof(work, stock):
        raise ValueError("Source changed during build")
    proof, receipt = _bundle_proof(work, before)
    receipt.parent.mkdir(exist_ok=True)
    if not receipt.exists():
        with receipt.open("x", encoding="utf8") as f:
            json.dump(proof, f, indent=2)
    print(json.dumps(build_proof(work, stock)))


def build_proof(work, stock):
    proof, receipt = _bundle_proof(work, _input_proof(work, stock))
    if not receipt.is_file() or json.loads(receipt.read_text("utf8")) != proof:
        raise ValueError("No matching build receipt. Rebuild this observer with --build")
    return proof


def read_case(plan, number):
    if not ID.fullmatch(plan):
        raise ValueError("Invalid plan")
    obj = json.loads((LAB / f"{plan}-plan.json").read_text("utf-8-sig"))
    if obj["label"] != plan:
        raise ValueError("Wrong test plan")
    row, = [v for v in obj["rows"] if v["case"] == number]
    if not (re.fullmatch(r"(?:bangumi|tmdb:(?:movie|tv)):[0-9]+", row["subject"])
            and row["source"] in ("server", "combined", "1", "2")
            and re.fullmatch(r"[1-9][0-9]{0,3}", str(row["episode"]))
            and re.fullmatch(r"[^/\x00-\x1f]{1,120}", row["query"])):
        raise ValueError("Invalid test row")
    return row


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("label", nargs="?")
    cli.add_argument("plan", nargs="?")
    cli.add_argument("number", type=int, nargs="?")
    cli.add_argument("--stock", action="store_true")
    cli.add_argument("--build", action="store_true")
    args = cli.parse_args()
    if os.name != "nt":
        raise SystemExit("Windows required")
    work = ROOT / "build" / ("zeluna-verify-opt" if args.stock else "zeluna-direct-qa")
    if args.build:
        if args.label or args.plan or args.number is not None:
            cli.error("Build and observation must be separate")
        build_observer(work, args.stock)
        return 0
    if (not ID.fullmatch(args.label or "") or not args.plan or args.number is None
            or not os.environ.get("ZELUNA_QA_ADDR")):
        cli.error("Windows QA address, fresh label, test plan and case number required")
    row = read_case(args.plan, args.number)
    proof = build_proof(work, args.stock)
    base = work / "build/windows/x64/runner/Release"
    app = base / "Zeluna.exe"
    bundle = LAB / "release-observer" / args.label
    if bundle.resolve() != bundle:
        raise SystemExit("Unexpected output link")
    bundle.mkdir(parents=True)
    (bundle / ".zeluna-observer").touch(exist_ok=False)
    selection = "/".join(str(row[k]) for k in ("query", "subject", "episode", "source"))
    proof.update(plan=args.plan, case=args.number, selection=hashlib.sha256(selection.encode()).hexdigest())
    (bundle / "build.json").write_text(json.dumps(proof, indent=2), encoding="utf8")
    env = os.environ.copy()
    env["ZELUNA_QA_INPUT"] = proof["inputs"]
    if args.stock:
        for k in ("ZELUNA_QA_ADDR", "ZELUNA_QA_IF", "ZELUNA_QA_DNS"):
            env.pop(k, None)
    env.update(TEMP=str(bundle), TMP=str(bundle), ZELUNA_NETWORK_CASE=selection)
    runner = [sys.executable, "-I", "-B", "-X", "utf8", str(ROOT / "tool/verify_windows_direct_qa.py")]
    if args.stock:
        runner.append("--stock")
    with (bundle / "nic.ndjson").open("xb") as nic:
        player = subprocess.Popen([str(app)], env=env, cwd=base, creationflags=subprocess.CREATE_NO_WINDOW,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            monitor = subprocess.run([*runner, "--pid", str(player.pid)], timeout=215, stdout=nic, check=False)
            rc = player.wait(timeout=195 if monitor.returncode and player.poll() is None else 10)
        finally:
            if player.poll() is None:
                player.terminate()
                player.wait(timeout=10)
    file = bundle / "playback.ndjson"
    events = [json.loads(s) for s in file.read_text("utf8").splitlines()] if file.exists() else []
    samples = (bundle / "nic.ndjson").read_text("utf8").splitlines()
    last = json.loads(samples[-1]) if samples else {}
    for event in events:
        print(json.dumps(event, ensure_ascii=False))
    print(json.dumps(last))
    return int(bool(rc or monitor.returncode or not events or not events[-1].get("passed")
                    or any(events[0].get(k) != proof[k] for k in ("inputs", "selection"))
                    or last.get("stage") != "finished" or last.get("stock") is not args.stock))


if __name__ == "__main__":
    raise SystemExit(main())

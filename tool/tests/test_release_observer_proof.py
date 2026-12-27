"""A Windows observer must identify the inputs actually compiled and executed."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    "observer", Path(__file__).resolve().parents[1] / "observe_windows_release.py"
)
observer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(observer)


class BuildProof(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        root = patch.object(observer, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)
        self.work = self.root / "build/zeluna-verify-opt"
        self.stamp = self.work / ".qa-source.json"
        self.base = self.work / "build/windows/x64/runner/Release"
        inputs = [observer.ENTRY, "lib/src/player.dart", "pubspec.lock", "pubspec.yaml",
                  "windows/CMakeLists.txt", "integration_test/support/live_switch_account.dart"]
        self.keys = inputs
        for key in inputs:
            self.put(self.root / key)
            self.put(self.work / key)
        self.mark()
        for rel in ("Zeluna.exe", "data/app.so", "video.dll"):
            self.put(self.base / rel)
        self.command = patch.object(observer.subprocess, "run")
        self.run_step = self.command.start()
        self.addCleanup(self.command.stop)

    def mark(self):
        self.stamp.write_text(json.dumps({k: observer.digest(self.root / k) for k in self.keys}), "utf8")

    def put(self, path, value=b"one"):
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(value)

    def check(self):
        return observer.build_proof(self.work, True)

    def build(self):
        observer.build_observer(self.work, True)
        proof = self.check()
        self.assertTrue(any(
            "--dart-define=ZELUNA_QA_INPUT=" + proof["inputs"] in call.args[0]
            for call in self.run_step.call_args_list
        ))

    def test_unrecorded_or_failed_build_cannot_run(self):
        with self.assertRaises(ValueError):
            self.check()
        self.run_step.side_effect = RuntimeError("compiler failed")
        with self.assertRaises(RuntimeError):
            observer.build_observer(self.work, True)
        with self.assertRaises(ValueError):
            self.check()

    def test_non_entry_source_and_resync_invalidate_an_old_program(self):
        self.build()
        self.put(self.root / self.keys[1], b"two")
        with self.assertRaises(ValueError):
            self.check()
        self.put(self.work / self.keys[1], b"two")
        self.mark()
        with self.assertRaises(ValueError):
            self.check()

    def test_doc_only_sync_does_not_invalidate_a_verified_binary(self):
        self.build()
        proof = self.check()
        self.keys.append("docs/run.md")
        self.put(self.root / "docs/run.md")
        self.mark()
        self.assertEqual(proof, self.check())

    def test_modified_dependencies_and_program_are_rejected(self):
        self.build()
        for path in [self.work / "pubspec.lock", self.work / self.keys[1],
                     self.base / "Zeluna.exe", self.base / "video.dll", self.base / "data/app.so"]:
            with self.subTest(part=path.name):
                self.put(path, b"two")
                with self.assertRaises(ValueError):
                    self.check()
                self.put(path)

    def test_untracked_code_in_isolated_copy_is_rejected(self):
        self.build()
        self.put(self.work / "lib/stale.dart")
        with self.assertRaises(ValueError):
            self.check()

    def test_change_during_compilation_rejects_the_receipt(self):
        def mutate(cmd, **kwargs):
            if "build" in cmd:
                self.put(self.work / self.keys[1], b"two")
                self.put(self.root / self.keys[1], b"two")
                self.mark()
        self.run_step.side_effect = mutate
        with self.assertRaises(ValueError):
            observer.build_observer(self.work, True)
        with self.assertRaises(ValueError):
            self.check()

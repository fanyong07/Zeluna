"""Configure the Windows bundle rules without building or installing anything."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

WINDOWS = Path(__file__).resolve().parents[2] / "windows"
BUNDLE = "$<TARGET_FILE_DIR:Zeluna>"


@unittest.skipUnless(shutil.which("cmake"), "CMake required for Windows bundle checks")
class TestWindowsBundleLocation(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.build = self.root / "build"
        for name in ("flutter", "runner"):
            child = self.root / name
            child.mkdir()
            (child / "CMakeLists.txt").touch()
        # Use the real overlay include. The fixture has no video plugin target,
        # so CMake can validate the rules without a compiler or plugin files.
        overlay = Path("video_output/overlay.cmake")
        (self.root / overlay.parent).mkdir()
        shutil.copyfile(WINDOWS / overlay, self.root / overlay)
        self.plugin = self.root / "flutter/generated_plugins.cmake"
        self.plugin.touch()
        # No compiler, plugin code, install rules or actual removal in this fixture.
        head, sep, _ = (WINDOWS / "CMakeLists.txt").read_text("utf8").partition("install(TARGETS")
        self.assertTrue(sep)
        head = head.replace("project(Zeluna LANGUAGES CXX)", 'project(Zeluna LANGUAGES NONE)\n'
                            'set(ENV{ProgramFiles} "${CMAKE_SOURCE_DIR}/Program Files")')
        head += 'file(WRITE "${CMAKE_BINARY_DIR}/destination.txt" "${INSTALL_BUNDLE_LIB_DIR}")\n'
        (self.root / "CMakeLists.txt").write_text(head, "utf8")
        self.default = self.root / "Program Files" / "Zeluna"

    def configure(self, prefix=None, *, fail=False):
        cmd = ["cmake", "-S", str(self.root), "-B", str(self.build)]
        if prefix:
            cmd.append("-DCMAKE_INSTALL_PREFIX:PATH=" + prefix.as_posix())
        env = os.environ.copy()
        env.pop("CMAKE_INSTALL_PREFIX", None)
        result = subprocess.run(cmd, env=env, capture_output=True, timeout=45)
        if fail:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"plugin interrupted", result.stderr)
            return
        self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))
        self.assertFalse(self.default.exists())
        return (self.build / "destination.txt").read_text("utf8")

    def test_retry_after_interrupted_plugin_stays_in_runner(self):
        self.plugin.write_text('message(FATAL_ERROR "plugin interrupted")\n', "utf8")
        self.configure(fail=True)
        self.plugin.write_text("", "utf8")
        self.assertEqual(self.configure(), BUNDLE)

    def test_existing_default_cache_is_repaired(self):
        self.assertEqual(self.configure(self.default), BUNDLE)
        self.assertEqual(self.configure(), BUNDLE)

    def test_explicit_staging_prefix_survives_reconfigure(self):
        stage = self.root / "stage"
        self.assertEqual(self.configure(stage), stage.as_posix())
        self.assertEqual(self.configure(), stage.as_posix())

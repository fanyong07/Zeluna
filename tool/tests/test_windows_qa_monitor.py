"""Windows QA evidence must survive mixed paths without saving IPs."""
import contextlib
import importlib.util
import io
import json
import os
from collections import namedtuple
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest import mock

root = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("monitor", root / "tool/verify_windows_direct_qa.py")
monitor = importlib.util.module_from_spec(spec)
# The CI suite is offline and may not install the Windows observer's dependency.
# This test feeds entire TCP snapshots and never inspects the host.
fake = SimpleNamespace(CONN_ESTABLISHED="ESTABLISHED", CONN_LISTEN="LISTEN",
                       process_iter=None, virtual_memory=lambda: SimpleNamespace(available=1 << 30))
with mock.patch.dict("sys.modules", {"psutil": fake}):
    spec.loader.exec_module(monitor)
Address = namedtuple("Address", "ip port")
local = "192.0.2.17"


def pair(a, b, x=42000, y=443):
    return SimpleNamespace(laddr=Address(a, x), raddr=Address(b, y), status="ESTABLISHED")


class TestWindowsQaMonitor(unittest.TestCase):
    def observe(self, connections, stock):
        app = mock.Mock()
        app.pid, app.info = 21, {"name": "Zeluna.exe"}
        folder = "zeluna-verify-opt" if stock else "zeluna-direct-qa"
        app.exe.return_value = str(root / "build" / folder / "build/windows/x64/runner/Release/Zeluna.exe")
        app.is_running.side_effect = [True, False]
        app.memory_info.return_value.rss = 100
        app.net_connections.return_value = connections
        output = io.StringIO()
        argv = ["observe", "--pid", "21"] + (["--stock"] if stock else [])
        with mock.patch("sys.argv", argv), mock.patch.dict(os.environ, ZELUNA_QA_ADDR=local), \
                mock.patch.object(monitor.psutil, "process_iter", return_value=[app]), \
                mock.patch.object(monitor.time, "sleep"), contextlib.redirect_stdout(output):
            rc = monitor.start()
        self.assertNotRegex(output.getvalue(), r"\d+\.\d+\.\d+\.\d+")
        events = [json.loads(s) for s in output.getvalue().splitlines()]
        self.assertEqual(events[-1]["stage"], "finished")
        return rc, events

    def test_mixed_paths_are_counted_and_only_control_may_finish_successfully(self):
        conn = [pair(local, "1.1.1.1"), pair(local, "198.18.1.1"), pair(local, "198.19.1.1"),
                pair(local, "198.19.1.1"), pair("198.18.1.5", "1.0.0.1")]
        for stock in (True, False):
            with self.subTest(stock=stock):
                rc, rows = self.observe(conn, stock)
                self.assertEqual(rc, 0 if stock else 1)
                self.assertEqual([r["peer_synthetic"] for r in rows if r["stage"] == "other_path"],
                                 [True, True, False])
                self.assertEqual([rows[-1][k] for k in ("direct", "other", "synthetic")], [1, 3, 2])

    def test_internal_relay_does_not_hide_an_external_loopback(self):
        loop = "127.0.0.1"
        own = [pair(local, "1.1.1.1"), pair(loop, loop, 1025, 8082), pair(loop, loop, 8082, 1025)]
        self.assertEqual(self.observe(own, False)[0], 0)
        rc, rows = self.observe(own + [pair(loop, loop, 1027, 8090)], False)
        self.assertEqual(rc, 1)
        self.assertEqual(rows[-1]["external_loopback"], 1)

#!/usr/bin/env python3
"""Tests for the long-task watchdog (2026-12-17 owner complaint:
tasks waited very long or vanished silently when nobody asked).

A registered long task that passes its deadline must proactively
message the user with its status, escalate at most every 5
minutes, and after 3x the timeout report as probably stuck.
Stage heartbeats push the deadline out; done/fail unregister.
"""
import contextlib
import io
import json
import os
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
DATA_DIR = tempfile.mkdtemp(prefix="ilink-test-taskwd-")
os.environ["ILINK_DATA_DIR"] = DATA_DIR
import ilink  # noqa: E402


def _run(func, *args, **kwargs):
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        code = func(*args, **kwargs)
    return code, buf.getvalue()


class TaskWatchdogTest(unittest.TestCase):
    def setUp(self):
        ilink.BRIDGE = DATA_DIR
        for name in ("tasks.json", "tasks.lock"):
            try:
                os.remove(os.path.join(DATA_DIR, name))
            except FileNotFoundError:
                pass
        self.sent = []

        def fake_proactive(to, msg, key=None):
            self.sent.append((to, msg, key))
            return 0

        patcher = mock.patch.object(ilink, "cmd_proactive",
                                    side_effect=fake_proactive)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_overdue_task_notifies_once_then_escalates(self):
        _run(ilink.cmd_task_start, "m1", "u1", 600, "做一条15秒视频")
        now = int(time.time())
        # Not yet due: silent.
        _run(ilink.cmd_task_watchdog, now=now + 60)
        self.assertEqual(self.sent, [])
        # Past deadline: proactive status, exactly once.
        _run(ilink.cmd_task_watchdog, now=now + 601)
        self.assertEqual(len(self.sent), 1)
        self.assertIn("还在处理", self.sent[0][1])
        self.assertIn("做一条15秒视频", self.sent[0][1])
        # Within the notify interval: no spam.
        _run(ilink.cmd_task_watchdog, now=now + 700)
        self.assertEqual(len(self.sent), 1)
        # After the interval: escalates.
        _run(ilink.cmd_task_watchdog, now=now + 1000)
        self.assertEqual(len(self.sent), 2)
        self.assertIn("还没好", self.sent[1][1])
        # Past 3x timeout: reports as probably stuck, then stops.
        _run(ilink.cmd_task_watchdog, now=now + 2000)
        self.assertEqual(len(self.sent), 3)
        self.assertIn("卡死", self.sent[2][1])
        _run(ilink.cmd_task_watchdog, now=now + 3000)
        self.assertEqual(len(self.sent), 3)

    def test_stage_heartbeat_pushes_deadline(self):
        _run(ilink.cmd_task_start, "m2", "u1", 600, "生成图片")
        _run(ilink.cmd_task_stage, "m2", "上传中")
        now = int(time.time())
        # Inside the heartbeat-extended deadline: silent.
        _run(ilink.cmd_task_watchdog, now=now + 300)
        self.assertEqual(self.sent, [])
        tasks = ilink._load_tasks()
        self.assertEqual(tasks["m2"]["stage"], "上传中")

    def test_done_and_fail_unregister(self):
        _run(ilink.cmd_task_start, "m3", "u1", 600, "视频A")
        _run(ilink.cmd_task_done, "m3")
        self.assertEqual(ilink._load_tasks(), {})
        _run(ilink.cmd_task_start, "m4", "u1", 600, "视频B")
        code, _ = _run(ilink.cmd_task_fail, "m4", "生成被拒")
        self.assertEqual(code, 0)
        self.assertEqual(ilink._load_tasks(), {})
        self.assertIn("没做成", self.sent[-1][1])
        self.assertIn("生成被拒", self.sent[-1][1])


if __name__ == "__main__":
    unittest.main()

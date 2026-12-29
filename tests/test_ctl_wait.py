"""The wait stream is for agents following a specific offload."""
import contextlib
import io
import json
import unittest
from unittest.mock import patch

from dumptruck import ctl


def snapshot(**fields):
    job = {"id": "run-a", "label": "A001", "activity": "Copying", "running": True}
    return {"ok": True, "job": {**job, **fields}}


class WaitStreamTest(unittest.TestCase):
    def follow(self, replies, *args):
        out = io.StringIO()
        now = [0.0]
        with patch.object(ctl, "request", side_effect=replies) as request, \
                patch.object(ctl, "time") as clock, \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            clock.monotonic.side_effect = lambda: now[0]
            clock.sleep.side_effect = lambda seconds: now.__setitem__(0, now[0] + seconds)
            code = ctl.main(["--socket", "unused", "wait", "A001", "--events", *args])
        events = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual(events[-1]["exitCode"], code)
        self.assertEqual(events[-1]["ok"], code == ctl.EXIT_OK)
        self.assertEqual([e["event"] for e in events], ["progress"] * (len(events) - 1) + ["result"])
        self.assertEqual([call.args[1] for call in request.call_args_list],
                         [{"command": "job", "job": "A001"}] + [{"command": "job", "job": "run-a"}] * (len(replies) - 1))
        return code, events

    def test_rechecking_never_streams_stale_clearance(self):
        start = snapshot(filesCopied=1)
        pending = snapshot(running=False, clearanceChecking=True, safeToClear=True,
                           verdict="safe_to_clear", verdictLine="SAFE TO CLEAR")
        end = snapshot(running=False, needsAttention=True, safeToClear=False, verdict="verified_attention")
        code, events = self.follow([start, start, snapshot(filesCopied=3), pending, end])
        self.assertEqual(code, ctl.EXIT_REFUSED)
        self.assertEqual(len(events), 4)
        self.assertTrue(events[2]["job"]["clearanceChecking"])
        for event in events[:-1]:
            for key in ("verdict", "safeToClear", "verdictLine"):
                self.assertNotIn(key, event["job"])
        self.assertFalse(events[-1]["job"]["safeToClear"])

    def test_a_timeout_or_disconnect_does_not_stop_the_job(self):
        code, events = self.follow([snapshot(bytesDone=603)], "--timeout", "1")
        self.assertEqual(code, ctl.EXIT_TIMEOUT)
        self.assertEqual(events[-1]["job"]["bytesDone"], 603)
        self.assertEqual(self.follow([snapshot(), ctl.Unreachable("Disconnected")])[0], ctl.EXIT_UNREACHABLE)
        self.assertEqual(self.follow([snapshot(), KeyboardInterrupt()])[0], ctl.EXIT_INTERRUPTED)
        self.assertEqual(self.follow([{"ok": False, "error": "No job"}])[0], ctl.EXIT_REFUSED)

    def test_verified_and_fast_mode_use_the_normal_exit_codes(self):
        self.assertEqual(self.follow([snapshot(running=False, verdict="verified")])[0], ctl.EXIT_OK)
        fast = snapshot(running=False, copiedClean=True, safeToClear=False)
        self.assertEqual(self.follow([fast])[0], ctl.EXIT_COPIED)
        code, events = self.follow([fast], "--accept-copied")
        self.assertEqual(code, ctl.EXIT_OK)
        self.assertFalse(events[-1]["job"]["safeToClear"])

    def test_stream_and_single_reply_are_mutually_exclusive(self):
        with contextlib.redirect_stderr(io.StringIO()), patch.object(ctl, "request") as request:
            with self.assertRaises(SystemExit) as exc:
                ctl.main(["--json", "wait", "A001", "--events"])
            self.assertEqual(exc.exception.code, ctl.EXIT_USAGE)
            request.assert_not_called()

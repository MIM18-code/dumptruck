"""Cursor handling and framing for the local job feed."""
import io
import json
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from dumptruck import ctl


class JobEventClientTest(unittest.TestCase):
    def invoke(self, args, replies):
        requests = []

        def request(path, payload, timeout):
            requests.append(dict(payload))
            reply = next(frames)
            if isinstance(reply, BaseException):
                raise reply
            return reply

        frames = iter(replies)
        output, errors = io.StringIO(), io.StringIO()
        with patch.object(ctl, "request", request), patch.object(ctl.time, "sleep"), \
                redirect_stdout(output), redirect_stderr(errors):
            code = ctl.main(["--socket", "./events.sock", "events", *args])
        return code, requests, [json.loads(line) for line in output.getvalue().splitlines()], errors.getvalue()

    def test_snapshot_and_empty_poll(self):
        frame = {"type": "snapshot", "cursor": "x:2", "jobs": [{"label": "A\n001"}]}
        code, sent, lines, _ = self.invoke(["--json"], [{"ok": True, "events": [frame]}])
        self.assertEqual((code, sent, lines), (0, [{"command": "events"}], [frame]))
        code, sent, lines, _ = self.invoke(["--after", "x:2"], [{"ok": True, "events": []}])
        self.assertEqual((code, sent, lines), (0, [{"command": "events", "after": "x:2"}], []))

    def test_resume_after_disconnect_and_restart(self):
        start = {"type": "snapshot", "cursor": "x:1", "jobs": []}
        changes = [{"type": "job", "cursor": "x:2"}, {"type": "removed", "cursor": "x:3"}]
        reset = {"type": "reset", "cursor": "y:0", "reason": "restarted", "jobs": []}
        replies = [{"ok": True, "events": [start]}, {"ok": True, "events": changes},
                   ctl.Unreachable("disconnected"), ctl.Unreachable("disconnected"),
                   {"ok": True, "events": [reset]}, KeyboardInterrupt()]
        code, sent, lines, errors = self.invoke(["--follow"], replies)
        self.assertEqual(code, ctl.EXIT_INTERRUPTED)
        self.assertEqual(lines, [start, *changes, reset])
        self.assertEqual([p.get("after") for p in sent], [None, "x:1", "x:3", "x:3", "x:3", "y:0"])
        self.assertEqual(errors.count("Retrying"), 1)

    def test_closed_consumer_stops_following(self):
        start = {"type": "snapshot", "cursor": "x:1", "jobs": []}
        with patch("builtins.print", side_effect=BrokenPipeError):
            code, sent, _, _ = self.invoke(["--follow"], [{"ok": True, "events": [start]}])
        self.assertEqual(code, ctl.EXIT_OK)
        self.assertEqual(sent, [{"command": "events"}])

    def test_bad_replies_never_look_like_an_idle_queue(self):
        for reply in [[], {}, {"ok": True}, {"ok": True, "events": []},
                      {"ok": True, "events": [{"cursor": None}]}]:
            code, _, lines, _ = self.invoke([], [reply])
            self.assertEqual((code, lines), (ctl.EXIT_UNREACHABLE, []))
        code, _, lines, error = self.invoke(["--after", "bad", "--json"], [{"ok": False, "error": "bad cursor"}])
        self.assertEqual((code, lines), (ctl.EXIT_REFUSED, []))
        self.assertIn("bad cursor", error)
        code, _, _, _ = self.invoke(["--follow"], [ctl.Unreachable("no socket")])
        self.assertEqual(code, ctl.EXIT_UNREACHABLE)

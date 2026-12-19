"""Card clearance and re-copy checks. Only drive identities are simulated."""

import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from dumptruck import cli, engine, macio, mhl


class Cards(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.enterContext(patch.dict(os.environ, DUMPTRUCK_HOME=str(self.home / "app")))
        self.card = self.home / "Card"
        self.a, self.b, self.c, self.d = [self.home / name for name in "ABCD"]
        for root in (self.card, self.a, self.b, self.c, self.d):
            root.mkdir()
        for name in ["FIRST", "SECOND"]:
            (self.card / name).mkdir()
            (self.card / name / "take.wav").write_bytes((name.encode() + b"\0") * 1200)
        self.enterContext(patch.object(macio, "physical_stores",
            lambda path: frozenset([Path(path).relative_to(self.home).parts[0]])))

    def copy(self, src=None, targets=None, label="A001", **kwargs):
        return engine.offload(str(src or self.card), list(map(str, targets or [self.a, self.b])),
                              label, **kwargs)

    def command(self, *args, success=True):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            status = cli.main([str(a) for a in args] + ["--json"])
        self.assertEqual(status == 0, success, buf.getvalue())
        return [json.loads(row) for row in buf.getvalue().splitlines()]

    def test_folder_never_clears_card(self):
        result = self.copy(self.card / "FIRST")
        self.assertTrue(result.fully_verified)
        self.assertFalse(result.attestation()["safe_to_wipe_source"])
        self.assertEqual(result.attestation()["distinct_physical_devices"], 2)
        self.assertFalse((self.a / "A001/SECOND").exists())
        self.assertIn("selected folder:", str(result.attestation()["safe_to_wipe_blockers"]))
        with patch.object(engine, "_is_volume_root", return_value=True):
            self.assertTrue(self.copy(label="whole").attestation()["safe_to_wipe_source"])
            picked = self.copy(label="picks", selection=["FIRST/take.wav"])
            self.assertFalse(picked.attestation()["safe_to_wipe_source"])

    def test_cli_folder_scope(self):
        events = self.command("offload", self.card / "FIRST", self.a, self.b, "--no-report")
        self.assertTrue(events[-1]["fully_verified"])
        self.assertFalse(events[-1]["safe_to_wipe_source"])
        att = next(e for e in events if e["event"] == "attestation")
        self.assertEqual(att["source_scope"], "folder")
        self.assertEqual(att["safe_to_wipe_source"], events[-1]["safe_to_wipe_source"])

    @staticmethod
    def change(path):
        st = path.stat()
        with path.open("r+b") as f:
            f.seek(37)
            f.write(b"!")
        os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))

    def test_recopy_detects_damage_before_commit_even_on_trusted_retry(self):
        self.copy()
        roll = self.a / "A001"
        again = self.copy(roll, [self.c, self.d])
        self.assertTrue(again.fully_verified, again.errors)
        self.assertEqual(again.attestation()["incoming_files"], 2)
        self.change(roll / "FIRST/take.wav")
        self.command("verify", roll, success=False)
        for label in ("A001", "new"):
            bad = self.copy(roll, [self.c, self.d], label=label, source_reread=False)
            self.assertFalse(bad.fully_verified)
            self.assertFalse(bad.attestation()["safe_to_wipe_source"])
            self.assertIn("incoming ASC MHL", str(bad.errors))
            self.assertFalse(bad.manifests)
        self.assertFalse((self.d / "new/FIRST/take.wav").exists())
        self.assertFalse(list(self.c.rglob("*dumptruck-partial*")))
        self.command("verify", self.d / "A001")

    def test_shuttle_validates_every_roll(self):
        self.copy()
        self.copy(label="B001")
        self.change(self.a / "B001/SECOND/take.wav")
        events = self.command("offload", self.a, self.c, self.d, "--no-report", success=False)
        self.assertFalse(events[-1]["fully_verified"])
        self.assertFalse(events[-1]["safe_to_wipe_source"])
        self.assertFalse((self.c / "A/B001/SECOND/take.wav").exists())
        self.assertFalse((self.c / "A/ascmhl").exists())

    def test_read_only_verification_and_missing_manifest(self):
        self.copy()
        roll = self.a / "A001"
        lock = roll / "ascmhl/.dumptruck-lock"
        lock.unlink()
        self.command("verify", roll)
        self.copy(roll, [self.c])
        self.assertFalse(lock.exists())
        (roll / "ascmhl/ascmhl_chain.xml").unlink()
        with self.assertRaisesRegex(RuntimeError, "chain.xml missing"):
            self.copy(roll, [self.d])
        self.assertFalse((self.d / "A001").exists())

    def test_unrecorded_and_missing_files_refused(self):
        self.copy()
        roll = self.a / "A001"
        (roll / "unexpected.mov").touch()
        with self.assertRaisesRegex(RuntimeError, "does not account"):
            self.copy(roll, [self.c])
        (roll / "unexpected.mov").unlink()
        (roll / "FIRST/take.wav").unlink()
        with self.assertRaisesRegex(RuntimeError, "missing"):
            self.copy(roll, [self.c])

    def test_damage_saved_beside_does_not_count(self):
        with patch.object(engine, "_is_volume_root", return_value=True):
            self.copy()
            roll = self.a / "A001"
            target = roll / "FIRST/take.wav"
            self.change(target)
            for _ in range(2):
                result = self.copy(reverify_existing=True)
                self.assertTrue(result.fully_verified)
                att = result.attestation()
                self.assertEqual(att["damaged_destinations"], 1)
                self.assertEqual(att["distinct_physical_devices"], 1)
                self.assertFalse(att["safe_to_wipe_source"])
                self.assertIn("repair", str(att["safe_to_wipe_blockers"]))
            self.assertEqual((roll / "FIRST/take_2.wav").read_bytes(),
                             (self.card / "FIRST/take.wav").read_bytes())
            self.assertNotEqual(target.read_bytes(), (self.card / "FIRST/take.wav").read_bytes())
            self.command("verify", roll, success=False)


if __name__ == "__main__":
    unittest.main()

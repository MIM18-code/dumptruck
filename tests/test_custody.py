"""Card clearance and re-copy checks. Only drive identities are simulated."""

import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from dumptruck import cli, engine, macio, maintenance, mhl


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

    def test_selected_takes_inherit_the_roll_history(self):
        self.copy()
        roll = self.a / "A001"
        selected = ["FIRST/take.wav"]
        good = self.copy(roll, [self.c], "Picks", selection=selected)
        self.assertTrue(good.fully_verified, good.errors)
        self.assertEqual(good.attestation()["incoming_files"], 1)
        self.change(roll / selected[0])
        for label, source, names in [
                ("Subfolder", roll / "FIRST", None), ("Pick", roll, selected),
                ("DrivePick", self.a, ["A001/FIRST/take.wav"])]:
            failed = self.copy(source, [self.d], label, selection=names)
            self.assertFalse(failed.fully_verified)
            self.assertIn("incoming ASC MHL", str(failed.errors))
            self.assertFalse(failed.manifests)
            self.assertFalse(list((self.d / label).rglob("take.wav")))

    def test_incomplete_history_on_one_of_several_rolls(self):
        self.copy()
        self.copy(label="B001")
        folder = self.a / "B001/ascmhl"
        for item in folder.iterdir():
            if item.suffix in (".xml", ".mhl"):
                item.rename(item.with_suffix(item.suffix + ".bak"))
        with self.assertRaisesRegex(RuntimeError, "no readable history"):
            self.copy(self.a, [self.c, self.d], label="Shuttle")
        self.assertFalse((self.c / "Shuttle").exists())

    def test_existing_file_at_original_name_holds_clearance(self):
        target = self.a / "A001/FIRST/take.wav"
        target.parent.mkdir(parents=True)
        target.write_bytes(b"partial")
        with patch.object(engine, "_is_volume_root", return_value=True):
            result = self.copy()
        self.assertTrue(result.fully_verified)
        self.assertEqual(target.read_bytes(), b"partial")
        self.assertTrue(target.with_name("take_2.wav").exists())
        self.assertFalse(result.attestation()["safe_to_wipe_source"])
        self.assertEqual(result.attestation()["distinct_physical_devices"], 1)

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

    def test_policy_requires_real_devices_and_both_approvals(self):
        with patch.object(engine, "_is_volume_root", return_value=True):
            two = self.copy(required_copies=3)
            self.assertFalse(two.attestation()["eligible_for_approval"])
            three = self.copy(targets=[self.a, self.b, self.c], label="A002",
                              required_copies=3, require_qc=True, require_editorial=True)
            att = three.attestation()
            self.assertTrue(att["eligible_for_approval"], att)
            self.assertFalse(att["safe_to_wipe_source"])
            self.assertEqual(len(att["safe_to_wipe_blockers"]), 2)
            self.assertTrue(all(b.startswith("Pending approval:") for b in att["safe_to_wipe_blockers"]))

    def audit(self, root, success=False):
        events = []
        ok = maintenance.audit(root, lambda e, **v: events.append((e, v)))
        self.assertEqual(ok, success, events)
        return [row for event, row in events if event == "roll"]

    def repair(self, target, source, token):
        return maintenance.repair(target, source, lambda *a, **kw: None, confirmed=token)

    def test_whole_drive_and_atomic_repair(self):
        self.assertFalse(self.audit(self.c))
        self.copy()
        self.copy(label="A002")
        self.assertEqual(len(self.audit(self.a, success=True)), 2)
        roll = self.a / "A001"
        broken = roll / "FIRST/take.wav"
        self.change(broken)
        old = broken.read_bytes()
        (roll / "SECOND/take.wav").unlink()
        data, good = self.audit(self.a)
        self.assertEqual(data["summary"]["failed_count"], 1)
        self.assertEqual(data["summary"]["missing_count"], 1)
        self.assertIsNone(good["confirmation"])
        chain = roll / "ascmhl/ascmhl_chain.xml"
        chain_bytes = chain.read_bytes()
        folder = self.repair(roll, self.b / "A001", data["confirmation"])
        self.assertEqual((Path(folder) / "FIRST/take.wav").read_bytes(), old)
        self.assertEqual(chain.read_bytes(), chain_bytes)
        self.assertEqual(broken.read_bytes(), (self.card / "FIRST/take.wav").read_bytes())
        self.assertEqual(len(self.audit(self.a, success=True)), 2)

    def test_audit_repair_handles_numbered_rescue_copy(self):
        self.copy()
        target = self.a / "A001"
        self.change(target / "FIRST/take.wav")
        self.copy(reverify_existing=True)
        data, = self.audit(target)
        self.repair(target, self.b / "A001", data["confirmation"])
        self.assertTrue((target / "FIRST/take_2.wav").is_file())
        self.audit(target, success=True)

    def test_repair_rejects_changed_damage_and_unrelated_donor(self):
        self.copy()
        target = self.a / "A001"
        self.change(target / "FIRST/take.wav")
        data, = self.audit(target)
        self.change(self.card / "FIRST/take.wav")
        self.copy(targets=[self.c])
        with self.assertRaisesRegex(RuntimeError, "recorded original"):
            self.repair(target, self.c / "A001", data["confirmation"])
        self.change(target / "SECOND/take.wav")
        with self.assertRaisesRegex(RuntimeError, "changed"):
            self.repair(target, self.b / "A001", data["confirmation"])
        self.assertEqual(len(list(self.a.iterdir())), 1)
        self.change(self.b / "A001/SECOND/take.wav")
        with self.assertRaisesRegex(RuntimeError, "failed verification"):
            self.repair(target, self.b / "A001", self.audit(target)[0]["confirmation"])

    def test_drive_skips_symlinks_and_reports_bad_chain(self):
        self.copy()
        (self.a / "Link").symlink_to(self.b)
        rows = self.audit(self.a)
        self.assertEqual(len(rows), 1)
        (self.a / "A001/ascmhl/ascmhl_chain.xml").unlink()
        bad, = self.audit(self.a)
        self.assertIsNone(bad["confirmation"])
        self.assertTrue(bad["summary"]["chain_problems_count"])


if __name__ == "__main__":
    unittest.main()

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

    def test_inspect_uses_one_inventory_for_identity_and_totals(self):
        self.command("offload", self.card, self.a, "--label", "A001", "--no-report")
        buf = io.StringIO()
        with patch.object(cli.identity, "scan_source", side_effect=AssertionError("rescanned")), \
                contextlib.redirect_stdout(buf):
            status = cli.main(["inspect", str(self.card)])
        self.assertEqual(status, 0, buf.getvalue())
        info = json.loads(buf.getvalue())
        self.assertTrue(info["known"])
        self.assertEqual((info["suggested_label"], info["files"]), ("A001", 2))

    def test_verify_schedule_reuses_only_this_jobs_medium_probe(self):
        with patch.dict(os.environ, DUMPTRUCK_VERIFY_PER_FILE=""), \
                patch.object(engine, "_device_is_solid_state", side_effect=[True, False]) as probe:
            first = self.copy(targets=[self.a], source_reread=False)
            again = self.copy(targets=[self.a], source_reread=False)
        self.assertTrue(first.fully_verified and again.fully_verified)
        self.assertEqual((first.verify_schedule, again.verify_schedule), ("per_file", "overlap"))
        self.assertEqual(probe.call_count, 2)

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

    def test_camera_mismatch_is_saved_separately_and_never_resealed(self):
        self.copy()
        camera = self.a / "A001"
        clip = camera / "FIRST/take.wav"
        self.change(clip)
        old = self.d / "Rescue/FIRST/take.wav"
        old.parent.mkdir(parents=True)
        old.write_bytes(b"existing good version")
        with patch.object(engine, "_is_volume_root", return_value=True):
            for _ in range(2):
                result = self.copy(camera, [self.c, self.d], label="Rescue")
                self.assertFalse(result.fully_verified)
                self.assertFalse(result.attestation()["safe_to_wipe_source"])
                self.assertTrue(result.attestation()["incoming_failed"])
                failed = next(f for f in result.files if f.rel_path == "FIRST/take.wav")
                self.assertEqual(failed.outcome(), "failed")
                self.assertTrue(all(v == "failed" for v in failed.dest_status.values()))
        self.assertFalse((self.c / "Rescue/FIRST/take.wav").exists())
        self.assertEqual(old.read_bytes(), b"existing good version")
        for drive in (self.c, self.d):
            target = drive / "Rescue"
            saved, = (target / "FIRST").glob("*.mismatch")
            self.assertEqual(saved.read_bytes(), clip.read_bytes())
            self.assertEqual((target / "SECOND/take.wav").read_bytes(), (camera / "SECOND/take.wav").read_bytes())
            problems, records, _ = mhl.load_validated_history_bound(str(target))
            self.assertFalse(problems)
            self.assertIn("SECOND/take.wav", records)
            self.assertFalse(any(path.startswith("FIRST/") for path in records))
            self.command("verify", target, success=False)

    def test_unreadable_camera_history_keeps_readable_footage_without_new_seal(self):
        self.copy()
        camera = self.a / "A001"
        (camera / "ascmhl/ascmhl_chain.xml").unlink()
        (camera / "FIRST/last.wav").write_bytes(b"recorded after the last manifest")
        with patch.object(engine, "_is_volume_root", return_value=True):
            result = self.copy(camera, [self.c, self.d], label="Rescue")
        self.assertFalse(result.ok)
        self.assertTrue(result.attestation()["incoming_failed"])
        self.assertFalse(result.attestation()["safe_to_wipe_source"])
        self.assertFalse(result.manifests)
        for drive in (self.c, self.d):
            self.assertEqual((drive / "Rescue/FIRST/last.wav").read_bytes(),
                             (camera / "FIRST/last.wav").read_bytes())
            self.assertTrue((drive / "Rescue/ascmhl_camera").is_dir())
            self.assertFalse((drive / "Rescue/ascmhl").exists())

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

    def test_midday_redump_keeps_both_intact_camera_index_versions(self):
        index = self.card / "MEDIAPRO.XML"
        index.write_bytes(b"morning")
        with patch.object(engine, "_is_volume_root", return_value=True):
            self.assertTrue(self.copy().attestation()["safe_to_wipe_source"])
            index.write_bytes(b"morning and afternoon")
            (self.card / "SECOND/new.wav").write_bytes(b"last take")
            result = self.copy(reverify_existing=True)
        att = result.attestation()
        self.assertEqual(att["damaged_destinations"], 0)
        self.assertTrue(att["safe_to_wipe_source"], att)
        for drive in (self.a, self.b):
            self.assertEqual((drive / "A001/MEDIAPRO.XML").read_bytes(), b"morning")
            self.assertEqual((drive / "A001/MEDIAPRO_2.XML").read_bytes(), index.read_bytes())
            self.audit(drive, success=True)

    def test_read_only_verification_and_missing_manifest(self):
        self.copy()
        roll = self.a / "A001"
        lock = roll / "ascmhl/.dumptruck-lock"
        lock.unlink()
        self.command("verify", roll)
        self.copy(roll, [self.c])
        self.assertFalse(lock.exists())
        (roll / "ascmhl/ascmhl_chain.xml").unlink()
        with self.assertRaisesRegex(RuntimeError, "chain.xml is missing"):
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

    def test_repair_inside_shuttle_keeps_enclosing_roll_clean(self):
        self.copy()
        self.copy(self.a, [self.c, self.d], label="Shuttle")
        target = self.c / "Shuttle/A001"
        self.change(target / "FIRST/take.wav")
        data, = self.audit(target)
        recovered = self.repair(target, self.d / "Shuttle/A001", data["confirmation"])
        self.assertEqual(Path(recovered).parent, self.c)
        self.assertEqual(len(self.audit(self.c, success=True)), 2)
        result = self.copy(self.c / "Shuttle", [self.b], label="Roundtrip")
        self.assertTrue(result.fully_verified, result.errors)

    def test_repeat_shuttle_never_splits_a_nested_checksum_chain(self):
        self.copy()
        for _ in range(2):
            same = self.copy(self.a, [self.c, self.d], label="Shuttle")
            self.assertTrue(same.fully_verified, same.errors)
        (self.card / "SECOND/new.wav").write_bytes(b"last take")
        self.copy(reverify_existing=True)
        with self.assertRaisesRegex(RuntimeError, "new shuttle label"):
            self.copy(self.a, [self.c, self.d], label="Shuttle")
        for drive in (self.c, self.d):
            roll = drive / "Shuttle/A001"
            self.assertFalse((roll / "SECOND/new.wav").exists())
            self.assertFalse((roll / "ascmhl/ascmhl_chain_2.xml").exists())
            self.audit(drive, success=True)
        wrap = self.copy(self.a, [self.c, self.d], label="Wrap")
        self.assertTrue(wrap.fully_verified, wrap.errors)
        self.audit(self.c, success=True)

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

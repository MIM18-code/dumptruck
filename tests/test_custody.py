"""Card clearance and re-copy checks. Only drive identities are simulated."""

import contextlib
import ctypes
import errno
import fcntl
import io
import itertools
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import Mock, patch

from dumptruck import cli, engine, macio, maintenance, mhl, receipts, review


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
        self.assertIs(events[-1].get("safe_to_clear"), False)

    def test_card_changes_while_last_manifest_is_written(self):
        write = mhl.write_mhl_v11
        clip = self.card / "FIRST/take.wav"
        history = self.card / "ascmhl"
        late = self.card / "last.wav"

        def during_last_write(root, *args, **kwargs):
            if Path(root).parent == self.b:
                if change == "add":
                    late.write_bytes(b"last take")
                elif change == "history":
                    history.mkdir()
                    (history / "new.xml").write_bytes(b"new")
                elif change == "replace":
                    before = clip.stat()
                    other = clip.with_suffix(".new")
                    other.write_bytes(b"X" * before.st_size)
                    os.utime(other, ns=(before.st_atime_ns, before.st_mtime_ns))
                    other.replace(clip)
                else:
                    self.change(clip)
            return write(root, *args, **kwargs)

        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(mhl, "write_mhl_v11", side_effect=during_last_write):
            for change in ("add", "rewrite", "replace", "history"):
                with self.subTest(change=change):
                    result = self.copy(label=change, source_reread=False)
                    att = result.attestation()
                    self.assertTrue(result.fully_verified, result.errors)
                    self.assertTrue(att["source_grew_after_scan"], att)
                    self.assertFalse(att["eligible_for_approval"])
                    self.assertFalse(att["safe_to_wipe_source"])
                    self.assertIn("source tree changed after the initial scan", att["safe_to_wipe_blockers"])
                late.unlink(missing_ok=True)

    def test_unknown_card_disk_cannot_earn_clearance_or_sign_off(self):
        known = macio.physical_stores
        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(macio, "physical_stores",
                             lambda p: macio.UNKNOWN_DEVICE if p == str(self.card) else known(p)):
            att = self.copy().attestation()
            self.assertEqual(att["distinct_physical_devices"], 2)
            self.assertFalse(att["safe_to_wipe_source"])
            self.assertFalse(att["eligible_for_approval"])
            self.assertIn("source disk", " ".join(att["safe_to_wipe_blockers"]))

    def test_local_share_cannot_hide_an_unknown_source_disk(self):
        known = macio.physical_stores
        describe = macio.describe_volume
        card = self.card.stat()

        def volume(fd):
            st = os.fstat(fd)
            if (st.st_dev, st.st_ino) == (card.st_dev, card.st_ino):
                return str(self.card), "nfs", False, "127.0.0.1:/sources"
            return describe(fd)

        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(macio, "physical_stores",
                             lambda p: macio.UNKNOWN_DEVICE if p == str(self.card) else known(p)), \
                patch.object(macio, "describe_volume", side_effect=volume):
            proof = self.copy().attestation()
            self.assertFalse(proof["source_disk_identified"])
            self.assertFalse(proof["eligible_for_approval"])
            with patch.object(macio, "share_on_this_mac", return_value=False):
                self.assertTrue(self.copy(label="REMOTE").attestation()["eligible_for_approval"])

    def test_last_manifest_loss_withdraws_a_file_once_across_two_destinations(self):
        write = mhl.write_mhl_v11

        def lose_clip(root, *args, **kwargs):
            path = write(root, *args, **kwargs)
            if Path(root).parent == self.b:
                for drive in [self.a, self.b]:
                    (drive / "A001/FIRST/take.wav").unlink()
            return path

        with patch.object(mhl, "write_mhl_v11", side_effect=lose_clip):
            events = self.command("offload", self.card, self.a, self.b, "--no-report",
                                  "--label", "A001", success=False)
        corrections = [e["withdrawn"] for e in events if "withdrawn" in e]
        self.assertEqual([c["outcome"] for c in corrections], ["verified", "failed"])
        self.assertEqual({c["root"] for c in corrections}, {str(self.a / "A001"), str(self.b / "A001")})
        self.assertEqual({c["status"] for c in corrections}, {"verified"})
        self.assertEqual({c["bytes"] for c in corrections}, {(self.card / "FIRST/take.wav").stat().st_size})
        self.assertFalse(events[-1]["ok"])

    def test_history_files_must_survive_the_last_manifest_write(self):
        write = mhl.write_mhl_v11

        def finish(root, *args, **kwargs):
            path = write(root, *args, **kwargs)
            if Path(root).parent == self.b:
                first = self.a / victim
                history = first / "ascmhl"
                if victim == "generation":
                    next(history.glob("*.mhl")).unlink()
                elif victim == "chain":
                    self.change(history / "ascmhl_chain.xml")
                else:
                    next(first.glob("*.mhl")).unlink()
            return path

        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(mhl, "write_mhl_v11", side_effect=finish):
            for victim in ("generation", "chain", "legacy"):
                with self.subTest(victim=victim):
                    result = self.copy(label=victim)
                    self.assertFalse(result.ok)
                    self.assertFalse(result.attestation()["safe_to_wipe_source"])
                    self.assertIn("checksum", " ".join(result.errors))
                    self.assertEqual(len(result.manifests), 2)
                    self.assertTrue(all(Path(p).is_relative_to(self.b) for p in result.manifests))

    def test_verify_must_finish_with_the_same_checksum_history(self):
        read = cli.hasher.hash_file_at

        def after_first_file(*args, **kwargs):
            digest = read(*args, **kwargs)
            if generation.exists():
                generation.unlink()
            return digest

        self.copy()
        roll = self.a / "A001"
        generation = next((roll / "ascmhl").glob("*.mhl"))
        with patch.object(cli.hasher, "hash_file_at", side_effect=after_first_file):
            result, status = cli.verify_folder(roll)
        self.assertEqual(status, 1, result)
        self.assertIn("changed", " ".join(result["chain_problems"]))

    def test_lost_copy_of_camera_history_blocks_clearance(self):
        self.command("offload", self.card, self.c, "--label", "CAM", "--no-report")
        shutil.copytree(self.c / "CAM/ascmhl", self.card / "ascmhl")
        write = mhl.write_mhl_v11

        def remove_camera_record(root, *args, **kwargs):
            if Path(root).parent == self.b:
                next((self.a / "A001/ascmhl_camera").glob("*.mhl")).unlink()
            return write(root, *args, **kwargs)

        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(mhl, "write_mhl_v11", side_effect=remove_camera_record):
            result = self.copy()
        self.assertTrue(result.camera_history_failed)
        self.assertFalse(result.attestation()["eligible_for_approval"])
        self.assertTrue(any("Camera checksum records" in message for message in result.warnings))

    def test_file_on_another_volume_cannot_count_for_the_destination(self):
        identify = engine._stat_identity

        def on_other_volume(name, leaf):
            info = identify(name, leaf)
            if name == "take.wav" and info:
                info["dev"] += 1
            return info

        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(engine, "_stat_identity", side_effect=on_other_volume):
            result = self.copy()
        self.assertFalse(result.attestation()["safe_to_wipe_source"])
        self.assertFalse(result.fully_verified)
        self.assertEqual(result.attestation()["distinct_physical_devices"], 0)

    @unittest.skipUnless(macio.IS_MACOS, "macOS cache")
    def test_cache_failure_holds_card_even_with_matching_checksums(self):
        with patch.object(engine, "_is_volume_root", return_value=True):
            for second in (False, True):
                with self.subTest(second=second), patch.object(macio, "setup_source_fd", return_value=False):
                    result = self.copy(label=f"cold{second}", source_reread=second)
                    self.assertTrue(result.fully_verified, result.errors)
                    att = result.attestation()
                    self.assertFalse(att["source_fd_nocache"])
                    self.assertTrue(att["verify_fd_nocache"])
                    self.assertFalse(att["eligible_for_approval"])
                    self.assertFalse(att["safe_to_wipe_source"])
                    self.assertIn("source read", " ".join(att["safe_to_wipe_blockers"]))
            with patch.object(macio, "_drop_cached", return_value=False):
                events = self.command("offload", self.card, self.a, self.b, "--label", "A001",
                                      "--no-report", "--gui-run-id", self.RUN)
                att = next(e for e in events if e["event"] == "attestation")
                self.assertFalse(att["source_fd_nocache"])
                self.assertFalse(att["verify_fd_nocache"])
                self.assertFalse(events[-1]["safe_to_wipe_source"])
                self.assertFalse(receipts.transfer("A001", self.RUN)["attestation"]["safe_to_wipe_source"])
                checked, = self.command("verify", self.a / "A001", success=False)
                self.assertEqual((checked["passed"], checked["unverifiable_count"]), (0, 2))
                self.assertFalse(checked["f_nocache"])
            self.command("verify", self.a / "A001")

    @unittest.skipUnless(macio.IS_MACOS, "macOS cache")
    def test_cold_reads_cover_top_ups_and_the_second_card_pass(self):
        self.held()
        real = macio.setup_source_fd
        seen = {}

        def second_read_fails(fd):
            ino = os.fstat(fd).st_ino
            seen[ino] = seen.get(ino, 0) + 1
            return real(fd) and seen[ino] == 1

        for overlap in ("0", "1"):
            seen.clear()
            with self.subTest(overlap=overlap), patch.dict(os.environ, DUMPTRUCK_OVERLAP_REREAD=overlap), \
                    patch.object(macio, "setup_source_fd", side_effect=second_read_fails):
                att = self.copy(reverify_existing=True).attestation()
                self.assertEqual(sorted(seen.values()), [2, 2])
                self.assertTrue(att["source_reread_consistent"])
                self.assertFalse(att["source_fd_nocache"])
                self.assertFalse(att["eligible_for_approval"])
        with patch.object(macio, "setup_source_fd", return_value=False):
            self.refuses("source read")

    def test_resume_counts_an_empty_clip_the_old_receipt_never_mentioned(self):
        (self.card / "FIRST/short.mov").touch()
        self.held()
        self.assertEqual(self.resume()[-1]["attestation"]["empty_clip_count"], 1)

    @patch.object(engine, "_is_volume_root", return_value=True)
    def test_a_share_that_stops_counting_does_not_send_a_second_clearance(self, _root):
        confirm = engine._ClearanceCheck.confirm

        def share_drops(check, result, ev):
            confirm(check, result, ev)
            result.physical_stores_by_root[str(self.c / "A001")] = frozenset(["A"])

        with patch.object(engine._ClearanceCheck, "confirm", share_drops):
            events = self.command("offload", self.card, self.a, self.b, self.c, "--label", "A001", "--no-report")
        proof, = [e for e in events if e["event"] == "attestation"]
        self.assertTrue(proof["safe_to_wipe_source"])
        self.assertEqual(proof["distinct_physical_devices"], 3)
        self.assertTrue(events[-1]["safe_to_clear"])
        self.assertEqual(events[-1]["distinct_physical_devices"], 2)

    def test_wrap_report_does_not_count_a_card_held_for_an_empty_clip(self):
        (self.card / "FIRST/short.mov").touch()
        with patch.object(engine, "_is_volume_root", return_value=True):
            result = self.copy()
        proof = result.attestation()
        self.assertTrue(proof["safe_to_wipe_source"])
        _, receipt = cli.report.build_report(result, proof, Mock(format_name="Camera", reel_name=None, format_id="camera"), {})
        wrap, _ = cli.report.build_wrap_report([receipt])
        self.assertIn("0 of 1", wrap)
        self.assertEqual(wrap.count("1 empty clip. Check with the camera team"), 2)
        self.assertNotIn("empty blocker list", wrap)
        self.assertNotIn("safe_to_wipe_source=true", wrap)
        receipt["attestation"]["safe_to_wipe_source"] = False
        wrap, _ = cli.report.build_wrap_report([receipt])
        self.assertIn("Recorded safe_to_wipe_source=false. 1 empty clip.", wrap)

    @patch.object(engine, "_is_volume_root", return_value=True)
    def test_empty_clip_report_keeps_the_card_without_changing_the_copy_proof(self, _root):
        (self.card / "FIRST/short.mov").touch()
        result = self.copy()
        proof = result.attestation()
        self.assertTrue(proof["safe_to_wipe_source"])
        self.assertEqual(proof["empty_clip_count"], 1)
        card = Mock(format_name="Camera", reel_name=None, format_id="camera")
        html, receipt = cli.report.build_report(result, proof, card, {})
        self.assertTrue(receipt["attestation"]["safe_to_wipe_source"])
        self.assertEqual(receipt["verdict"], "VERIFIED · KEEP CARD")
        self.assertNotIn("SAFE TO CLEAR", html)
        self.assertIn('class="badge warn">VERIFIED · KEEP CARD', html)
        self.assertIn("short.mov", html)

    @patch.object(engine, "_is_volume_root", return_value=True)
    def test_final_clearance_includes_media_checks_and_ignores_empty_sidecars(self, _root):
        (self.card / "FIRST/sidecar.xml").touch()
        for has_empty, label in ((False, "C001"), (True, "C002")):
            if has_empty:
                (self.card / "FIRST/short.mov").touch()
            events = self.command("offload", self.card, self.a, self.b, "--label", label, "--no-report")
            done = events[-1]
            self.assertEqual(done["event"], "offload_complete")
            self.assertTrue(done["fully_verified"])
            self.assertTrue(done["safe_to_wipe_source"])
            self.assertEqual(done["empty_clip_count"], int(has_empty))
            self.assertIs(done.get("safe_to_clear"), not has_empty)
            self.assertFalse(any("safe_to_clear" in event for event in events[:-1]))

    @patch.object(engine, "_is_volume_root", return_value=True)
    def test_empty_clip_terminal_summary_warns_even_when_copies_match(self, _root):
        (self.card / "FIRST/short.mov").touch()
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            status = cli.main(["offload", str(self.card), str(self.a), str(self.b),
                               "--label", "B001", "--no-report"])
        self.assertEqual(status, 0, buf.getvalue())
        self.assertIn("RESULT: FULLY VERIFIED", buf.getvalue())
        self.assertNotIn("SAFE TO WIPE SOURCE: yes", buf.getvalue())
        self.assertIn("SAFE TO WIPE SOURCE: NO", buf.getvalue())
        self.assertIn("1 empty clip", buf.getvalue())

    def test_report_phase_can_withdraw_but_never_grant_clearance(self):
        deliver = cli.report.write_receipts_and_report

        def while_delivering(*args, **kwargs):
            paths = deliver(*args, **kwargs)
            if victim == "card":
                self.change(self.card / "FIRST/take.wav")
            else:
                (self.a / victim / "SECOND/take.wav").unlink()
            return paths

        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(cli.report, "write_receipts_and_report", side_effect=while_delivering):
            for victim in ("card", "backup"):
                with self.subTest(victim=victim):
                    events = self.command("offload", self.card, self.a, self.b, "--no-report",
                                          "--label", victim, success=victim == "card")
                    proofs = [e for e in events if e["event"] == "attestation"]
                    self.assertEqual([p["safe_to_wipe_source"] for p in proofs], [True, False])
                    self.assertFalse(proofs[-1]["eligible_for_approval"])
                    self.assertEqual(events[-1]["event"], "offload_complete")
                    self.assertFalse(events[-1]["safe_to_wipe_source"])
                    self.assertEqual(events[-1]["fully_verified"], victim == "card")

    @unittest.skipUnless(macio.IS_MACOS, "macOS file notifications")
    def test_coarse_clock_watch_ignores_reads_and_catches_restored_times(self):
        path = self.card / "FIRST/take.wav"
        with patch.object(macio, "needs_write_watch", return_value=True), macio.WriteWatch() as watch:
            with path.open("rb") as f:
                watch.include(f.fileno())
                watch.track(f.fileno(), source=True)
                watch.track(f.fileno(), source=True)
                f.read()
            st = path.stat()
            os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))
            self.assertIsNone(watch.issue())
            self.change(path)
            self.assertEqual(watch.issue(), watch.SOURCE)
            self.assertEqual(watch.issue(), watch.SOURCE)

    @unittest.skipUnless(macio.IS_MACOS, "macOS cache eviction")
    def test_cache_eviction_rechecks_residency_once_and_never_assumes_success(self):
        path = self.card / "FIRST/take.wav"
        for states, expected in [([1, 0], True), ([1, 1], False), ([0], True)]:
            answers = iter(states)
            def residency(at, size, pages):
                pages[0] = next(answers)
                return 0

            with self.subTest(states=states), path.open("rb") as stream, \
                    patch.object(macio, "_mapping_libc") as mapping:
                libc = mapping.return_value
                libc.msync.return_value = 0
                libc.mincore.side_effect = residency
                self.assertEqual(macio._drop_cached(stream.fileno()), expected)
                self.assertEqual(libc.msync.call_count, len(states))
                self.assertEqual(libc.mincore.call_count, len(states))
                libc.munmap.assert_called_once()
        for failed in ("msync", "mincore"):
            with self.subTest(failed=failed), path.open("rb") as stream, \
                    patch.object(macio, "_mapping_libc") as mapping:
                libc = mapping.return_value
                libc.msync.return_value = libc.mincore.return_value = 0
                getattr(libc, failed).return_value = -1
                self.assertFalse(macio._drop_cached(stream.fileno()))
                libc.msync.assert_called_once()
                libc.munmap.assert_called_once()

    @unittest.skipUnless(macio.IS_MACOS, "macOS file notifications")
    def test_coarse_clock_watch_survives_sealing_and_reporting(self):
        self.enterContext(patch.object(macio, "needs_write_watch", return_value=True))
        self.enterContext(patch.object(engine, "_is_volume_root", return_value=True))
        deliver = cli.report.write_receipts_and_report

        def during_report(*args, **kwargs):
            paths = deliver(*args, **kwargs)
            self.change(victim)
            if label == "BOTH":
                self.change(self.card / "SECOND/take.wav")
            return paths

        # Leave the metadata check blind to the edit, as on exFAT.
        with patch.object(cli.report, "write_receipts_and_report", side_effect=during_report), \
                patch.object(engine, "_recheck_source"), patch.object(engine, "_drop_vanished_copies",
                                                                      return_value=False):
            for label, victim in (("SOURCE", self.card / "FIRST/take.wav"),
                                  ("COPY", self.a / "COPY/SECOND/take.wav"),
                                  ("BOTH", self.b / "BOTH/FIRST/take.wav")):
                with self.subTest(label=label):
                    rows = self.command("offload", self.card, self.a, self.b, "--label", label,
                                        "--no-report", success=label == "SOURCE")
                    self.assertEqual([e["safe_to_wipe_source"] for e in rows
                                      if e["event"] == "attestation"], [True, False])
                    self.assertFalse(rows[-1]["safe_to_wipe_source"])
                    self.assertEqual(rows[-1]["fully_verified"], label == "SOURCE")
                    final = [e for e in rows if e["event"] == "attestation"][-1]
                    self.assertEqual(final["source_grew_after_scan"], label != "COPY")
                    if label != "SOURCE":
                        # Both scratch destinations are on this one filesystem.
                        self.assertEqual(final["independently_verified_destinations"], 0)

    def test_write_alert_withdraws_only_the_affected_volume(self):
        roots = ["/a/card", "/b/card", "/c/card"]
        result = engine.OffloadResult("card", "/src", ["/a", "/b", "/c"])
        result.destination_identities = dict(zip(roots, [(-1, 1), (-1, 2), (2, 3)]))
        result.manifests = [root + "/card.mhl" for root in roots]
        for status in ("verified", "skipped", "trusted", "size-only"):
            result.files.append(engine.FileResult(status, 42, 0, skipped=status == "trusted",
                dest_status=dict.fromkeys(roots, status), dest_identity=dict.fromkeys(roots, {}),
                seal_identity=dict.fromkeys(roots, {})))
        watch = result.write_watch = macio.WriteWatch()
        watch.changed_devices.add(0xFFFFFFFF)
        with patch.object(watch, "issue", return_value=watch.COPY):
            events = []
            engine._check_writes(result, events.append)
        self.assertEqual([e.get("destination") for e in events if e["path"] == "(backup)"], roots[:2])
        self.assertEqual(result.identity_failed_roots, roots[:2])
        self.assertEqual(result.manifests, ["/c/card/card.mhl"])
        for row in result.files:
            self.assertFalse(row.skipped)
            self.assertEqual(list(row.dest_status.values()), ["failed", "failed", row.rel_path])
            self.assertEqual(list(row.dest_identity), ["/c/card"])
            self.assertEqual(list(row.seal_identity), ["/c/card"])
        # Another drive can change later, while reports are written.
        watch.changed_devices.add(2)
        with patch.object(watch, "issue", return_value=watch.COPY):
            engine._check_writes(result, events.append)
        self.assertEqual([e.get("destination") for e in events if e["path"] == "(backup)"], roots)
        self.assertEqual(result.errors, [watch.COPY])

    def test_drive_lost_before_sealing_is_named(self):
        root, events = str(self.a), []
        result = engine.OffloadResult("card", "/src", [root])
        engine._seal_manifests(result, [root], {}, {root: (-1, -1)}, events.append)
        self.assertEqual([(e["path"], e["destination"]) for e in events], [("(manifest)", root)])
        self.assertEqual(result.identity_failed_roots, [root])

    @unittest.skipUnless(macio.IS_MACOS, "macOS file notifications")
    def test_single_drive_rewrite_during_analysis_revises_receipt_and_history(self):
        self.enterContext(patch.object(macio, "needs_write_watch", return_value=True))
        self.enterContext(patch.object(cli.report, "_write_pdfs", return_value=None))
        root = self.a / "A001"

        def damage(*args, **kwargs):
            self.change(root / "FIRST/take.wav")
            return {}

        with patch.object(cli.media, "analyze_card", side_effect=damage) as analyze:
            events = self.command("offload", self.card, self.a, "--label", "A001", success=False)
        analyze.assert_called_once()
        self.assertEqual(events[-1]["invalidated_destinations"], [str(root)])
        self.assertEqual(sum(e.get("error") == macio.WriteWatch.COPY for e in events), 1)
        self.assertEqual([e["paths"] for e in events if e["event"] == "manifests_written"][-1], [])
        paths = next(e["receipt_paths"] for e in events if e["event"] == "report_written")
        self.assertTrue(paths)
        for path in paths:
            receipt = json.loads(Path(path).read_text())
            self.assertFalse(receipt["manifests"])
            self.assertEqual([r["outcome"] for r in receipt["files"]], ["failed", "failed"])
        dataset, = cli.identity.all_datasets()
        self.assertEqual(dataset["mounts"], 1)
        self.assertFalse(dataset["last_offload"]["fully_verified"])
        self.assertEqual(dataset["last_offload"]["files_copied"], 0)

    @unittest.skipUnless(macio.IS_MACOS, "macOS file notifications")
    def test_late_backup_write_after_card_warning_still_reaches_terminal(self):
        self.enterContext(patch.object(macio, "needs_write_watch", return_value=True))
        self.enterContext(patch.object(engine, "_is_volume_root", return_value=True))

        def edit_card(*args, **kwargs):
            self.change(self.card / "FIRST/take.wav")
            return {}

        def damage(*args, **kwargs):
            self.change(self.a / "A001/SECOND/take.wav")

        with patch.object(cli.media, "analyze_card", side_effect=edit_card), \
                patch.object(cli.report, "_write_pdfs", side_effect=damage):
            events = self.command("offload", self.card, self.a, "--label", "A001", success=False)
        self.assertEqual(events[-1]["invalidated_destinations"], [str(self.a / "A001")])
        self.assertFalse(events[-1]["ok"])
        self.assertFalse(events[-1]["safe_to_wipe_source"])
        self.assertTrue(any(e.get("message") == macio.WriteWatch.SOURCE for e in events))
        self.assertTrue(any(e.get("error") == macio.WriteWatch.COPY for e in events))

    @unittest.skipUnless(macio.IS_MACOS, "macOS file notifications")
    def test_rewrite_during_last_manifest_invalidates_receipt_rows(self):
        self.enterContext(patch.object(macio, "needs_write_watch", return_value=True))
        self.enterContext(patch.object(engine, "_is_volume_root", return_value=True))
        write = mhl.write_mhl_v11
        victim = self.a / "A001/FIRST/take.wav"

        def rewrite(root, *args, **kwargs):
            if Path(root) == self.b / "A001":
                self.change(victim)
            return write(root, *args, **kwargs)

        # Keep the stat check blind to the write, as on a coarse clock.
        with patch.object(mhl, "write_mhl_v11", side_effect=rewrite), \
                patch.object(engine, "_drop_vanished_copies", return_value=False):
            events = self.command("offload", self.card, self.a, self.b, "--label", "A001",
                                  "--no-report", success=False)
        self.assertFalse(events[-1]["safe_to_wipe_source"])
        self.assertTrue(any(e.get("error") == macio.WriteWatch.COPY for e in events))
        paths = next(e["receipt_paths"] for e in events if e["event"] == "report_written")
        self.assertTrue(paths)
        for path in paths:
            receipt = json.loads(Path(path).read_text())
            self.assertFalse(receipt["attestation"]["safe_to_wipe_source"])
            self.assertFalse(receipt["manifests"])
            self.assertEqual(len(receipt["files"]), 2)
            for row in receipt["files"]:
                self.assertEqual(row["outcome"], "failed")
                # Both test folders live on this one volume.
                self.assertEqual(list(row["status"].values()), ["failed", "failed"])

    @unittest.skipUnless(macio.IS_MACOS, "macOS file notifications")
    def test_watch_limit_keeps_copies_but_withholds_clearance(self):
        self.enterContext(patch.object(macio, "needs_write_watch", return_value=True))
        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(macio, "_watch_fd_limit", return_value=0):
            before = len(os.listdir("/dev/fd"))
            result = self.copy()
            self.assertTrue(result.fully_verified, result.errors)
            self.assertFalse(result.attestation()["eligible_for_approval"])
            self.assertIn(macio.WriteWatch.UNAVAILABLE, result.attestation()["safe_to_wipe_blockers"])
            summary, status = cli.verify_folder(self.a / "A001")
            self.assertEqual(status, 1)
            self.assertIn(macio.WriteWatch.UNAVAILABLE, summary["unverifiable"])
            self.assertLessEqual(len(os.listdir("/dev/fd")), before)
        self.command("verify", self.a / "A001")

    def test_watch_limit_follows_the_system(self):
        def limit(soft, hard, kernel, granted=None):
            now = [soft]

            def grant(_, wanted):
                now[0] = min(wanted[0], granted or wanted[0])

            with patch.object(macio, "_sysctl_int", side_effect=kernel.get), \
                    patch.object(macio.resource, "getrlimit", side_effect=lambda _: (now[0], hard)), \
                    patch.object(macio.resource, "setrlimit", side_effect=grant):
                return macio._watch_fd_limit()

        endless = macio.resource.RLIM_INFINITY
        kernel = {"kern.maxfilesperproc": 245760, "kern.maxvnodes": 263168}
        self.assertEqual(limit(256, endless, kernel), 131584 - 64)
        self.assertEqual(limit(256, endless, {**kernel, "kern.maxfilesperproc": 90000}), 90000 - 64)
        self.assertEqual(limit(256, 4096, kernel), 4096 - 64)
        self.assertEqual(limit(256, endless, kernel, granted=10240), 10240 - 64)
        self.assertEqual(limit(endless, endless, kernel), 131584 - 64)
        self.assertEqual(limit(256, endless, {"kern.maxvnodes": 263168}), 65536 - 64)
        if macio.IS_MACOS:
            self.assertGreater(macio._sysctl_int("kern.maxvnodes"), 0)
        self.assertIsNone(macio._sysctl_int("kern.dumptruck_no_such_setting"))

    @unittest.skipUnless(macio.IS_MACOS, "macOS file notifications")
    def test_coarse_clock_watch_covers_review_and_verify(self):
        self.enterContext(patch.object(macio, "needs_write_watch", return_value=True))
        self.held()
        self.assertTrue(self.resume()[-1]["attestation"]["eligible_for_approval"])
        with patch.object(review, "_still_the_same", return_value=True):
            self.refuses("backup file changed", during=lambda: self.change(self.b / "A001/FIRST/take.wav"))
        read = cli.hasher.hash_file_at

        def after_read(fd, name, *args, **kwargs):
            out = read(fd, name, *args, **kwargs)
            self.change(self.a / "A001" / name)
            return out

        with patch.object(cli.hasher, "hash_file_at", side_effect=after_read):
            info, status = cli.verify_folder(self.a / "A001")
        self.assertEqual(status, 1)
        self.assertIn(macio.WriteWatch.COPY, info["unverifiable"])

    def test_failed_media_probe_still_delivers_current_receipt(self):
        def during_probe(*args, **kwargs):
            (self.card / "late.wav").write_bytes(b"last take")
            raise OSError("probe stopped")

        with patch.object(engine, "_is_volume_root", return_value=True), \
                patch.object(cli.media, "analyze_card", side_effect=during_probe), \
                patch.object(cli.report, "_write_pdfs", return_value=None):
            events = self.command("offload", self.card, self.a, self.b, "--label", "A001",
                                  "--gui-run-id", self.RUN, "--hold-for-qc")
        self.assertTrue(any("probe stopped" in e.get("message", "") for e in events))
        report = next(e for e in events if e["event"] == "report_written")
        self.assertEqual(len(report["receipt_paths"]), 3)
        att = receipts.transfer("A001", self.RUN)["attestation"]
        self.assertTrue(att["source_grew_after_scan"])
        self.assertFalse(att["eligible_for_approval"])
        self.refuses("only approvals pending")

    def test_bad_report_metadata_still_returns_receipts_to_the_app(self):
        incomplete = {"FIRST/take.wav": {"probe": {"video": {"width": 1280}}}}
        with patch.object(cli.media, "analyze_card", return_value=incomplete):
            events = self.command("offload", self.card, self.a, self.b, "--label", "A001",
                                  "--gui-run-id", self.RUN)
        saved, = [e for e in events if e["event"] == "report_written"]
        self.assertEqual(saved["paths"], [])
        self.assertEqual(len(saved["receipt_paths"]), 3)
        self.assertIn("report_failed", [e["event"] for e in events])
        self.assertEqual(receipts.transfer("A001", self.RUN)["files_total"], 2)
        self.assertTrue(events[-1]["fully_verified"])

    def test_interrupted_receipt_is_never_published_or_left_as_a_partial(self):
        copy = shutil.copyfileobj
        interrupted = False

        def short_write(source, target, *args, **kwargs):
            nonlocal interrupted
            if not interrupted:
                interrupted = True
                target.write(source.read(12))
                raise OSError("disk full")
            return copy(source, target, *args, **kwargs)

        with patch.object(shutil, "copyfileobj", side_effect=short_write):
            events = self.command("offload", self.card, self.a, self.b, "--label", "A001",
                                  "--gui-run-id", self.RUN, "--no-report")
        saved, = [e for e in events if e["event"] == "report_written"]
        self.assertEqual(len(saved["receipt_paths"]), 2)
        self.assertEqual(list((self.a / "Reports/A001").iterdir()), [])
        self.assertIn("disk full", str(events))
        self.assertEqual(receipts.transfer("A001", self.RUN)["files_total"], 2)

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

    @unittest.skipUnless(macio.IS_MACOS, "macOS system directory aliases")
    def test_repair_accepts_mac_tmp_alias_but_refuses_nested_links(self):
        self.copy()
        target = self.a / "A001"
        broken = target / "FIRST/take.wav"
        self.change(broken)
        token = self.audit(target)[0]["confirmation"]
        with tempfile.TemporaryDirectory(dir="/tmp") as folder:
            root = Path(folder)
            donor = root / "Backup" / "A001"
            shutil.copytree(self.b / "A001", donor)
            (root / "Link").symlink_to(donor.parent, target_is_directory=True)
            with self.assertRaises(OSError):
                self.repair(target, root / "Link" / donor.name, token)
            checked = []

            def record(event, **fields):
                if event == "roll":
                    checked.append(fields["path"])

            maintenance.repair(target, donor, record, confirmed=token)
            self.assertEqual(checked, [str(target), str(target)])
            self.assertEqual(broken.read_bytes(), (self.card / "FIRST/take.wav").read_bytes())
            self.assertTrue(self.audit(root / "Backup", success=True))

    def test_repair_retries_partial_writes_and_never_publishes_a_short_copy(self):
        self.copy()
        roll = self.a / "A001"
        rel = "FIRST/take.wav"  # 7,200 bytes, a partial final block on HFS+
        broken = roll / rel
        self.change(broken)
        old = broken.read_bytes()
        token = self.audit(roll)[0]["confirmation"]
        direct = os.write
        with patch.object(os, "write", return_value=0):
            with self.assertRaisesRegex(OSError, "zero-length write"):
                self.repair(roll, self.b / "A001", token)
        self.assertEqual(broken.read_bytes(), old)
        token = self.audit(roll)[0]["confirmation"]
        with patch.object(os, "write", side_effect=lambda fd, data: direct(fd, data[:4096])) as short:
            folder = self.repair(roll, self.b / "A001", token)
        self.assertGreaterEqual(short.call_count, 2)
        self.assertEqual((Path(folder) / rel).read_bytes(), old)
        self.assertEqual(broken.read_bytes(), (self.card / rel).read_bytes())
        self.assertTrue(self.audit(roll, success=True))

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

    @unittest.skipUnless(macio.IS_MACOS, "macOS file replacement")
    def test_exclusive_repair_preserves_the_original_without_swap(self):
        self.copy()
        roll = self.a / "A001"
        broken = roll / "FIRST/take.wav"
        self.change(broken)
        damaged = broken.read_bytes()
        token = self.audit(roll)[0]["confirmation"]
        rename = engine._libc.renameatx_np

        def no_swap(src, old, dst, new, flags):
            if flags == 0x2:
                ctypes.set_errno(errno.ENOTSUP)
                return -1
            self.assertEqual(flags, engine._RENAME_EXCL)
            return rename(src, old, dst, new, flags)

        with patch.object(engine._libc, "renameatx_np", side_effect=no_swap):
            saved = self.repair(roll, self.b / "A001", token)
        self.assertEqual((Path(saved) / "FIRST/take.wav").read_bytes(), damaged)
        self.assertEqual(broken.read_bytes(), (self.card / "FIRST/take.wav").read_bytes())

    @unittest.skipUnless(macio.IS_MACOS, "macOS file replacement")
    def test_exclusive_repair_rolls_back_without_clobbering_a_late_file(self):
        move = maintenance._move_exclusive
        for collision in (False, True):
            with self.subTest(collision=collision), maintenance.directory(self.a) as src, \
                    maintenance.directory(self.b) as dst:
                name = f"take-{collision}.wav"
                backup, target = self.a / name, self.b / name
                backup.write_bytes(b"good")
                target.write_bytes(b"damaged")

                def interrupt(s, old, d, new):
                    if old.startswith("Verified replacement "):
                        if collision:
                            target.write_bytes(b"late")
                        else:
                            raise OSError(errno.EIO, "interrupted")
                    move(s, old, d, new)

                with patch.object(maintenance, "_move_exclusive", side_effect=interrupt), \
                        self.assertRaises(RuntimeError if collision else OSError):
                    maintenance._restore_without_swap(
                        src, dst, name, name, cli.hasher.file_identity(target.stat()),
                        cli.hasher.file_identity(backup.stat()))
                self.assertEqual(target.read_bytes(), b"late" if collision else b"damaged")
                if collision:
                    self.assertEqual(backup.read_bytes(), b"damaged")
                self.assertTrue(any(p.read_bytes() == b"good"
                                    for p in self.a.glob("Verified replacement *")))

    @unittest.skipUnless(macio.IS_MACOS, "macOS FAT drivers")
    def test_fat_audit_explains_fresh_copy_before_any_repair_writes(self):
        self.copy()
        roll = self.a / "A001"
        self.change(roll / "FIRST/take.wav")
        before = self.tree(self.a)
        token = self.audit(roll)[0]["confirmation"]
        with patch.object(macio, "describe_volume", return_value=("/Volumes/D", "exfat", True, "")):
            row, = self.audit(roll)
            self.assertIsNone(row["confirmation"])
            self.assertIn("fresh copy", row["repair_unavailable"])
            with self.assertRaisesRegex(RuntimeError, "fresh copy"):
                self.repair(roll, self.b / "A001", token)
        self.assertEqual(self.tree(self.a), before)

    @unittest.skipUnless(macio.IS_MACOS, "macOS cache")
    def test_repair_requires_an_uncached_replacement_before_swapping(self):
        self.copy()
        roll = self.a / "A001"
        broken = roll / "FIRST/take.wav"
        self.change(broken)
        original = broken.read_bytes()
        data, = self.audit(roll)
        stage = maintenance._stage

        def cached_replacement(*args):
            with patch.object(macio, "setup_copy_read_fd", return_value=False):
                return stage(*args)

        with patch.object(maintenance, "_stage", side_effect=cached_replacement), \
                self.assertRaisesRegex(RuntimeError, "read the replacement"):
            self.repair(roll, self.b / "A001", data["confirmation"])
        self.assertEqual(broken.read_bytes(), original)
        self.command("verify", self.b / "A001")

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
        before = self.tree(target)
        with self.assertRaisesRegex(RuntimeError, "SECOND/take.wav on the backup .* Choose another copy"):
            self.repair(target, self.b / "A001", self.audit(target)[0]["confirmation"])
        # The bad donor is reported too: another job may have cleared on it.
        token, events = self.audit(target)[0]["confirmation"], []
        with self.assertRaises(RuntimeError):
            maintenance.repair(target, self.b / "A001", confirmed=token,
                               notify=lambda event, **fields: events.append((event, fields)))
        donor, = [f["summary"] for e, f in events if e == "roll" and f["path"] == str(self.b / "A001")]
        self.assertEqual((donor["failed_count"], donor["missing_count"]), (1, 0))
        self.assertEqual(self.tree(target), before)
        # The bad replacement does not stay behind as a recovered original.
        self.assertEqual(list(self.a.glob("Recovered originals */SECOND/*")), [])
        (self.b / "A001/SECOND/take.wav").unlink()
        with self.assertRaisesRegex(RuntimeError, "Could not read SECOND/take.wav on the backup"):
            self.repair(target, self.b / "A001", self.audit(target)[0]["confirmation"])
        self.assertEqual(self.tree(target), before)

    def test_a_failed_repair_leaves_no_donor_files_behind(self):
        self.copy()
        target, donor = self.a / "A001", self.b / "A001"
        for name in ("FIRST/take.wav", "SECOND/take.wav"):
            self.change(target / name)
        token = self.audit(target)[0]["confirmation"]
        self.change(donor / "SECOND/take.wav")
        with self.assertRaisesRegex(RuntimeError, "SECOND/take.wav on the backup"):
            self.repair(target, donor, token)
        self.assertEqual([p for p in self.a.glob("Recovered originals */**/*") if p.is_file()], [])

    def test_two_damaged_copies_can_repair_each_other(self):
        self.copy()
        first, second = self.a / "A001", self.b / "A001"
        self.change(first / "FIRST/take.wav")
        self.change(second / "SECOND/take.wav")
        for target, donor in ((first, second), (second, first)):
            self.repair(target, donor, self.audit(target)[0]["confirmation"])
            self.audit(target, success=True)

    def test_audit_and_repair_report_bytes_inside_a_roll(self):
        self.copy()
        target = self.a / "A001"
        self.change(target / "FIRST/take.wav")
        clock = itertools.count()
        events = []

        def note(event, **fields):
            events.append((event, fields))

        def moving():
            return [f for e, f in events if e == "progress" and "bytes" in f]

        with patch.object(maintenance.time, "monotonic", side_effect=lambda: next(clock)):
            maintenance.audit(target, note)
            token = next(f for e, f in events if e == "roll")["confirmation"]
            total = sum(p.stat().st_size for p in self.card.rglob("*.wav"))
            self.assertEqual({(f["index"], f["total"], f["path"], f["bytes"]) for f in moving()},
                             {(1, 1, str(target), total)})
            self.assertEqual(moving()[-1]["done"], total)
            events.clear()
            maintenance.repair(target, self.b / "A001", note, confirmed=token)
        self.assertEqual({(f["index"], f["total"]) for f in moving()}, {(1, 2), (2, 2)})
        # Within one second nothing repeats, and a failing callback changes no result.
        events.clear()
        with patch.object(maintenance.time, "monotonic", return_value=0):
            maintenance.audit(target, note)
        self.assertEqual(moving(), [])
        summary, status = cli.verify_folder(target, progress=Mock(side_effect=OSError("pipe closed")))
        self.assertEqual((status, summary["passed"], summary["unverifiable"]), (0, 2, []))

    def test_drive_skips_symlinks_and_reports_bad_chain(self):
        self.copy()
        (self.a / "Link").symlink_to(self.b)
        rows = self.audit(self.a)
        self.assertEqual(len(rows), 1)
        (self.a / "A001/ascmhl/ascmhl_chain.xml").unlink()
        bad, = self.audit(self.a)
        self.assertIsNone(bad["confirmation"])
        self.assertTrue(bad["summary"]["chain_problems_count"])

    # A review that was waiting for sign-off when the app quit.

    RUN = "7c0ffee0-1111-4222-8333-444455556666"

    def held(self, *extra, rules=("--hold-for-qc", "--hold-for-editorial")):
        self.enterContext(patch.object(engine, "_is_volume_root", return_value=True))
        return self.command("offload", self.card, self.a, self.b, "--label", "A001", "--no-report",
                            "--gui-run-id", self.RUN, *rules, *extra)

    def resume(self, during=None, run=None):
        """The events of one recheck. `during` runs after the last file is read."""
        events = []

        def note(event, **fields):
            if event == "progress" and during and fields["done"] == fields["total"]:
                during()
            events.append(dict(event=event, **fields))
        review.review(run or self.RUN, "A001", str(self.card), notify=note)
        return events

    def refuses(self, words, **kwargs):
        with self.assertRaisesRegex(review.Refused, words) as caught:
            self.resume(**kwargs)
        return caught.exception

    @staticmethod
    def tree(root):
        return {str(p): (p.stat().st_mtime_ns, p.stat().st_ino, p.is_file() and p.read_bytes())
                for p in root.rglob("*")}

    def test_resume_proves_card_and_copies_without_writing(self):
        self.held()
        roots = [self.card, self.a, self.b]
        before = [self.tree(r) for r in roots]
        events = self.resume()
        self.assertEqual([self.tree(r) for r in roots], before)
        done, files = events[-1], [e for e in events if e["event"] == "file"]
        self.assertEqual((done["event"], done["run_id"], done["files"]), ("complete", self.RUN, 2))
        proof = done["attestation"]
        self.assertTrue(proof["eligible_for_approval"])
        # The engine never clears the card. Both sign-offs are still needed.
        self.assertFalse(proof["safe_to_wipe_source"])
        self.assertEqual(len(proof["safe_to_wipe_blockers"]), 2)
        self.assertEqual(proof["distinct_physical_devices"], 2)
        for event in files:
            for root in (self.a, self.b):
                st = (root / "A001" / event["path"]).stat()
                self.assertEqual(event["identity"][str(root / "A001")]["ino"], st.st_ino)
        self.assertEqual({e["path"] for e in files}, {"FIRST/take.wav", "SECOND/take.wav"})
        self.assertEqual(self.resume()[-1]["files"], 2)

    def test_resume_refuses_a_changed_copy_and_names_the_folder(self):
        self.held()
        self.change(self.b / "A001/SECOND/take.wav")  # same size, same date
        error = self.refuses("no longer matches")
        self.assertEqual((error.folder, error.missing), (str(self.b / "A001"), False))
        (self.b / "A001/SECOND/take.wav").unlink()
        error = self.refuses("is missing from")
        self.assertEqual((error.folder, error.missing), (str(self.b / "A001"), True))

    def test_resume_refuses_a_changed_card(self):
        self.held()
        self.change(self.card / "FIRST/take.wav")
        self.assertIsNone(self.refuses("the card no longer matches").folder)

    def test_resume_refuses_another_card_or_added_footage(self):
        self.held()
        (self.card / "THIRD.wav").write_bytes(b"new take")
        self.refuses("did not copy: THIRD.wav")
        (self.card / "FIRST/take.wav").unlink()
        self.refuses("another card with the same name")
        (self.card / "THIRD.wav").unlink()
        self.refuses("missing files that were offloaded")
        (self.card / "FIRST/take.wav").write_bytes(b"reshot")
        self.refuses("changed size")
        # The same names and sizes from a different shoot.
        (self.card / "FIRST/take.wav").write_bytes(b"OTHER\0" * 1200)
        self.refuses("the card no longer matches")
        (self.card / "LINK").symlink_to(self.a)
        self.refuses("cannot be copied")

    def test_resume_refuses_changes_made_during_the_check(self):
        self.held()
        late = self.card / "LATE.wav"
        self.refuses("did not copy", during=lambda: late.write_bytes(b"x"))
        late.unlink()
        for target in (self.card, self.a / "A001"):
            clip = target / "FIRST/take.wav"
            self.refuses("changed", during=lambda clip=clip: self.change(clip))
            clip.write_bytes(b"FIRST\0" * 1200)
        lane, moved = self.b / "A001", self.b / "gone"

        def swap():
            lane.rename(moved)
            shutil.copytree(moved, lane)
        self.refuses("changed or disconnected", during=swap)

    def test_resume_refuses_missing_or_dependent_drives(self):
        self.held()
        away = self.home / "Away"
        self.b.rename(away)
        self.refuses("not available")
        self.b.symlink_to(away)
        self.refuses("link to another folder")
        self.b.unlink()
        away.rename(self.b)
        # Both copies on one disk, on the card's disk, or on an unknown one.
        read = patch.object(review._Reader, "run", side_effect=AssertionError("read first"))
        for stores in (lambda p: frozenset(["one" if "Card" not in str(p) else "card"]),
                       lambda p: frozenset(["card" if "/A" in str(p) or "Card" in str(p) else "b"]),
                       lambda p: macio.UNKNOWN_DEVICE):
            with patch.object(macio, "physical_stores", stores), read:
                self.refuses("2 separate drives|2\\+ required")
        with patch.object(engine, "_is_volume_root", return_value=False), read:
            self.refuses("selected folder")

    def test_resume_requires_intact_checksum_files_through_the_last_read(self):
        self.held()
        generation = next((self.a / "A001/ascmhl").glob("*.mhl"))
        self.refuses("checksum history changed", during=generation.unlink)
        self.refuses("Cannot confirm the checksum history")

    def test_resume_refuses_footage_from_another_drive_or_a_shared_name(self):
        self.held()
        done = self.resume()[-1]
        self.assertEqual(done["bytes"], sum(p.stat().st_size for p in self.card.rglob("*.wav")))
        st = (self.b / "A001").stat()
        self.assertEqual(done["folders"][str(self.b / "A001")], f"{st.st_dev}:{st.st_ino}")
        real = review.hasher.hash_file_at

        def mounted(fd, name, *args, **kwargs):
            hashes, cold, identity = real(fd, name, *args, **kwargs)
            return hashes, cold, (identity[0] + (name == "SECOND/take.wav"), *identity[1:])
        with patch.object(review.hasher, "hash_file_at", mounted):
            self.refuses("different drive")
        with self.assertRaisesRegex(review.Refused, "same name"):
            review._check_names({str(self.a): {"a.xml": "x.xml", "b.xml": "x.xml"}})

    def test_resume_needs_this_runs_own_eligible_receipt(self):
        self.held()
        self.refuses("no longer has the receipt", run="7c0ffee0-0000-4222-8333-444455556666")
        path, = receipts.local_receipts("A001")
        good = json.loads(path.read_text())
        for edit in (lambda r: r["attestation"].update(eligible_for_approval=False),
                     lambda r: r["attestation"].update(source_scope="folder"),
                     lambda r: r.update(errors=["one clip failed"]),
                     lambda r: r.update(secondary_of=self.RUN)):
            bad = json.loads(json.dumps(good))
            edit(bad)
            path.write_text(json.dumps(bad))
            self.refuses("did not end with only approvals pending")
        bad = json.loads(json.dumps(good))
        bad["files"][0]["status"][str(self.b / "A001")] = "trusted"
        path.write_text(json.dumps(bad))
        self.refuses("complete verified copy on every drive")
        path.unlink()
        self.refuses("no longer has the receipt")

    def test_resume_reads_numbered_copies_and_waits_for_other_offloads(self):
        # The camera reused a clip name, so the new take sits beside the old.
        self.command("offload", self.card, self.a, self.b, "--label", "A001", "--no-report")
        (self.card / "FIRST/take.wav").write_bytes(b"a later take of the same name")
        self.held("--force-label", "--reverify-existing")
        files = {e["path"]: e for e in self.resume() if e["event"] == "file"}
        name = files["FIRST/take.wav"]["saved_as"][str(self.a / "A001")]
        self.assertEqual(name, "FIRST/take_2.wav")
        lock = os.open(self.a / "A001" / engine.JOB_LOCK_NAME, os.O_RDWR)
        self.addCleanup(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX)
        self.refuses("Another offload is writing")

    def test_resume_checks_the_cameras_own_checksum_records(self):
        self.command("offload", self.card, self.c, "--label", "CAM", "--no-report")
        shutil.copytree(self.c / "CAM/ascmhl", self.card / "ascmhl")
        self.held()
        self.assertEqual(self.resume()[-1]["event"], "complete")
        (self.card / "ascmhl/.DS_Store").write_bytes(b"Finder")
        self.assertEqual(self.resume()[-1]["event"], "complete")
        record = next((self.b / "A001/ascmhl_camera").glob("*.mhl"))
        self.change(record)
        self.refuses("own checksum records")
        shutil.rmtree(self.card / "ascmhl")
        self.refuses("own checksum records")

    def test_resume_command_reports_damage_and_stops_on_a_read_error(self):
        self.held()
        out, err = io.StringIO(), io.StringIO()
        args = ["review", str(self.card), "--run", self.RUN, "--label", "A001"]
        self.change(self.a / "A001/FIRST/take.wav")
        with patch("sys.argv", args), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            self.assertEqual(review.main(), 1)
        last = json.loads(out.getvalue().splitlines()[-1])
        self.assertEqual((last["event"], last["folder"]), ("damaged", str(self.a / "A001")))
        self.assertIn("no longer matches", err.getvalue())
        with patch.object(review.hasher, "hash_file_at", side_effect=OSError(5, "Input/output error")):
            self.assertIsNone(self.refuses("could not be read").folder)


if __name__ == "__main__":
    unittest.main()

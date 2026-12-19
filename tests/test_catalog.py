"""Catalog and archive workflows on small, generated takes."""

from contextlib import closing, redirect_stdout
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4
import wave

from dumptruck import catalog, cli, qc, receipts


class CatalogTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.enterContext(patch.dict(os.environ, DUMPTRUCK_HOME=str(self.base / "Library")))
        self.card, self.a, self.b, self.c = [self.base / name for name in ("Card", "A", "B", "C")]
        for path in (self.card, self.a, self.b, self.c):
            path.mkdir()
        with wave.open(str(self.card / "Mic 1.wav"), "wb") as stream:
            stream.setparams((1, 2, 48000, 0, "NONE", "uncompressed"))
            stream.writeframes(b"\0\0" * 48000)
        self.db = self.enterContext(closing(catalog.connect()))

    def transfer(self, source, destination, label="S001", day="2026-10-03", *flags, expect=True):
        run = str(uuid4())
        arguments = ["offload", str(source), str(destination), "--label", label,
                     "--gui-run-id", run.upper(), "--project", "West End",
                     "--shoot-day", day, "--no-report", "--json", *flags]
        out = io.StringIO()
        with redirect_stdout(out):
            status = cli.main(arguments)
        events = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual(status == 0, expect, events[-3:])
        if expect:
            self.assertTrue(events[-1]["fully_verified"])
            self.assertFalse(events[-1]["safe_to_wipe_source"])
        return run

    def test_cross_day_search_copy_locations_and_notes_offline(self):
        run = self.transfer(self.card, self.a)
        self.transfer(self.card, self.b, "S002", "2026-10-04")
        self.assertEqual(catalog.refresh(self.db), 0)
        self.assertEqual(catalog.search(self.db, "west END")["total"], 2)
        self.assertEqual(catalog.search(self.db, "2026-10-04")["total"], 1)
        clip, = catalog.search(self.db, run=run.upper())["rows"]
        self.assertEqual(clip["relative"], "Mic 1.wav")
        detail = catalog.detail(self.db, clip["id"])
        self.assertEqual(len(detail["copies"]), 2)
        self.assertTrue(all(c["online"] for c in detail["copies"]))
        catalog.annotate(self.db, clip["id"], True, "Boom noise at the tail")
        self.b.rename(self.base / "Disconnected")
        self.assertEqual(catalog.refresh(self.db), 0)
        with closing(catalog.connect()) as reopened:
            self.assertEqual(catalog.search(reopened, "noise", flagged=True)["total"], 1)
            copies = catalog.detail(reopened, clip["id"])["copies"]
            self.assertEqual(sum(c["online"] for c in copies), 1)
            self.assertTrue(any(c["path"].endswith("/B/S002/Mic 1.wav") for c in copies))

    def test_receipt_records_numbered_filename_and_bad_receipts_are_visible(self):
        root = self.a / "S001"
        root.mkdir()
        (root / "Mic 1.wav").write_bytes(b"different take")
        run = self.transfer(self.card, self.a)
        folder = receipts.home() / "reports/S001"
        (folder / "broken.receipt.json").write_text("incomplete")
        self.assertEqual(catalog.refresh(self.db), 1)
        clip, = catalog.search(self.db, run=run)["rows"]
        record, = catalog.detail(self.db, clip["id"])["copies"]
        self.assertTrue(record["path"].endswith("Mic 1_2.wav"), record)
        self.assertTrue(record["online"])

    def test_parent_receipt_matches_one_specific_source(self):
        run = self.transfer(self.card, self.a)
        original = receipts.original_files(str(self.a / "S001"), "S001", run)
        self.assertEqual(original["Mic 1.wav"][0], 96044)
        with self.assertRaises(ValueError):
            receipts.original_files(str(self.b / "S001"), "S001", run)
        with self.assertRaises(ValueError):
            receipts.original_files(str(self.a / "S001"), "S001", str(uuid4()))

    def test_archive_carries_original_checksums_to_an_offline_location(self):
        run = self.transfer(self.card, self.a)
        source = self.a / "S001"
        flag = "--secondary-of=" + run.upper()
        archive = self.transfer(source, self.b, "S001", "2026-10-03", flag)
        self.assertEqual(cli.verify_folder(str(self.b / "S001"))[1], 0)
        self.assertEqual(catalog.refresh(self.db), 0)
        row, = catalog.search(self.db, run=archive)["rows"]
        self.assertTrue(row["secondary"])
        self.assertEqual(len(catalog.detail(self.db, row["id"])["copies"]), 2)
        self.transfer(source, self.b, "S001", "2026-10-03", flag, expect=False)
        self.transfer(source, self.c, "S001", "2026-10-03", flag, "--fast", expect=False)
        (source / "Mic 1.wav").write_bytes(b"incomplete")
        self.transfer(source, self.c, "S001", "2026-10-03", flag, expect=False)
        self.assertFalse((self.c / "S001").exists())

    def test_archive_preserves_both_versions_of_a_rewritten_camera_index(self):
        index = self.card / "INDEX.XML"
        index.write_bytes(b"morning")
        first = self.transfer(self.card, self.a)
        index.write_bytes(b"morning and afternoon")
        run = self.transfer(self.card, self.a, "S001", "2026-10-03", "--reverify-existing")
        source = self.a / "S001"
        self.transfer(source, self.c, "S001", "2026-10-03", "--secondary-of=" + first, expect=False)
        self.transfer(source, self.b, "S001", "2026-10-03", "--secondary-of=" + run)
        self.assertEqual((self.b / "S001/INDEX.XML").read_bytes(), b"morning")
        self.assertEqual((self.b / "S001/INDEX_2.XML").read_bytes(), index.read_bytes())
        self.assertEqual(cli.verify_folder(str(self.b / "S001"))[1], 0)

    def test_qc_checks_the_exact_selected_copy_even_when_original_hashes_match(self):
        shutil.copyfile(self.card / "Mic 1.wav", self.card / "Mic 2.wav")
        run = self.transfer(self.card, self.a)
        catalog.refresh(self.db)
        first, _ = catalog.search(self.db, run=run)["rows"]
        duplicate = self.a / "S001/Mic 2.wav"
        duplicate.write_bytes(b"short")
        events = []
        result, = qc.scan(self.db, run, str(duplicate.parent), clip=first["id"],
                          selected_path=str(duplicate), notify=lambda e, msg: events.append((e, msg)))
        self.assertEqual(result.path, str(duplicate))
        self.assertEqual(result.status, "Check")
        self.assertIn(("mismatch", "Mic 2.wav"), events)
        missing, = qc.scan(self.db, run, str(duplicate.parent), clip=first["id"],
                           selected_path=str(self.card / "Mic 1.wav"))
        self.assertEqual(missing.status, "Offline")

    @unittest.skipUnless(shutil.which("ffprobe") and shutil.which("ffmpeg"), "media tools required")
    def test_sound_picture_rate_timecode_and_partial_clip(self):
        video = self.card / "A001_C001.mov"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                        "color=size=64x64:duration=1:rate=24", "-f", "lavfi", "-i",
                        "sine=duration=1", "-timecode", "01:00:00:00", "-c:v", "mpeg4",
                        "-c:a", "pcm_s16le", str(video)], check=True)
        (self.card / "partial.mov").write_bytes(video.read_bytes()[:2048])
        (self.card / "CAM_001.R3D").write_bytes(b"example")
        (self.card / "CAM_003.R3D").write_bytes(b"example")
        run = self.transfer(self.card, self.a)
        catalog.refresh(self.db)
        root = str(self.a / "S001")
        results = {r.name: r for r in qc.scan(self.db, run, root, expected_fps=24)}
        self.assertEqual(results["Mic 1.wav"].status, "Passed", results)
        movie = results["A001_C001.mov"]
        self.assertEqual(movie.status, "Passed", movie)
        self.assertEqual(movie.frames, 24)
        self.assertEqual(movie.probe["timecode"], "01:00:00:00")
        self.assertEqual(results["partial.mov"].status, "Untested")
        self.assertEqual(results["CAM_001.R3D"].status, "Untested")
        self.assertIn("Missing segment", str(results["CAM_003.R3D"].findings))
        self.assertEqual(catalog.search(self.db, issues=True)["total"], 3)
        catalog.annotate(self.db, movie.uid, True, "First setup")
        odd, = qc.scan(self.db, run, root, clip=movie.uid, expected_fps=25)
        self.assertEqual(odd.status, "Check")
        self.assertFalse(odd.mismatch)
        self.assertIn("25 fps", str(odd.findings))
        saved = catalog.detail(self.db, movie.uid)
        self.assertEqual(saved["notes"], "First setup")
        self.assertTrue(saved["clip"]["flagged"])
        self.assertEqual(catalog.search(self.db, "01:00:00:00")["total"], 1)
        (Path(root) / "A001_C001.mov").write_bytes(b"partial")
        changed, = qc.scan(self.db, run, root, clip=movie.uid)
        self.assertIn("original receipt", str(changed.findings))

    def test_continuity_ignores_unrelated_takes_and_handles_midnight(self):
        self.assertTrue(qc._tc_follows("23:59:59:23", "00:00:00:00", 1, 24))
        self.assertTrue(qc._tc_follows("00:00:59;29", "00:01:00;02", 1, 29.97))
        self.assertIsNone(qc.timecode_frames("00:01:00;00", 29.97))
        self.assertIsNone(qc.sequence("A004C007.mov"))
        first, second = [qc.Result(str(i), f"GX0{i}0001.MP4", "",
                        {"video": {"fps": 24}, "timecode": f"01:00:0{i}:00"}, [], "Passed", 12)
                         for i in (1, 2)]
        qc.continuity([first, second])
        self.assertIn("Timecode", str(second.findings))
        stream = qc.StreamCheck()
        for stamp in ("0", "0.04", "0.12"):
            stream.frame({"best_effort_timestamp_time": stamp, "duration_time": "0.04"}, 25)
        self.assertEqual(stream.gaps, 1)


if __name__ == "__main__":
    unittest.main()

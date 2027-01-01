"""Catalog and archive workflows on small, generated takes."""

from contextlib import closing, redirect_stdout
import io
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
from uuid import uuid4
import wave

from dumptruck import catalog, cli, engine, macio, media, qc, receipts, reread


def make_prores(path, *extra):
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                    "testsrc2=size=1280x720:rate=24000/1001:duration=2,noise=alls=12:allf=t",
                    "-timecode", "01:00:00:00", "-c:v", "prores_ks", "-profile:v", "1",
                    *extra, str(path)], check=True)


def damage_prores(path, frames):
    """Zero 32 bytes inside one slice of each frame.

    The frame and slice sizes stay valid. FFmpeg's decoder accepts the result
    and Apple's refuses it, like the camera clip in public issue 1.
    """
    packets = json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries", "packet=pos",
         "-of", "json", str(path)]))["packets"]
    data = bytearray(path.read_bytes())

    def number(at):
        return int.from_bytes(data[at:at + 2], "big")

    for frame in frames:
        start = int(packets[frame]["pos"])
        assert data[start + 4:start + 8] == b"icpf"
        picture = start + 8 + number(start + 8)
        table = picture + (data[picture] >> 3)
        slices = number(picture + 5)
        middle = table + 2 * slices + sum(number(table + 2 * i) for i in range(slices // 2))
        coefficients = middle + (data[middle] >> 3)
        data[coefficients + 8:coefficients + 40] = bytes(32)
    path.write_bytes(data)


def setUpModule():
    """Test the checker built from this source, not one left in a build folder."""
    if not shutil.which("cc"):
        return
    folder = tempfile.TemporaryDirectory()
    unittest.addModuleCleanup(folder.cleanup)
    source = Path(__file__).resolve().parent.parent / "DumptruckApp/Sources/ProResCheck/main.c"
    subprocess.run(["cc", "-O2", "-o", str(Path(folder.name) / "prores-check"), str(source)], check=True)
    path = patch.dict(os.environ, PATH=folder.name + os.pathsep + os.environ["PATH"])
    path.start()
    unittest.addModuleCleanup(path.stop)


def apple_decodes_prores():
    if not (shutil.which("ffprobe") and shutil.which("ffmpeg")):
        return False
    with tempfile.TemporaryDirectory() as folder:
        clip = Path(folder) / "probe.mov"
        make_prores(clip)
        return qc._apple_pass(str(clip), 0) is not None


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

    def transfer(self, source, destination, label="S001", day="2026-10-03", *flags, expect=True, project="West End"):
        run = str(uuid4())
        arguments = ["offload", str(source), str(destination), "--label", label,
                     "--gui-run-id", run.upper(), "--project", project,
                     "--shoot-day", day, "--no-report", "--json", *flags]
        out = io.StringIO()
        with redirect_stdout(out):
            status = cli.main(arguments)
        events = self.events = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual(status == 0, expect, events[-3:])
        if expect:
            self.assertTrue(events[-1]["fully_verified"])
            self.assertFalse(events[-1]["safe_to_wipe_source"])
        return run

    def test_project_and_day_scope_names_counts_and_edits(self):
        run = self.transfer(self.card, self.a)
        self.transfer(self.card, self.b, "S002", "2026-10-04")
        self.transfer(self.card, self.c, project="West End pickup")
        self.assertEqual(catalog.refresh(self.db), 0)
        self.assertEqual(catalog.search(self.db, "Mic 1.wav")["total"], 3)
        self.assertEqual(catalog.search(self.db, project="West End")["total"], 2)
        self.assertEqual(catalog.search(self.db, day="2026-10-03")["total"], 2)
        scope = dict(project="West End", day="2026-10-03")
        row, = catalog.search(self.db, "Mic 1.wav", **scope)["rows"]
        self.assertEqual(row["run"], run)
        self.assertEqual(catalog.search(self.db, offset=1, **scope)["rows"], [])
        self.assertEqual(catalog.search(self.db, offset=1, **scope)["total"], 1)
        uid = row["id"]
        catalog.annotate(self.db, uid, notes="Keep", **scope)
        for wrong in (dict(project="West End pickup"), dict(day="2026-10-04"), dict(run=str(uuid4()))):
            with self.assertRaisesRegex(ValueError, "requested"):
                catalog.annotate(self.db, uid, flag=True, notes="Wrong copy", **wrong)
            with self.assertRaisesRegex(ValueError, "requested"):
                catalog.detail(self.db, uid, **wrong)
        self.assertFalse(catalog.detail(self.db, uid)["clip"]["flagged"])
        self.assertEqual(catalog.detail(self.db, uid, **scope)["notes"], "Keep")

    def test_a_roll_offloaded_twice_is_marked_on_every_page(self):
        self.transfer(self.card, self.a)
        self.transfer(self.card, self.c, project="West End pickup")
        catalog.refresh(self.db)
        self.assertFalse(any(row["repeated"] for row in catalog.search(self.db)["rows"]))
        self.transfer(self.card, self.b)
        catalog.refresh(self.db)
        total = catalog.search(self.db, project="West End")["total"]
        with patch.object(catalog, "PAGE_SIZE", total // 2):
            for offset in (0, total // 2):
                rows = catalog.search(self.db, project="West End", offset=offset)["rows"]
                self.assertEqual(len({row["run"] for row in rows}), 1)
                self.assertTrue(all(row["repeated"] and row["generated"] for row in rows))
        self.assertFalse(any(row["repeated"] for row in catalog.search(self.db, project="West End pickup")["rows"]))
        plan = " ".join(step["detail"] for step in self.db.execute(
            "EXPLAIN QUERY PLAN SELECT 1 FROM clips WHERE day='' AND project='' AND label='' AND relative='' AND id<>''"))
        self.assertIn("clip_repeat", plan)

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
        # Notes and the flag are saved apart: one never undoes the other.
        catalog.annotate(self.db, clip["id"], notes="Boom noise at the tail")
        catalog.annotate(self.db, clip["id"], flag=True)
        saved = catalog.detail(self.db, clip["id"])
        self.assertEqual((saved["notes"], saved["clip"]["flagged"]), ("Boom noise at the tail", True))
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
        # The backup's own checksum list, then everything in it, goes too.
        shutil.rmtree(source / "ascmhl")
        for lost in ((), source.iterdir()):
            for path in lost:
                shutil.rmtree(path) if path.is_dir() else path.unlink()
            with self.assertRaises(AssertionError) as failed:
                self.transfer(source, self.c, "S001", "2026-10-03", flag)
            self.assertIn("Incoming ASC MHL: Mic 1.wav is missing or has changed size.", str(failed.exception))

    def test_archive_names_a_clip_lost_while_it_runs(self):
        run = self.transfer(self.card, self.a)
        source = self.a / "S001"
        recheck = engine._recheck_source

        def lose(*args):
            (source / "Mic 1.wav").unlink(missing_ok=True)
            shutil.rmtree(source / "ascmhl", ignore_errors=True)
            recheck(*args)

        with patch.object(engine, "_recheck_source", lose):
            self.transfer(source, self.b, "S001", "2026-10-03", "--secondary-of=" + run, expect=False)
        errors = [e["error"] for e in self.events if e["event"] == "file_failed"]
        self.assertIn("Incoming ASC MHL recheck failed: Incoming ASC MHL: "
                      "Mic 1.wav is missing or has changed size.", errors)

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

    @unittest.skipUnless(shutil.which("ffprobe") and shutil.which("ffmpeg"), "media tools required")
    def test_prores_report_keeps_the_same_stills(self):
        clip = self.card / "A001.mov"
        make_prores(clip)
        entry = media.analyze_card(self.card, [clip.name], slate_first=True)[clip.name]
        original = media.thumbnails(str(clip), entry["probe"]["duration_s"], slate_first=True)
        self.assertEqual([pos for pos, _ in original[:2]], ["0%", "50%"])
        self.assertEqual(entry["thumbs"], original)

    def test_parallel_probes_report_the_same_rows_in_order(self):
        names = ["C1.mov", "R1.braw", "C2.mov", "notes.xml", "X1.mxf", "C3.mov", "bad.mov", "C4.wav"]
        for name in names:
            (self.card / name).write_bytes(name.encode())
        helpers = []

        def probe(path):
            name = os.path.basename(path)
            time.sleep(0.05 if name == "C1.mov" else 0)
            if name == "bad.mov":
                return None
            width = 0 if name == "X1.mxf" else 1920
            return {"duration_s": 1.0, "container": name, "timecode": None, "audio": None,
                    "video": {"codec": "h264", "width": width, "height": 1080, "fps": 24.0}}

        def helper(path, *args, **kwargs):
            helpers.append((os.path.basename(path), threading.current_thread() is threading.main_thread()))
            return None, "not built"

        def run(workers):
            events = []
            with patch.object(media, "_probe_workers", return_value=workers):
                rows = media.analyze_card(str(self.card), names, event=events.append)
            return json.dumps(rows), events

        with patch.object(media, "probe", probe), patch.object(media, "probe_arri", helper), \
                patch.dict(media.PROBE_REGISTRY, {".braw": helper}), \
                patch.object(media, "thumbnails", lambda path, *a, **kw: [("0%", os.path.basename(path))]):
            serial, parallel = run(1), run(4)
        self.assertEqual(serial, parallel)
        self.assertEqual([e["n"] for e in parallel[1]], [1, 2, 3, 5, 6, 7, 8])
        self.assertEqual(helpers, [("R1.braw", True), ("X1.mxf", True)] * 2)

    def test_only_solid_state_drives_get_parallel_probes(self):
        for stores, solid, workers in ((frozenset(["disk1", "disk2"]), [True, True], media.PROBE_WORKERS),
                                       (frozenset(["disk1", "disk2"]), [True, False], 1),
                                       (frozenset(["disk1"]), [None], 1),
                                       (frozenset(["disk1"]), OSError("gone"), 1),
                                       (macio.UNKNOWN_DEVICE, AssertionError("asked"), 1)):
            with self.subTest(stores=stores, solid=solid), \
                    patch.object(macio, "physical_stores", return_value=stores), \
                    patch.object(engine, "_device_is_solid_state", side_effect=solid):
                self.assertEqual(media._probe_workers(str(self.card)), workers)

    def test_stop_ends_parallel_probes_at_once(self):
        tools = self.base / "tools"
        tools.mkdir()
        started = self.base / "started"
        started.touch()
        fake = tools / "ffprobe"
        fake.write_text(f'#!/bin/sh\necho $$ >> "{started}"\nexec /bin/sleep 60\n')
        fake.chmod(0o755)
        names = [f"C{i:02}.mov" for i in range(12)]

        def stop():
            deadline = time.monotonic() + 20
            while len(started.read_text().split()) < 4 and time.monotonic() < deadline:
                time.sleep(0.02)
            os.kill(os.getpid(), signal.SIGINT)

        with patch.dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}"), \
                patch.object(media, "_probe_workers", return_value=4):
            stopper = threading.Thread(target=stop)
            stopper.start()
            begun = time.monotonic()
            with self.assertRaises(KeyboardInterrupt):
                media.analyze_card(str(self.card), names)
            self.assertLess(time.monotonic() - begun, 30)
            stopper.join()
        pids = started.read_text().split()
        self.assertEqual(len(pids), 4)
        for pid in pids:
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid), 0)

    def test_stopped_roll_check_keeps_finished_clips(self):
        for number in (2, 3):
            shutil.copy(self.card / "Mic 1.wav", self.card / f"Mic {number}.wav")
        run = self.transfer(self.card, self.a)
        catalog.refresh(self.db)
        root = str(self.a / "S001")
        ids = {r["relative"]: r["id"] for r in catalog.search(self.db, run=run)["rows"]}

        def saved(name):
            data = catalog.detail(self.db, ids[name])
            return data["clip"]["status"], data["findings"]

        def check(row, path, _):
            if row["relative"] == stop_at:
                raise KeyboardInterrupt
            return qc.Result(row["id"], row["relative"], path, {}, [], "Passed")

        unchecked = "Roll continuity was not checked."
        with patch.object(qc, "check", check):
            stop_at = "Mic 2.wav"
            with self.assertRaises(KeyboardInterrupt):
                qc.scan(self.db, run, root)
            self.assertEqual(saved("Mic 1.wav"), ("Passed", [unchecked]))
            self.assertEqual(saved("Mic 2.wav"), ("", []))
            # A finished run replaces the interim note with its own findings.
            stop_at = None
            gap = "Missing segment or frame number 0."
            with patch.object(qc, "continuity", lambda results: results[0].flag(gap)):
                qc.scan(self.db, run, root)
            self.assertEqual(saved("Mic 1.wav"), ("Check", [gap]))
            self.assertEqual(saved("Mic 2.wav"), ("Passed", []))
            # Stopping a rerun does not lose what the last full run found.
            stop_at = "Mic 2.wav"
            for _ in range(2):
                with self.assertRaises(KeyboardInterrupt):
                    qc.scan(self.db, run, root)
                self.assertEqual(saved("Mic 1.wav"), ("Check", [gap, unchecked]))
            qc.scan(self.db, run, root, clip=ids["Mic 1.wav"])
            self.assertEqual(saved("Mic 1.wav"), ("Passed", []))

    def test_continuity_findings_are_recognized_when_saved_again(self):
        def item(name, **video):
            return qc.Result(name, name, name, {"video": video, "timecode": "01:00:00:00"}, [], "Passed", frames=24)

        base = dict(codec="hevc", width=1920, height=1080, fps=24)
        roll = [item("A_001.R3D", **base), item("A_002.R3D", **base), item("A_004.R3D", **base),
                item("B.mov", **{**base, "fps": 25}), item("C.mov", **{**base, "width": 1280})]
        qc.continuity(roll)
        notes = {note for clip in roll for note in clip.findings}
        self.assertEqual({p for p in qc._CONTINUITY if any(n.startswith(p) for n in notes)}, set(qc._CONTINUITY))
        self.assertTrue(all(note.startswith(qc._CONTINUITY) for note in notes), notes)

    @unittest.skipUnless(shutil.which("ffprobe") and shutil.which("ffmpeg"), "media tools required")
    def test_prores_slice_threads_keep_software_decode_errors(self):
        clip = self.card / "damaged.mov"
        make_prores(clip)
        data = bytearray(clip.read_bytes())
        start = data.index(b"icpf")
        data[start:start + 4] = b"xxxx"
        clip.write_bytes(data)
        with patch.object(qc, "prores_findings", return_value=([], [], 0)):
            issues, _, frames, decoded = qc.decode(str(clip), 23.976, video_codec="prores")
        self.assertTrue(decoded)
        self.assertEqual(frames, 47)
        self.assertIn("decoded 47 of 48 declared frames", str(issues))

    @unittest.skipUnless(apple_decodes_prores(), "Apple's ProRes decoder required")
    def test_damaged_frames_are_named_and_never_blamed_on_the_copy(self):
        clip = self.card / "A001_C001.mov"
        make_prores(clip)
        make_prores(self.card / "A001_C002.mov")
        damage_prores(clip, (10, 33))
        software = json.loads(subprocess.check_output(
            ["ffprobe", "-v", "error", "-err_detect", "explode", "-count_frames",
             "-show_entries", "stream=nb_read_frames", "-of", "json", str(clip)]))
        self.assertEqual(software["streams"][0]["nb_read_frames"], "48", "FFmpeg must accept the fixture")
        run = self.transfer(self.card, self.a)
        catalog.refresh(self.db)
        events = []
        results = {r.name: r for r in qc.scan(self.db, run, str(self.a / "S001"),
                                              notify=lambda *event: events.append(event))}
        good, bad = results["A001_C002.mov"], results["A001_C001.mov"]
        self.assertEqual((good.status, good.findings), ("Passed", []))
        self.assertEqual(bad.status, "Check")
        self.assertIn("2 frames of 48 with damaged picture data, at 01:00:00:10, 01:00:01:09.",
                      bad.findings[0])
        self.assertIn("already bad when the card was read", bad.findings[1])
        self.assertFalse(bad.mismatch)
        self.assertNotIn("mismatch", [event for event, _ in events])
        self.assertEqual(catalog.search(self.db, issues=True)["total"], 1)

    @unittest.skipUnless(apple_decodes_prores(), "Apple's ProRes decoder required")
    def test_quick_check_reads_prores_only_and_keeps_full_results(self):
        for name in ("A001_C001.mov", "A001_C002.mov", "A001_C003.mov"):
            make_prores(self.card / name)
        damage_prores(self.card / "A001_C001.mov", (10, 33))
        run = self.transfer(self.card, self.a)
        catalog.refresh(self.db)
        root = self.a / "S001"

        def quick(**kw):
            return {r.name: r for r in qc.scan(self.db, run, str(root), quick=True, **kw)}

        def row_id(name):
            return next(r["id"] for r in catalog.search(self.db, run=run)["rows"] if r["relative"] == name)

        def saved(name):
            return catalog.detail(self.db, row_id(name))

        with patch.object(qc, "decode", side_effect=AssertionError("software decode ran")), \
                patch.object(qc.hasher, "hash_file", wraps=qc.hasher.hash_file) as hashed:
            first = quick()
        self.assertEqual([call.args[0] for call in hashed.call_args_list], [str(root / "A001_C001.mov")])
        self.assertEqual(first["Mic 1.wav"].status, "")
        self.assertEqual(saved("Mic 1.wav")["clip"]["status"], "")
        self.assertEqual(saved("A001_C002.mov")["clip"]["status"], "Quick pass")
        bad = saved("A001_C001.mov")
        self.assertEqual(bad["clip"]["status"], "Check")
        self.assertIn("at 01:00:00:10, 01:00:01:09.", bad["findings"][0])
        self.assertEqual(bad["findings"][1], catalog.BAD_ON_CARD)
        self.assertEqual(catalog.search(self.db, issues=True)["total"], 1)
        # The full check finds the same frames, and a later quick pass keeps its result.
        full = {r.name: r for r in qc.scan(self.db, run, str(root))}
        self.assertEqual(full["A001_C001.mov"].findings, bad["findings"])
        self.assertEqual(full["A001_C002.mov"].status, "Passed")
        quick()
        self.assertEqual(saved("A001_C002.mov")["clip"]["status"], "Passed")
        self.assertEqual(saved("A001_C001.mov")["findings"], bad["findings"])
        # Damage to the copy after the offload is blamed on the copy.
        damage_prores(root / "A001_C003.mov", (5,))
        late = quick()["A001_C003.mov"]
        self.assertTrue(late.mismatch)
        self.assertNotIn(catalog.BAD_ON_CARD, late.findings)
        for missing in ("_apple_pass", "_prores_checker"):
            with patch.object(qc, missing, return_value=None):
                unchecked = quick()["A001_C002.mov"]
                full = {r.name: r for r in qc.scan(self.db, run, str(root))}["A001_C002.mov"]
            self.assertEqual(unchecked.status, "Untested", missing)
            # Only the ProRes check runs on every Mac, so only it is required.
            self.assertEqual(full.status, "Passed" if missing == "_apple_pass" else "Check")
        qc.scan(self.db, run, str(root), clip=row_id("A001_C002.mov"))
        self.assertEqual(saved("A001_C002.mov")["clip"]["status"], "Passed")

    def test_damaged_frame_and_notes_survive_a_failed_checksum_read(self):
        clip = self.a / "take.mov"
        clip.write_bytes(b"take")
        row = dict(id="clip", relative=clip.name, bytes=4, probe="{}", metadata="{}",
                   digest="0123456789abcdef", status="Check", checkedPath=str(clip),
                   findings=json.dumps([catalog.BAD_ON_CARD, catalog.DIFFERS]))
        picture = f"{qc.DAMAGED} at 01:00:00:10."
        note = "Track 2 could not be checked."
        with patch.object(media, "probe", return_value=None), \
                patch.object(qc, "prores_streams", return_value=[{"first": True, "index": 0}]), \
                patch.object(qc, "prores_findings", return_value=([picture], [note], 1)), \
                patch.object(qc.hasher, "hash_file", side_effect=OSError("Read failed")):
            result = qc.quick_check(row, str(clip))
        self.assertEqual(result.status, "Check")
        self.assertEqual(result.findings[:2], [picture, note])
        self.assertIn("Read failed", result.findings[2])
        self.assertFalse(result.compared)
        self.assertFalse(result.mismatch)
        with patch.object(qc, "save") as saved:
            qc.save_quick(self.db, row, result)
            saved.assert_called_once_with(self.db, result)
        self.assertNotIn(catalog.BAD_ON_CARD, result.findings)
        self.assertIn(catalog.DIFFERS, result.findings)

    def test_changed_copy_is_flagged_even_if_the_format_cannot_be_decoded(self):
        for name, check in [("take.r3d", qc.check), ("sound.wav", qc.quick_check)]:
            clip = self.a / name
            clip.write_bytes(b"take")
            row = dict(id="clip", relative=name, bytes=4, probe="{}", metadata="{}",
                       digest=qc.hasher.hash_file(clip, ["xxh64"])["xxh64"])
            with patch.object(media, "probe", return_value=None), \
                    patch.object(qc, "prores_streams", return_value=[]), \
                    patch.object(macio.WriteWatch, "issue", return_value=macio.WriteWatch.SOURCE):
                result = check(row, str(clip))
            self.assertEqual(result.status, "Check")
            self.assertIn(catalog.CHANGED, result.findings)
            self.assertNotIn(catalog.BAD_ON_CARD, result.findings)

    @unittest.skipUnless(macio.IS_MACOS, "vnode notifications")
    def test_same_size_write_during_picture_check_with_unchanged_timestamps(self):
        clip = self.a / "small.mov"
        clip.write_bytes(b"take")
        row = dict(id="clip", relative=clip.name, bytes=4, probe="{}", metadata="{}",
                   digest=qc.hasher.hash_file(clip, ["xxh64"])["xxh64"])

        def change_and_restore():
            # The decoder may have read the changed bytes, even if a later
            # checksum and both timestamps look just like the first read.
            with clip.open("r+b") as out:
                out.write(b"fake")
                out.flush()
                out.seek(0)
                out.write(b"take")

        def quick(*_):
            change_and_restore()
            return [qc.DAMAGED], [], 1

        def full(*_, **__):
            change_and_restore()
            return [qc.DAMAGED], [], 1, True

        with patch.object(macio, "needs_write_watch", return_value=True), \
                patch.object(qc.hasher, "file_identity", return_value=(1, 1, 4, 0, 0)), \
                patch.object(media, "probe", return_value=None), \
                patch.object(qc, "prores_streams", return_value=[{"first": True, "index": 0}]), \
                patch.object(qc, "prores_findings", quick), patch.object(qc, "decode", full):
            for check in (qc.quick_check, qc.check):
                result = check(row, str(clip))
                self.assertEqual(result.status, "Check")
                self.assertIn(catalog.CHANGED, result.findings)
                self.assertNotIn(catalog.BAD_ON_CARD, result.findings)
                self.assertFalse(result.compared)

    @unittest.skipUnless(shutil.which("cc") and shutil.which("ffmpeg"), "compiler and media tools required")
    def test_reread_tells_recorded_damage_from_a_read_error(self):
        clip, other = self.card / "A001_C001.mov", self.card / "A001_C002.mov"
        make_prores(clip)
        shutil.copy2(clip, other)
        damage_prores(clip, (10, 33))
        run = self.transfer(self.card, self.a)
        catalog.refresh(self.db)
        root = self.a / "S001"
        uid = next(r["id"] for r in catalog.search(self.db, run=run)["rows"] if r["relative"] == clip.name)
        real, date = clip.read_bytes(), clip.stat()
        reads, events, runs, verdicts = [], [], [], []

        def saved():
            return catalog.detail(self.db, uid)

        def again(*answers, source=self.card):
            """Reread the card. Each answer replaces what one read returns."""
            answers = list(answers)
            reads.clear()
            events.clear()
            runs.clear()
            hashed = reread.hasher.hash_file_at

            def flaky(fd, name, *args, **kw):
                reads.append(name)
                hashes, cold, identity = hashed(fd, name, *args, **kw)
                wrong = answers.pop(0) if answers else None
                return ({"xxh64": wrong} if wrong else hashes), cold, identity
            with patch.object(reread.hasher, "hash_file_at", flaky):
                reread.reread(self.db, run, str(source), notify=lambda event, text, run=None, clean=None: (
                    events.append((event, text)), clean is None or verdicts.append(clean), run and runs.append(run)))
            return saved()["findings"]

        with self.assertRaisesRegex(ValueError, "Check the roll first"):
            again()
        qc.scan(self.db, run, str(root), quick=True)
        self.assertEqual((saved()["suspect"], saved()["suspects"]), (True, 1))
        damage = saved()["findings"][0]
        self.assertEqual(saved()["findings"], [damage, catalog.BAD_ON_CARD])

        # The card agrees with the copy. Only the damaged clip is read, once.
        self.assertEqual(again(), [damage, catalog.RECORDED])
        self.assertEqual(reads, [clip.name])
        self.assertEqual(events[-1], ("complete", "Card reread: 1 recorded damaged"))
        self.assertIs(verdicts[-1], True)
        # Later checks of the copy keep that answer instead of the open question.
        qc.scan(self.db, run, str(root), quick=True)
        self.assertEqual(saved()["findings"], [damage, catalog.RECORDED])
        qc.scan(self.db, run, str(root), clip=uid)
        self.assertEqual(saved()["findings"], [damage, catalog.RECORDED])

        # One bad read out of two is the reader's fault, and the copy is right.
        self.assertEqual(again("0" * 16), [damage, catalog.READ_ONCE_WRONG])
        self.assertEqual(len(reads), 2)
        self.assertNotIn("readError", dict(events))
        self.assertIs(verdicts[-1], False)

        # The copy was made from a bad read.
        for answers in (("0" * 16, "0" * 16), ("0" * 16, "1" * 16)):
            self.assertEqual(again(*answers), [damage, catalog.READ_ERROR])
            self.assertIn(("readError", clip.name), events)
            self.assertEqual(runs, [run])
        # Another offload with the same bad data is held too, not one that differs.
        newer = self.transfer(self.card, self.b)
        # The same with real files: the card now gives other bytes.
        clip.write_bytes(other.read_bytes())
        os.utime(clip, ns=(date.st_atime_ns, date.st_mtime_ns))
        better = self.transfer(self.card, self.b, label="S002")
        with self.db:  # as when only a folder of the card was offloaded
            self.db.execute("UPDATE clips SET relative='DCIM/' || relative WHERE run=?", (newer,))
        self.assertEqual(again(), [damage, catalog.READ_ERROR])
        self.assertEqual(sorted(runs), sorted([run, newer]))
        self.assertNotIn(better, runs)

        # Anything that is not the same recording is not called a read error.
        def not_compared(words):
            findings = again()
            self.assertEqual(findings[:2], [damage, catalog.READ_ERROR])
            self.assertEqual(len(findings), 3)
            self.assertIn(words, findings[2])
            self.assertEqual(events[-1], ("complete", "Card reread: 1 not compared"))

        os.utime(clip, (date.st_atime, date.st_mtime + 400))
        not_compared("different file with this name")
        os.utime(clip, (date.st_atime, date.st_mtime + 7201))  # another time zone, FAT rounding
        self.assertEqual(again(), [damage, catalog.READ_ERROR])
        clip.write_bytes(real + b"more")
        not_compared("different file with this name")
        # Without a copy to compare dates with, it could be another recording.
        clip.write_bytes(other.read_bytes())
        os.utime(clip, ns=(date.st_atime_ns, date.st_mtime_ns))
        (self.a / "S001").rename(self.a / "away")
        not_compared("Connect a drive with a copy")
        qc.scan(self.db, run, str(root), clip=uid)
        self.assertEqual(saved()["clip"]["status"], "Offline")
        qc.scan(self.db, run, str(root), quick=True)
        (self.a / "away").rename(self.a / "S001")
        qc.scan(self.db, run, str(root), clip=uid)
        self.assertEqual(saved()["findings"], [damage, catalog.READ_ERROR], "going offline lost the read error")
        with patch.object(reread.macio, "setup_fresh_fd", return_value=False), \
                patch.object(reread.macio, "IS_MACOS", True):
            not_compared("Mac's cache")
        clip.unlink()
        not_compared("no longer on the card")
        clip.symlink_to(other)
        not_compared("Could not read the clip")
        clip.unlink()
        clip.write_bytes(real)
        self.assertEqual(again(), [damage, catalog.RECORDED])

        with self.assertRaisesRegex(ValueError, "different location"):
            again(source=self.b)
        # Nor does a copy that was changing while its frames were checked.
        copy, decoded = root / clip.name, qc.prores_findings

        def touched(*args, **kw):
            os.utime(copy)
            return decoded(*args, **kw)
        for quick in (True, False):
            with self.db:
                self.db.execute("DELETE FROM reviews WHERE id=?", (uid,))
            with patch.object(qc, "prores_findings", touched):
                qc.scan(self.db, run, str(root), clip=None if quick else uid, quick=quick)
            self.assertIn("File changed during the check. Scan it again.", saved()["findings"])
            self.assertFalse(saved()["suspect"])
        # An old attribution to the camera can't stand in for an unstable
        # read. A previous warning that the copy differs still matters.
        for quick in (True, False):
            for event, expected in [(macio.WriteWatch.SOURCE, catalog.CHANGED),
                                    (macio.WriteWatch.UNAVAILABLE, catalog.UNWATCHED)]:
                with self.db:
                    self.db.execute("UPDATE reviews SET status='Check', findings=?, checkedPath=? WHERE id=?",
                                    (json.dumps([damage, catalog.DIFFERS, catalog.RECORDED]), str(copy), uid))
                with patch.object(macio.WriteWatch, "issue", return_value=event):
                    result, = qc.scan(self.db, run, str(root), clip=uid, quick=quick)
                self.assertEqual(result.status, "Check")
                self.assertIn(expected, saved()["findings"])
                self.assertNotIn(catalog.BAD_ON_CARD, saved()["findings"])
                self.assertNotIn(catalog.RECORDED, saved()["findings"])
                if quick:
                    self.assertIn(catalog.DIFFERS, saved()["findings"])
                self.assertFalse(saved()["suspect"])

        # A later check that compares the checksum replaces what older ones said about it.
        for stale in (catalog.CHANGED, catalog.UNWATCHED, catalog.DIFFERS):
            with self.db:
                self.db.execute("UPDATE reviews SET status='Check', findings=?, checkedPath=? WHERE id=?",
                                (json.dumps([damage, catalog.BAD_ON_CARD, stale]), str(copy), uid))
            self.assertFalse(saved()["suspect"])
            qc.scan(self.db, run, str(root), quick=True)
            self.assertEqual(saved()["findings"], [damage, catalog.BAD_ON_CARD])
            self.assertTrue(saved()["suspect"])
        with self.db:
            self.db.execute("UPDATE reviews SET findings=? WHERE id=?",
                            (json.dumps([damage, catalog.DIFFERS, catalog.RECORDED]), uid))
        qc.scan(self.db, run, str(root), quick=True)
        self.assertEqual(saved()["findings"], [damage, catalog.RECORDED])
        # A copy that changed after the offload says nothing about the card.
        damage_prores(root / clip.name, (5,))
        qc.scan(self.db, run, str(root), quick=True)
        self.assertEqual((saved()["suspect"], saved()["suspects"]), (False, 0))
        self.assertEqual(real, clip.read_bytes())

        # Nor does one whose checksum could not be read.
        with self.db:
            self.db.execute("UPDATE reviews SET findings=? WHERE id=?",
                            (json.dumps([damage, "Could not finish the quick check. gone"]), uid))
        self.assertFalse(saved()["suspect"])

    @unittest.skipUnless(reread.macio.IS_MACOS, "macOS cache")
    def test_a_fresh_read_leaves_nothing_in_memory(self):
        clip = self.base / "cached.mov"
        clip.write_bytes(os.urandom(3 << 20))
        clip.read_bytes()
        with open(clip, "rb") as f:
            self.assertTrue(reread.macio.setup_fresh_fd(f.fileno()))
            self.assertEqual(f.read(), clip.read_bytes())
        empty = self.base / "empty.mov"
        empty.touch()
        with open(empty, "rb") as f:
            self.assertTrue(reread.macio.setup_fresh_fd(f.fileno()))

    @unittest.skipUnless(apple_decodes_prores(), "Apple's ProRes decoder required")
    def test_every_frame_rejected_is_not_mistaken_for_an_unsupported_clip(self):
        clip = self.base / "all.mov"
        make_prores(clip)
        damage_prores(clip, range(48))
        issues, notes, frames, decoded = qc.decode(str(clip), 23.976)
        self.assertTrue(decoded)
        self.assertEqual((frames, notes), (48, []))
        self.assertIn("48 frames of 48", issues[0])
        self.assertIn("and 40 more", issues[0])
        # FFmpeg decodes this one itself, so it must not count as an Apple pass.
        dnx = self.base / "dnx.mov"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                        "testsrc2=size=1280x720:rate=24:duration=1", "-c:v", "dnxhd",
                        "-profile:v", "dnxhr_hq", "-pix_fmt", "yuv422p", str(dnx)], check=True)
        self.assertIsNone(qc._apple_pass(str(dnx), 0))

    @unittest.skipUnless(shutil.which("cc") and shutil.which("ffmpeg"), "compiler and media tools required")
    def test_damage_is_found_even_when_apple_accepts_every_frame(self):
        """An M1 Ultra drew eight of nine bad camera frames that an M5 Max refused."""
        formats = [("prores_ks", 0, "yuv422p10le"), ("prores_ks", 3, "yuv422p10le"),
                   ("prores_ks", 4, "yuva444p10le"), ("prores_aw", 2, "yuv422p10le")]
        for encoder, profile, pixels in formats:
            for size, extra in (("1280x720", []), ("1918x1078", []), ("1920x1080", ["-flags", "+ildct"])):
                with self.subTest(encoder=encoder, profile=profile, size=size, extra=extra):
                    clip = self.base / f"{encoder}{profile}{size}{len(extra)}.mov"
                    subprocess.run(
                        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"testsrc2=size={size}:rate=24",
                         "-frames:v", "4", "-vf", f"noise=alls=30,format={pixels}", "-c:v", encoder,
                         "-profile:v", str(profile), *extra, str(clip)], check=True)
                    self.assertEqual(qc._prores_walk(str(clip), 0)[1], [])
                    damage_prores(clip, (2,))
                    stamps, damaged = qc._prores_walk(str(clip), 0)
                    self.assertEqual((len(stamps), damaged), (4, [2]))
                    with patch.object(qc, "_apple_pass", return_value=stamps):
                        issues, notes, frames = qc.prores_findings(str(clip), {"index": 0}, None, 24)
                    self.assertEqual((notes, frames), ([], 4))
                    self.assertIn("1 frame of 4 with damaged picture data, at 0:00:00.08.", issues[0])

    @unittest.skipUnless(shutil.which("cc") and shutil.which("ffmpeg"), "compiler and media tools required")
    def test_prores_check_survives_and_places_broken_frame_sizes(self):
        clip = self.base / "sizes.mov"
        make_prores(clip)
        raw = subprocess.check_output(["ffmpeg", "-v", "error", "-i", str(clip), "-map", "0:v", "-c", "copy",
                                       "-f", "data", "-"])
        starts = [match.start() - 4 for match in re.finditer(b"icpf", raw)]
        self.assertEqual(len(starts), 48)

        def bad(data):
            done = subprocess.run([qc._prores_checker()], input=bytes(data), capture_output=True, timeout=60)
            self.assertEqual(done.returncode, 0, done.stderr)
            *lines, last = done.stdout.decode().splitlines()
            self.assertEqual(last, f"done {len(data)}")
            return [int(line.split()[1]) for line in lines if line.startswith("bad ")]

        self.assertEqual(bad(raw), [])
        self.assertEqual(bad(b""), [])
        for size in (0, 7, 40, 0x7FFFFFFF, 0xFFFFFFFF, starts[1] + 100):
            data = bytearray(raw)
            data[starts[5]:starts[5] + 4] = size.to_bytes(4, "big")
            self.assertEqual(bad(data), [starts[5]], size)
        data = bytearray(raw)  # A size that lands on a later frame hides the one between.
        data[starts[5]:starts[5] + 4] = (starts[8] - starts[5]).to_bytes(4, "big")
        self.assertEqual(bad(data), [starts[5]])
        data = bytearray(raw)  # A broken tag is this frame's fault, not the one before.
        data[starts[5] + 4] = 0
        at, = bad(data)
        self.assertIn(at, range(starts[5], starts[5] + 4))
        self.assertEqual(bad(raw + b"junk" * (10 << 20)), [len(raw)])
        self.assertEqual(bad(raw + bytes(40 << 20)), [])
        self.assertEqual(bad(raw + bytes(900) + b"junk"), [len(raw) + 900])
        self.assertEqual(bad(raw[:-1000]), [starts[-1]])
        self.assertEqual(bad(b"junk" * 9 + raw), [0])
        # Any single flipped header or table byte must be survived.
        frame = bytearray(raw[starts[0]:starts[1]])
        for at in range(8, 700):
            damaged = bytearray(frame)
            damaged[at] ^= 0xFF
            if at % 7 == 0:
                bad(damaged)

    @unittest.skipUnless(shutil.which("cc") and shutil.which("ffmpeg"), "compiler and media tools required")
    def test_prores_check_reads_alpha_and_odd_interlaced_frames(self):
        def packets(name, *options):
            clip = self.base / name
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x480:rate=24",
                            "-frames:v", "1", *options, str(clip)], check=True)
            return bytearray(subprocess.check_output(
                ["ffmpeg", "-v", "error", "-i", str(clip), "-map", "0:v", "-c", "copy", "-f", "data", "-"]))

        def verdict(data):
            return subprocess.run([qc._prores_checker()], input=bytes(data), capture_output=True,
                                  check=True).stdout.decode().split("\n")[0]

        for bits in ("8", "16"):
            data = packets(f"alpha{bits}.mov", "-vf", "format=yuva444p10le,geq=lum='lum(X,Y)':a='mod(X*7+Y*3,1023)'",
                           "-c:v", "prores_ks", "-profile:v", "4", "-alpha_bits", bits)
            self.assertEqual(verdict(data), "ok 0")
            number = lambda at: int.from_bytes(data[at:at + 2], "big")
            picture = 8 + number(8)
            table = picture + (data[picture] >> 3)
            first = table + 2 * number(picture + 5)
            color = (data[first] >> 3) + sum(number(first + at) for at in (2, 4, 6))
            alpha = slice(first + color, first + number(table))
            size = alpha.stop - alpha.start
            whole = bytes(data[alpha])
            data[alpha] = b"\xff" * size
            self.assertEqual(verdict(data), "bad 0 damaged slice")
            data[alpha] = (b"\x00\x7f\xff" * size)[:size]  # Runs past the last sample.
            self.assertEqual(verdict(data), "bad 0 damaged slice")
            # No alpha at all, with the slice and frame sizes to match.
            cut = data[:alpha.start] + data[alpha.stop:]
            cut[table:table + 2] = (number(table) - size).to_bytes(2, "big")
            cut[picture + 1:picture + 5] = (int.from_bytes(cut[picture + 1:picture + 5], "big") - size).to_bytes(4, "big")
            cut[:4] = len(cut).to_bytes(4, "big")
            self.assertEqual(verdict(cut), "bad 0 damaged slice")
            data[alpha] = whole
            self.assertEqual(verdict(data), "ok 0")
        # 1089 lines hold 35 rows of blocks in the top field and 34 in the
        # bottom. No encoder here writes one, so join two pictures by hand.
        top, bottom = (packets(f"field{lines}.mov", "-vf", f"scale=640:{lines},format=yuv422p10le",
                               "-c:v", "prores_ks", "-profile:v", "2") for lines in (545, 544))
        header = 8 + int.from_bytes(top[8:10], "big")
        for scan, fields in ((1, (top, bottom)), (2, (bottom, top))):
            frame = top[:header] + fields[0][header:] + fields[1][header:]
            frame[0:4] = len(frame).to_bytes(4, "big")
            frame[18:20] = (1089).to_bytes(2, "big")
            frame[20] = frame[20] & 0xF3 | scan << 2
            self.assertEqual(verdict(frame), "ok 0")

    @unittest.skipUnless(shutil.which("cc") and shutil.which("ffmpeg"), "compiler and media tools required")
    def test_prores_check_accepts_what_other_encoders_leave_out(self):
        def verdict(data):
            return subprocess.run([qc._prores_checker()], input=bytes(data), capture_output=True,
                                  check=True).stdout.decode().split("\n")[0]

        def packet(name, *options):
            clip = self.base / name
            done = subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=24",
                                   "-frames:v", "1", *options, str(clip)], capture_output=True)
            return done.returncode == 0 and subprocess.check_output(
                ["ffmpeg", "-v", "error", "-i", str(clip), "-map", "0:v", "-c", "copy", "-f", "data", "-"])

        # Apple's encoder stores alpha only for the visible half of the
        # bottom row of blocks in a 1080-line picture.
        for pixels in ("ayuv64le", "bgra"):
            data = packet(f"{pixels}.mov", "-vf", f"format={pixels}", "-c:v", "prores_videotoolbox", "-profile:v", "4")
            if data:
                self.assertEqual(verdict(data), "ok 0", pixels)
        # A black and white picture can have empty color planes.
        data = packet("color.mov", "-vf", "format=yuv422p10le", "-c:v", "prores_ks", "-profile:v", "2")
        number = lambda at: int.from_bytes(data[at:at + 2], "big")
        picture = 8 + number(8)
        table = picture + (data[picture] >> 3)
        count = number(picture + 5)
        at, sizes, slices = table + 2 * count, b"", b""
        for i in range(count):
            header, luma = data[at] >> 3, number(at + 2)
            kept = data[at:at + 4] + bytes(header - 4) + data[at + header:at + header + luma]
            sizes += len(kept).to_bytes(2, "big")
            slices += kept
            at += number(table + 2 * i)
        body = data[picture:table] + sizes + slices
        body = body[:1] + len(body).to_bytes(4, "big") + body[5:]
        gray = data[4:picture] + body
        self.assertEqual(verdict((len(gray) + 4).to_bytes(4, "big") + gray), "ok 0")

    @unittest.skipUnless(shutil.which("cc") and shutil.which("ffmpeg"), "compiler and media tools required")
    def test_zeros_after_a_frame_are_padding_but_a_zeroed_frame_is_damage(self):
        """A DJI Mavic 3 Pro Cine adds up to 4,095 zero bytes to every packet."""
        clip = self.base / "plain.mov"
        make_prores(clip)
        raw = clip.read_bytes()
        table = raw.index(b"stsz") + 16
        count = int.from_bytes(raw[table - 4:table], "big")
        sizes = [int.from_bytes(raw[table + 4 * i:table + 4 * i + 4], "big") for i in range(count)]
        packets, at = [], raw.index(b"icpf") - 4
        for size in sizes:
            packets.append(raw[at:at + size])
            at += size

        def damaged(change=None):
            """Rewrite the clip with padded packets in one new run at its end."""
            padded = [packet + bytes(i * 977 % 4096) for i, packet in enumerate(packets)]
            if change:
                padded[7] = change(padded[7])
            data = bytearray(raw)
            for i, packet in enumerate(padded):
                data[table + 4 * i:table + 4 * i + 4] = len(packet).to_bytes(4, "big")
            chunks = raw.index(b"stco") + 8
            groups = raw.index(b"stsc") + 8
            total = int.from_bytes(raw[chunks:chunks + 4], "big")
            runs = [[int.from_bytes(raw[groups + 4 + 12 * i + 4 * k:groups + 8 + 12 * i + 4 * k], "big")
                     for k in range(2)] for i in range(int.from_bytes(raw[groups:groups + 4], "big"))]
            place, done = len(raw) + 8, 0
            for i in range(total):
                data[chunks + 4 + 4 * i:chunks + 8 + 4 * i] = place.to_bytes(4, "big")
                held = [n for first, n in runs if first <= i + 1][-1]
                place += sum(map(len, padded[done:done + held]))
                done += held
            self.assertEqual(done, count)
            body = b"".join(padded)
            other = self.base / "padded.mov"
            other.write_bytes(data + (len(body) + 8).to_bytes(4, "big") + b"mdat" + body)
            stamps, found = qc._prores_walk(str(other), 0)
            self.assertEqual(len(stamps), count)
            return found

        self.assertEqual(damaged(), [])
        self.assertEqual(damaged(lambda packet: bytes(len(packet))), [7])
        self.assertEqual(damaged(lambda packet: packet[:-1] + b"x"), [7])
        self.assertEqual(damaged(lambda packet: bytes(4096) + packet[4096:]), [7])
        self.assertEqual(damaged(lambda packet: packet[:len(packet) // 2] + bytes(len(packet) - len(packet) // 2)), [7])
        self.assertEqual(damaged(lambda packet: packet[:4] + b"icpx" + packet[8:]), [7])

    @unittest.skipUnless(shutil.which("cc") and shutil.which("ffmpeg"), "compiler and media tools required")
    def test_a_read_that_stops_early_is_never_a_pass(self):
        clip = self.base / "clip.mov"
        make_prores(clip)
        stamps, damaged = qc._prores_walk(str(clip), 0)
        self.assertEqual(damaged, [])
        # Two frames filed as one packet leave a frame no player will find.
        checker = self.base / "checker"
        checker.write_text("#!/bin/sh\n\"%s\" | sed 's/^done/ok 9\\\ndone/'\n" % qc._prores_checker())
        checker.chmod(0o755)
        with patch.object(qc, "_prores_checker", return_value=str(checker)):
            self.assertEqual(qc._prores_walk(str(clip), 0), (stamps, [0]))
        real, tools = shutil.which("ffmpeg"), self.base / "tools"
        tools.mkdir()
        fake = tools / "ffmpeg"
        fake.write_text(f'#!/bin/sh\n"{real}" "$@"\necho "Error during demuxing: Input/output error" >&2\n')
        fake.chmod(0o755)
        with patch.dict(os.environ, PATH=f"{tools}{os.pathsep}{os.environ['PATH']}"):
            self.assertIsNone(qc._prores_walk(str(clip), 0))
            self.assertIsNone(qc._apple_pass(str(clip), 0))

    def test_stopping_the_check_stops_apples_decoder(self):
        with tempfile.TemporaryDirectory() as folder:
            fake = Path(folder) / "ffmpeg"
            fake.write_text("#!/bin/sh\nexec sleep 30\n")
            fake.chmod(0o755)

            def interrupted(*_):
                time.sleep(0.5)
                raise KeyboardInterrupt

            began = time.monotonic()
            with patch.dict(os.environ, PATH=f"{folder}{os.pathsep}{os.environ['PATH']}"), \
                    patch.object(qc, "_prores_walk", side_effect=interrupted), \
                    self.assertRaises(KeyboardInterrupt):
                qc.prores_findings("clip.mov", {"index": 0}, None, 24)
            self.assertLess(time.monotonic() - began, 10)

    @unittest.skipUnless(apple_decodes_prores(), "Apple's ProRes decoder required")
    def test_quick_check_covers_every_prores_track(self):
        make_prores(self.base / "second.mov")
        make_prores(self.base / "first.mov")
        damage_prores(self.base / "second.mov", (7,))
        for name, codec in (("two.mov", ["-c", "copy"]), ("behind.mov", ["-c:v:0", "mpeg4", "-c:v:1", "copy"])):
            subprocess.run(["ffmpeg", "-v", "error", "-i", str(self.base / "first.mov"), "-i",
                            str(self.base / "second.mov"), "-map", "0:v", "-map", "1:v", *codec,
                            str(self.card / name)], check=True)
        (self.card / "broken.mov").write_bytes(b"not a movie" * 99)
        run = self.transfer(self.card, self.a)
        catalog.refresh(self.db)
        results = {r.name: r for r in qc.scan(self.db, run, str(self.a / "S001"), quick=True)}
        for name in ("two.mov", "behind.mov"):
            self.assertEqual(results[name].status, "Check")
            self.assertIn("Video stream 1 has 1 frame of 48 with damaged picture data, at 0:00:00.29.",
                          results[name].findings[0])
        if "broken.mov" in results:
            self.assertNotEqual(results["broken.mov"].status, "")

    def test_apple_findings_need_two_agreeing_passes(self):
        stream = qc.StreamCheck()
        for stamp in range(4):
            stream.frame({"media_type": "video", "best_effort_timestamp": str(stamp)}, 24)

        def findings(*passes, known=frozenset()):
            with patch.object(qc, "_apple_pass", side_effect=passes) as decoder:
                result = qc.apple_findings("clip.mov", {"index": "0"}, stream, None, 24,
                                           qc._apple_pass("clip.mov", "0"), known)
            self.assertEqual(decoder.call_count, len(passes))
            return result

        self.assertEqual(findings([0, 1, 2, 3]), ([], []))
        self.assertIn("1 frame of 4", findings([0, 1, 3], [0, 3])[0][0])
        # A frame already reported as damaged needs no second pass or report.
        self.assertEqual(findings([0, 1, 3], known={2}), ([], []))
        self.assertIn("1 frame of 4", findings([0, 3], [0, 3], known={2})[0][0])
        self.assertIn("different results", findings([0, 1, 3], [0, 1, 2])[0][0])
        self.assertIn("different results", findings([0, 1, 3], None)[0][0])
        issues, notes = findings(None)
        self.assertEqual(issues, [])
        self.assertIn("not checked with Apple's decoder", notes[0])
        stream.stamps.pop()  # A frame without a timestamp can be counted but not placed.
        self.assertIn("1 frame of 4 that Apple's decoder rejects. ", findings([0, 1, 2], [0, 1, 2])[0][0])

    def test_frame_timecode_counts_drop_frame_and_midnight(self):
        self.assertEqual(qc.frame_timecode("00:00:59;29", 1, 29.97), "00:01:00;02")
        self.assertEqual(qc.frame_timecode("00:09:59;29", 1, 29.97), "00:10:00;00")
        self.assertEqual(qc.frame_timecode("23:59:59:23", 1, 23.976), "00:00:00:00")
        self.assertEqual(qc.frame_timecode(None, 6265, 24), "0:04:21.04")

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

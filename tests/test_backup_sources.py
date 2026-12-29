"""The archive planner reuses drive probes and successful readbacks."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from uuid import uuid4

from dumptruck import backup_drives, cli, ctl, engine, macio


class ArchiveSources(unittest.TestCase):
    def test_drive_types_use_the_existing_probe_and_require_all_flash_stores(self):
        roots = {"ssd": {"disk1"}, "mix": {"disk1", "disk2"}, "unsure": {"disk1", "disk3"},
                 "unknown": macio.UNKNOWN_DEVICE, "share": engine.NETWORK_SHARE_STORES}
        kinds = {"disk1": True, "disk2": False}
        with patch.object(engine, "_device_is_solid_state", side_effect=kinds.get) as probe:
            admission = engine._VerifyAdmissionGovernor(list(roots), roots)
        self.assertEqual(probe.call_count, 4)
        self.assertEqual(admission.media, {"ssd": "ssd", "mix": "rotational", "share": "network"})
        worker = SimpleNamespace(admission=admission, pin=(1, 2), card_root="ssd", read_bytes=20 << 20, read_seconds=0.5)
        self.assertEqual(engine._archive_source(worker), {"deviceID": "1", "folderID": "2", "medium": "ssd", "readBps": 40 << 20})
        worker.card_root = "unknown"
        self.assertEqual(engine._archive_source(worker, network=True)["medium"], "network")
        for worker.read_bytes, worker.read_seconds in [(0, 1), (4096, 0.5), (20 << 20, 0), (20 << 20, 0.05)]:
            self.assertNotIn("readBps", engine._archive_source(worker))

    def test_archive_sources_carry_folder_identity_only_after_verification(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td).resolve()
            card, a, b = (home / name for name in ("Card", "A", "B"))
            for path in (card, a, b):
                path.mkdir()
            (card / "clip.bin").write_bytes(b"roll" * 2048)
            with patch.dict(os.environ, DUMPTRUCK_HOME=str(home / "Library")):
                for fast, label in [(False, "A001"), (True, "A002")]:
                    args = ["offload", str(card), str(a), str(b), "--label", label,
                            "--gui-run-id", str(uuid4()).upper(), "--no-report", "--json"]
                    if fast:
                        args.append("--fast")
                    output = io.StringIO()
                    with redirect_stdout(output):
                        cli.main(args)
                    events = [json.loads(line) for line in output.getvalue().splitlines()]
                    terminal = events[-1]
                    self.assertEqual(terminal["event"], "offload_complete")
                    self.assertFalse(terminal["safe_to_wipe_source"])
                    self.assertEqual(terminal["fully_verified"], not fast)
                    sources = next(row["archive_sources"] for row in events if row["event"] == "job_done")
                    if fast:
                        self.assertEqual(sources, {})
                    else:
                        self.assertEqual(set(sources), {str(a / label), str(b / label)})
                        for path, value in sources.items():
                            self.assertEqual(value["folderID"], str(os.stat(path).st_ino))
                            self.assertEqual(value["deviceID"], str(os.stat(path).st_dev))
                            self.assertNotIn("readBps", value)

    def test_a_continuation_offers_only_the_drive_read_during_this_run(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td).resolve()
            card, a, b = (home / name for name in ("Card", "A", "B"))
            for path in (card, a, b):
                path.mkdir()
            (card / "clip.bin").write_bytes(b"roll" * 2048)
            label = "S001"
            with patch.dict(os.environ, DUMPTRUCK_HOME=str(home / "Library")):
                def offered():
                    output = io.StringIO()
                    with redirect_stdout(output):
                        cli.main(["offload", str(card), str(a), str(b), "--label", label, "--no-report",
                                  "--gui-run-id", str(uuid4()).upper(), "--json"])
                    events = [json.loads(line) for line in output.getvalue().splitlines()]
                    self.assertTrue(events[-1]["fully_verified"])
                    return set(next(row["archive_sources"] for row in events if row["event"] == "job_done"))
                self.assertEqual(offered(), {str(a / label), str(b / label)})
                (b / label / "clip.bin").unlink()
                self.assertEqual(offered(), {str(b / label)})
                self.assertEqual(offered(), set())

    def test_local_lookup_refuses_unknown_remote_and_replaced_folders(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td).resolve()
            folder = root / "Copy"
            folder.mkdir()
            alias = root / "Link"
            alias.symlink_to(folder)
            local = ("/", "apfs", True, "disk4s1")
            with patch.object(macio, "describe_volume", return_value=local) as describe, \
                    patch.object(macio, "physical_stores", return_value={"disk4", "disk2"}) as disks:
                before = folder.stat()
                self.assertEqual(backup_drives.lookup(str(folder)), {
                    "fileID": f"{before.st_dev}:{before.st_ino}", "disks": ["disk2", "disk4"]})
                self.assertIsNone(backup_drives.lookup(str(alias)))
                describe.return_value = ("/", "smbfs", False, "remote")
                self.assertIsNone(backup_drives.lookup(str(folder)))
                describe.return_value = local
                for bad in [macio.UNKNOWN_DEVICE, set(), {"disk1s2"}, {"network-share"}]:
                    disks.return_value = bad
                    self.assertIsNone(backup_drives.lookup(str(folder)))

                def replace(path):
                    folder.rename(root / "Old")
                    folder.mkdir()
                    return {"disk2"}

                disks.side_effect = replace
                self.assertIsNone(backup_drives.lookup(str(folder)))

    def test_explicit_backup_source_requires_matching_app(self):
        folder = os.path.abspath("West/C001")
        add = ["backup", "add", "C001", "--from", folder]
        payload = {"command": "add-backup", "roll": "C001", "from": folder}
        scope = ["--day", "2026-12-29"]
        for args, features in [
            (add, ["clipScope"]),
            (add, None),
            (add, "backupSource"),
            (add + scope, ["clipScope"]),
            (add + scope, ["backupSource"]),
            (["raw", json.dumps(payload)], []),
        ]:
            with self.subTest(args=args, features=features), patch.object(ctl, "request") as request, \
                    redirect_stdout(io.StringIO()) as output:
                request.return_value = {"ok": True, "features": features}
                self.assertEqual(ctl.main(["--json", *args]), ctl.EXIT_REFUSED)
                self.assertFalse(json.loads(output.getvalue())["ok"])
                request.assert_called_once()
                self.assertEqual(request.call_args.args[1], {"command": "capabilities"})

        with patch.object(ctl, "request") as request, redirect_stdout(io.StringIO()):
            request.side_effect = [{"ok": True, "features": ["clipScope", "backupSource"]}, {"ok": True}]
            self.assertEqual(ctl.main(["--json", *add, *scope]), ctl.EXIT_OK)
            self.assertEqual([call.args[1] for call in request.call_args_list],
                             [{"command": "capabilities"}, {**payload, "day": "2026-12-29"}])

        with patch.object(ctl, "request", return_value={"ok": True}) as request, redirect_stdout(io.StringIO()):
            self.assertEqual(ctl.main(["--json", "backup", "add", "C001"]), ctl.EXIT_OK)
            request.assert_called_once()
            self.assertEqual(request.call_args.args[1], {"command": "add-backup", "roll": "C001"})

    def test_exact_source_from_cli(self):
        parser = ctl.build_parser()
        folder = "A/Production day 1/C001"
        args = parser.parse_args(["backup", "add", "C001", "--day", "2026-12-29", "--from", folder])
        self.assertEqual(args.make(args), {"command": "add-backup", "roll": "C001", "day": "2026-12-29",
                                           "from": os.path.abspath(folder)})
        args = parser.parse_args(["backup", "add", "C001"])
        self.assertNotIn("from", args.make(args))
        args = parser.parse_args(["backup", "sources", "C001"])
        self.assertEqual(args.make(args), {"command": "backup-sources", "roll": "C001"})
        with patch.object(ctl, "request") as request, self.assertRaises(SystemExit), patch("sys.stderr", io.StringIO()):
            try:
                ctl.main(["backup", "add", "C001", "--from", ""])
            finally:
                request.assert_not_called()

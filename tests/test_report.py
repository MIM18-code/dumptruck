"""The headless receipt printer must finish without the operator's browser profile."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from dumptruck import report


class ReceiptPrintTest(unittest.TestCase):
    def test_mac_print_uses_a_private_disposable_profile_and_checks_the_exit(self):
        with tempfile.TemporaryDirectory() as root:
            page = Path(root) / "A #1.html"
            page.write_text("<p>Receipt</p>")
            pdf = page.with_suffix(".pdf")
            profiles = []

            def run(args, **_):
                self.assertIn("--use-mock-keychain", args)
                self.assertEqual(args[-1], page.absolute().as_uri())
                profile = Path(next(arg.split("=", 1)[1] for arg in args
                                    if arg.startswith("--user-data-dir=")))
                self.assertTrue(profile.is_dir())
                self.assertEqual(profile.stat().st_mode & 0o077, 0)
                self.assertNotIn(profile, profiles)
                profiles.append(profile)
                pdf.write_bytes(b"%PDF-test")
                return subprocess.CompletedProcess(args, 2 if len(profiles) == 1 else 0,
                                                   stderr=b"Chrome shutdown")

            with patch.object(report, "CHROME_PATHS", (str(page),)), \
                    patch.object(report.platform, "system", return_value="Darwin"), \
                    patch.object(report.subprocess, "run", side_effect=run):
                ok, reason = report.html_to_pdf_detail(str(page), str(pdf))
                self.assertFalse(ok)
                self.assertIn("Chrome exited 2", reason)
                pdf.unlink()
                self.assertEqual(report.html_to_pdf_detail(str(page), str(pdf)), (True, ""))
            self.assertEqual(len(profiles), 2)
            self.assertTrue(all(not p.exists() for p in profiles))

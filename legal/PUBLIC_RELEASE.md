# Public release procedure

The maintainer selected Apache-2.0 for Dumptruck's original code and project
assets. See `LICENSE`, `NOTICE`, and `THIRD_PARTY_NOTICES.md`. Proprietary camera
components retain separate terms and are not covered by the Apache grant.

## Source release

Run `python3 packaging/make_source_release.py`. The explicit file list exports
current working files with a SHA-256 manifest. It omits Git history, proprietary
SDK helper sources, vendor files, research, and private review reports. Artwork
and sounds are included based on the maintainer's confirmation of their origin.

Publish only the reviewed export to the public repository. Keep the development
repository and its history private. Build the extracted archive in a new folder
and verify the hashes in `SOURCE_SHA256SUMS` first. The public formula must
point to the public source repository.

Contributors must have the right to submit their work under Apache-2.0. Retain
third-party notices and disclose borrowed code. Apache section 5 governs
contributions unless a separate agreement provides otherwise.

## Downloadable application

Run `python3 packaging/prepare_runtime.py`, then follow the
[packaging instructions](../packaging/PUBLIC_RELEASE.md). For distribution,
set `DUMPTRUCK_NOTARIZE=1`. The builder requires a Developer ID Application
identity and a working notarytool profile. It signs, notarizes and staples
the app first and then the disk image. The app includes Python, FFmpeg,
artwork, sounds, dependency notices and FFmpeg's source and build script.

From the private checkout, set `DUMPTRUCK_CAMERA_HELPERS=1` when building to
include compiled RED and Blackmagic helpers under separate component terms.
The public checkout cannot compile SDK-derived sources it does not contain.
End users of a candidate with those helpers need no compiler or SDK install.

Keep the downloaded art-cmd tool out of the app. Distribution builds may include
the ARRI Image SDK runtime with `DUMPTRUCK_ARRI_APPROVED=1` under the Partner
Program permission recorded on 2026-10-12. A prototype built with
`DUMPTRUCK_ARRI_TEST=1` goes only to ARRI for review.

Review the camera terms, the app's acceptance process and the vendor notices
against the agreements before distributing the mixed-license app. Test the
exact public image with `tests/bundle_smoke.py --release --match-source`.
Set `DUMPTRUCK_ARRI_APPROVED=1` for an image that includes the ARRI runtime.
Review private images and Homebrew bottles separately.

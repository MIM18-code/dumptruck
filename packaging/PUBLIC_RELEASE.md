# Application packaging

These are the public release build paths. Private builds use the separate
`packaging/dumptruck.rb` and `packaging/make_dmg.sh` in the private checkout.
The public source archive does not include those private recipes.

Dumptruck's original source and project assets are Apache-2.0. Proprietary
camera binaries retain separate terms. See `THIRD_PARTY_NOTICES.md`.

## Self-contained local candidate

Build on Apple Silicon macOS with Xcode Command Line Tools and Python 3.11 or
later for the packaging scripts:

```sh
python3 packaging/prepare_runtime.py
DUMPTRUCK_NOTARIZE=0 DUMPTRUCK_CAMERA_HELPERS=1 DUMPTRUCK_ARRI_APPROVED=1 packaging/make_public_dmg.sh
```

The first command downloads only pinned upstream inputs and checks SHA-256
hashes. It prepares Python with its dependency notices, builds FFmpeg and
FFprobe without GPL/nonfree/external codec libraries, and includes FFmpeg's
source and build script. Build logs and prepared runtimes stay under the
ignored `packaging/vendor/` directory. Failed builds retain their logs.

The second command includes the private RED, Blackmagic and ARRI helpers and
requires the RED R3D SDK (private checkout only), the Blackmagic RAW SDK
installed under Applications, and the ARRI runtime in `tools/vendor/arri`
(private checkout only). `DUMPTRUCK_ARRI_APPROVED=1` bundles the ARRI runtime
under ARRI's Partner Program permission recorded on 2026-10-12. Without it the build leaves ARRI out. `DUMPTRUCK_ARRI_TEST=1` builds a labelled
arri-test bundle for ARRI's review only, never for a public channel. Omit both
`DUMPTRUCK_CAMERA_HELPERS=1` and `DUMPTRUCK_ARRI_APPROVED=1` to build the open core without proprietary
helpers. Download recipients never compile those helpers.

The output is a new, timestamped DMG in `packaging/dist/`. Previous candidates
are not overwritten. The builder validates the runtime inventory and signs our
executables. It preserves vendor signatures and signs the ad hoc JPEG XS plug-in
when the ARRI runtime is present. It copies artwork
and sounds into the app. FFmpeg source and dependency notices are accessible
inside `Contents/Resources/engine/legal/`.

The local command skips notarization. Check that build with
`DUMPTRUCK_ARRI_APPROVED=1 python3 tests/bundle_smoke.py --match-source <dmg>`.
For a build without the proprietary helpers, leave the ARRI flags unset and
run `python3 tests/bundle_smoke.py --without-camera-helpers --match-source <dmg>`.
This also checks that the bundle contains no camera helper or vendor runtime.
Both DMG recipes copy the engine modules listed in `public-source-files.txt`
and refuse unlisted modules or symlinks. A prepared runtime must match this
checkout's dependency pins and FFmpeg build script.

## Signed release

For release, run the build again with `DUMPTRUCK_NOTARIZE=1`. This submits
the app and disk image to Apple. Test the resulting file before publication.

Signing uses `packaging/release_signing.sh`. With a "Developer ID
Application" identity in the keychain, every executable gets the hardened
runtime and a secure timestamp. The app is notarized and stapled first, then
the DMG that holds it, so a copy that Homebrew or a drag takes out of the DMG
still opens without asking Apple's servers. Both go through
the first notarytool keychain profile that answers: `DUMPTRUCK_NOTARY_PROFILE`
if set, else `dumptruck-notary`, else `backlot-notary` (the shared MindInMotion
profile). A keychain profile stops working while the screen is locked. An App Store
Connect API key keeps working: set `APPLE_API_KEY` (path to the `.p8` file),
`APPLE_API_KEY_ID` and `APPLE_API_ISSUER`, and the scripts use the key first.
Run a release build under `caffeinate -dims` so the Mac stays awake.
Without a key, create a profile once:

```sh
xcrun notarytool store-credentials dumptruck-notary \
    --apple-id <developer account> --team-id <TEAMID>
```

An explicit `DUMPTRUCK_NOTARIZE=1` requires a Developer ID Application
identity. Without one, set `DUMPTRUCK_NOTARIZE=0` for a local test.
Check a notarized candidate with
`DUMPTRUCK_ARRI_APPROVED=1 python3 tests/bundle_smoke.py --release --match-source <dmg>`. The
smoke test checks the ARRI parts only when that flag matches the build, so set
it for a build made with it.

Public releases since v0.5.7-beta bundle ARRI's runtime, built with
`DUMPTRUCK_ARRI_APPROVED=1` under the permission recorded on 2026-10-12.
Review camera terms before each release. The smoke test compares the terms
inside the app and on the image, checks the notices and compares the version
in About with the packaged ARRI helper. It also checks that a direct engine
launch leaves the bundled helpers off. Existing installations of ARRI
Reference Tool and REDline remain usable.

## In-app updates

For a public beta, attach the final signed and stapled candidate to the
`v<version>-beta` GitHub release as `Dumptruck-<version>-beta-arm64.dmg`.
Rename the file only after signing. The updater checks the GitHub asset
digest, the original signed image identifier, the Developer ID, notarization,
app identifier, channel and version. Keep the timestamped candidate naming
in the build script. Test the actual download before announcing the release.

The smoke test runs a two-folder transfer, compares the receipts, checks the
copies and verifies that a same-size edit fails verification. Set
`DUMPTRUCK_ARRI_SAMPLE`, `DUMPTRUCK_R3D_SAMPLE` and `DUMPTRUCK_BRAW_SAMPLE`
to local clip paths to check each native helper and decode the resulting
JPEG. The test reports skipped formats. Keep sample footage out of the export.

## Source installation through Homebrew

The formula installs Python and FFmpeg separately and builds the open core.
It carries Apache-2.0 metadata and all project notices. It does not build or
copy proprietary helpers. Do not publish bottles without reviewing their
actual contents and accompanying terms.

Generate the reviewed archive:

```sh
python3 packaging/make_source_release.py
```

Use the printed absolute archive path below:

```sh
archive="/absolute/path/to/dumptruck-source-HASH.tar.gz"
formula_uri="$(brew ruby -ruri -e \
  'puts "file://#{URI::DEFAULT_PARSER.escape(File.expand_path(ARGV.fetch(0)))}"' \
  packaging/public/dumptruck.rb)"
HOMEBREW_DUMPTRUCK_LOCAL_ARCHIVE="$archive" \
HOMEBREW_DUMPTRUCK_LOCAL_ARCHIVE_SHA256="$(shasum -a 256 "$archive" | awk '{print $1}')" \
HOMEBREW_DEVELOPER=1 \
  brew install --build-from-source --formula "$formula_uri"
```

The app installs at `$(brew --prefix)/opt/dumptruck/Dumptruck.app`. The formula
records the engine path so the app can move to Applications.

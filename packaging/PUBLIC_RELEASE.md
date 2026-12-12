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
DUMPTRUCK_CAMERA_HELPERS=1 DUMPTRUCK_ARRI_APPROVED=1 packaging/make_public_dmg.sh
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
arri-test bundle for ARRI's review only, never for a public channel. Omit
`DUMPTRUCK_CAMERA_HELPERS=1` to build the open core without proprietary
helpers. Download recipients never compile those helpers.

The output is a new, timestamped DMG in `packaging/dist/`. Previous candidates
are not overwritten. The builder validates the runtime inventory, signs our
executables, and preserves the original vendor runtime bytes. It copies artwork
and sounds into the app. FFmpeg source and dependency notices are accessible
inside `Contents/Resources/engine/legal/`.

Signing uses `packaging/release_signing.sh`. With a "Developer ID
Application" identity in the keychain, every executable gets the hardened
runtime and a secure timestamp. The app is notarized and stapled first, then
the DMG that holds it, so a copy that Homebrew or a drag takes out of the DMG
still opens without asking Apple's servers. Both go through
the first notarytool keychain profile that answers: `DUMPTRUCK_NOTARY_PROFILE`
if set, else `dumptruck-notary`, else `backlot-notary` (the shared MindInMotion
profile). Create a profile once:

```sh
xcrun notarytool store-credentials dumptruck-notary \
    --apple-id <developer account> --team-id <TEAMID>
```

Without a Developer ID identity the builder falls back to local signing and
skips notarization. Check a notarized candidate with
`DUMPTRUCK_ARRI_APPROVED=1 python3 tests/bundle_smoke.py --release <dmg>`. The
smoke test checks the ARRI parts only when that flag matches the build, so set
it for a build made with it.

Public releases since v0.5.7-beta bundle ARRI's runtime, built with
`DUMPTRUCK_ARRI_APPROVED=1` under the permission recorded on 2026-10-12.
Camera-component terms still need review before each release. Existing installations of ARRI
Reference Tool and REDline remain usable. The original full FFmpeg ZIP inputs
are no longer used by this recipe.

## In-app updates

For a public beta, attach the final signed and stapled candidate to the
`v<version>-beta` GitHub release as `Dumptruck-<version>-beta-arm64.dmg`.
Rename the file only after signing. The updater checks the GitHub asset
digest, the original signed image identifier, the Developer ID, notarization,
app identifier, channel and version. Keep the timestamped candidate naming
in the build script. Test the actual download before announcing the release.

Set `DUMPTRUCK_ARRI_SAMPLE` to the path of a local ARRIRAW MXF to include a
direct native thumbnail test in the public bundle checks. No sample footage
belongs in the export.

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

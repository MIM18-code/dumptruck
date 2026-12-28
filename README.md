# Dumptruck

Checksum-verified camera media offloading for macOS. Dumptruck copies media to
backup drives, verifies the copies, and records the results in reports and
ASC MHL manifests. The app has no erase function.

To back up a whole card, select its mounted volume. If you select a folder
or individual files, Dumptruck can verify that selection. **Keep the card.**
Other folders or files may still need to be copied.

"VERIFIED · SAFE TO CLEAR" records that a whole-volume job met the verification
criteria at the time of the check. Later changes or hardware failures can
invalidate that result. Check the current card status, your copies and your
backup requirements before erasing any original media. The software is
provided without warranty under the terms of [Apache-2.0](LICENSE).

Wait until the job finishes, including its reports. Dumptruck checks the
card and the copies again before it gives clearance. It holds the card if
it cannot identify the source disk, confirm that the backups are separate,
or confirm that a local read bypassed the Mac's cache. A server or drive
can still use its own cache.

The receipt records the checks when Dumptruck wrote it. If the card or a
backup changed during report delivery, the final job status takes precedence.
For scripts using `--json`, wait for `offload_complete` and a successful
process exit. An earlier `attestation` can be withdrawn before the job ends.

## Shoot Day

Open **Shoot Day** with **Shift-Command-D**. Set the project name in
**Settings > Organize**. Use today's date or set a fixed date for an
overnight shoot.

- **Project settings** lets you require two or three independent verified
  copies, picture and sound QC, and editorial sign-off. Each job keeps the
  rules it started with. Record each reviewer's name while the original
  card and backups are still connected. Approvals are manual
  entries saved on this Mac. They cannot override a failed check.
  If you quit or eject before sign-off, connect the card and its drives and
  press **Check Card and Resume Review** in the roll's details. Dumptruck reads
  the card and every copy again. The review resumes only if they match the
  original offload. Otherwise the card stays held and Dumptruck shows why.
- **Roll call** groups expected rolls by camera or sound unit. Enter the
  labels you expect, mark arrivals, and use the same labels for offloads.
  Track missing cards, record who received each drive and log the return
  of a cleared card. The list and CSV distinguish whole cards from folders
  and selected files. Send the CSV with the original receipts to include
  archive locations, later approvals and handoffs.
- **Clips** searches local receipts across shoot days, including disconnected
  backups and files saved under numbered names. Select a mounted copy to
  play or scrub supported picture and sound, use Quick Look, flag a take
  or add notes. A listed path records where the file was at offload. Run a check to
  confirm the bytes currently at that location.
- **Verify and repair** scans the ASC MHL rolls under a drive or project
  folder. Select a damaged roll, choose another copy of it and confirm the
  repair. Dumptruck reads only the replacement files from that copy, not the
  whole roll. It checks each one against the original record,
  preserves displaced files outside the outermost roll and verifies the
  repaired roll again. Allow free space for all replacements. An interruption
  can leave a partially restored roll. Check the roll and the **Recovered
  originals** folder before use. On exFAT and FAT, keep the damaged roll and
  make a fresh copy in another folder. These drives lack the file operations
  Dumptruck needs to prevent accidental overwrites during a repair.
- **Backup queue** can copy newly verified rolls to a separate drive or
  mounted network share. Choose an archive folder to opt in. Dumptruck
  waits for the saved folders and an idle transfer queue while the app is
  open. Automatic backups turn on rechecking of existing files for new
  offloads. The archive job checks the source against the original local
  receipt and ASC MHL, then verifies the archive. This later transfer cannot
  release a card. **Archives left** sits beside the missing rolls in Roll
  call and counts archive copies that are waiting, copying or failed. The CSV
  lists them too.

For technical QC, choose **Check Clip** or **Check Roll** in Clips. Dumptruck
compares recorded checksums, decodes supported picture and audio, and flags
read errors, short streams, timestamp gaps, changes in format or frame rate,
and timecode jumps in recognized continuous segments. Roll checks can spot
numbering gaps in RED and GoPro segments and numbered frame sequences. They
cannot infer missing independent takes or missing material at the end of
a recording. Check unsupported RAW formats with the camera software.
Review focus, exposure, sound and content before approving QC.

A camera can record a damaged frame that FFmpeg plays and Final Cut Pro or
DaVinci Resolve cannot render. Copy verification cannot find it, because the
copy matches what the card holds. So QC checks the picture data in two more
ways and lists the timecode of each bad frame:

- **ProRes:** every slice of every frame is checked for broken compressed
  data. The result is the same on every Mac.
- **ProRes, H.264 and HEVC:** clips are also decoded with Apple's
  VideoToolbox, which editing apps use on a Mac. A frame counts as rejected
  after two passes. Which damaged frames it rejects depends on the Mac.

**Quick Check Roll** runs only these steps, on ProRes clips. It skips sound,
timecode and checksums and takes far less time than **Check Roll**. Neither
check runs during an offload. Run one before you erase a card that matters or
came from a camera that has been acting up. If a step cannot run, the result
says so. A pass means the checks that ran found no errors. Watch the footage
to judge the picture and listen to the sound.

If a check finds damaged frames and the copy still matches its checksum, press
**Reread Clip from Card** while the card is connected. Dumptruck reads only the
damaged clips from the card, up to twice, and compares them with the original
checksum:

- **Recorded damaged:** the card returned the same data. Another offload will
  not fix it, and the card's clearance does not change.
- **Read error:** two reads did not match the copy. The card is held. Try
  another reader or cable and offload the card again under a new name. Reusing
  the old name keeps the bad copy.

Dumptruck compares incoming ASC MHL records with the source, including
nested rolls and selected clips. A mismatch on a shuttle or folder prevents
writing a new ASC MHL manifest. For a whole card, Dumptruck also tries to recover the readable
bytes of a conflicting clip into a separate file ending in `.mismatch`.
The file fails verification and stays out of new checksum records. If the
whole card's history is unreadable, Dumptruck copies for recovery without
writing a new ASC MHL manifest. Keep the card in either case.

When a camera rewrites a file at wrap, Dumptruck keeps both versions.
The older version must still match its own checksum record. A damaged
original or one with no prior record holds the card even if the newer
numbered copy verifies.

If a roll on a shuttle has a newer ASC MHL history than a previous copy,
use a new shuttle label. Dumptruck checks the nested checksum lists before
copying so both versions can verify independently.

## Install

Download `Dumptruck-<version>-beta-arm64.dmg` from the
[GitHub releases](https://github.com/MIM18-code/dumptruck/releases) page and
drag the app to Applications, or run
`brew install --cask mim18-code/dumptruck/dumptruck`. To update a cask
install, run `brew upgrade --cask dumptruck`. The cask installs the app only.

## Update the app

From 0.6.9 on, choose **Dumptruck > Check for Updates…**. Click **Download
Update**, then **Install and Relaunch** when the queue is empty and verification
and drive ejections have finished. The daily check can be turned off in
**Settings > Display**. It never installs an update on its own.

Use a standalone copy of Dumptruck.app in Applications. A private copy stays
private. For a private download, sign in to the GitHub CLI with access to
the private release or use **Choose Disk Image…** to open the matching private
installer. If you built from source, update from source. For Homebrew installs,
use Homebrew to keep its version record current.

Earlier versions need one manual update to get the installer. Download the
matching edition and replace the app when all transfers have finished.

## Build from source

Requires macOS 14 or later, Xcode Command Line Tools, Python 3.13, and Homebrew.
The current build workflow targets Apple Silicon.

```sh
xcode-select --install
brew install python@3.13 ffmpeg
python3.13 -m venv .venv
.venv/bin/python -m pip install xxhash==4.0.1
ln -s "$(brew --prefix ffmpeg)/bin/ffmpeg" .venv/bin/ffmpeg
ln -s "$(brew --prefix ffmpeg)/bin/ffprobe" .venv/bin/ffprobe
DumptruckApp/make_app.sh
open DumptruckApp/build/Dumptruck.app
```

Keep the app in this checkout so it can find the engine. For a separately
installed app and engine, use the [public packaging instructions](packaging/PUBLIC_RELEASE.md).
The private checkout also has its original Homebrew workflow in
`packaging/README.md`, with native RED/BRAW helper builds and full Homebrew FFmpeg.
The CLI runs with `.venv/bin/python -m dumptruck.cli --help`.

A source build uses a local signing identity when available and otherwise an
ad-hoc signature, and is not notarized. The [public packaging recipe](packaging/PUBLIC_RELEASE.md)
builds a self-contained DMG with Python, FFmpeg, and optional native camera
helpers, and signs and notarizes it when a Developer ID identity is installed.
Bundled camera helpers stay off until the user agrees to their terms in the app.
To review or change that choice, open **Dumptruck > Camera Component Terms**.
If the terms change, Dumptruck asks again. If the file is missing, you can
still copy and verify footage. Launching the embedded engine directly leaves
the helpers off. Use `dumptruck-ctl` to run an offload through the app.
The public DMG bundles ARRI's runtime when it is built with
`DUMPTRUCK_ARRI_APPROVED=1`; see the [release procedure](legal/PUBLIC_RELEASE.md).

## Scripting the running app

`dumptruck-ctl` does what the open app's buttons do, from a shell or an
agent. It covers offloads, batches, presets, the queue, sign-off, Shoot Day,
the clip list, media and drive checks, repairs, history, reports, settings and
updates. Work started this way shows in the window, Job History and the
verdicts, and follows the same rules. A refused command prints the reason the
window would show and exits 1. `dumptruck-ctl --help` lists every command.
If the queue is on hold or another transfer has to finish first, `start` says
the card is queued.

Commands need `--confirm` to stop a transfer, empty the batch, delete a preset,
cancel an archive copy, repair a roll, install an update, replace the job
history or record a sign-off. Saving over a preset needs `--replace`. Saving
over a file needs `--overwrite`. An eject the app would warn about needs `--confirm`, or `--force` while a transfer is
reading or writing that volume, where ejecting can damage the copy in
progress. A finished Fast-mode or failed run is not in progress, so its card
ejects with `--confirm`.

```sh
dumptruck-ctl status
dumptruck-ctl stage A001 --label A001     # a volume name or an absolute path
dumptruck-ctl add-dest "Crucial X10 Pro"
dumptruck-ctl mirror "Crucial X10 Pro/Show/11232026"   # drive name first, or /Volumes/…
dumptruck-ctl start --wait 30             # retries while the card is still being read
dumptruck-ctl wait A001                   # exits 0 only when verified and the copies are rechecked
dumptruck-ctl eject A001
```

Sign-off, Shoot Day and checks work the same way:

```sh
dumptruck-ctl project --copies 3 --qc on --archive /Volumes/Archive/Show
dumptruck-ctl expect A001 A002 --unit "Camera A"
dumptruck-ctl approve A001 qc --by "Ann Lee" --confirm
dumptruck-ctl rolls --issues
dumptruck-ctl check-roll A001             # exits 0 only when nothing is wrong
dumptruck-ctl check-drive "Crucial X10 Pro"
dumptruck-ctl repair "/Volumes/Crucial X10 Pro/A001" --from /Volumes/Archive/Show/A001 --confirm
```

`approve` signs for the person named with `--by`. Run it only after that
person has said they approve that card. The last sign-off looks for changes on
the card and copies first, like the button. The roll's log records that the
sign-off came from the command line. Checks print their progress and end with the result;
`--no-wait` returns at once and `dumptruck-ctl task` reads the result later.

Three things stay in the window: typing the webhook secret, accepting the
camera makers' terms and playing clips.

`status`, `add-dest`, `stage` and `mirror` print where the card will land,
for example `card lands in: /Volumes/X9/Show/11232026/Raws/A001`. The
Organize template (Settings, `{Project}/Raws` by default) adds its folder
under the mirrored folder, so mirroring a folder that already ends in `Raws`
gives `…/Raws/Raws/A001`; the reply notes a folder name that repeats. A
mirrored folder may be a full path, a path that starts with the drive's name
(`X9/Show/11232026`), or a folder inside the one staged destination drive
(`Show/11232026`).

`start --verify fast` runs that one job in Fast mode (size check only) and
`--verify full` in full verification, without changing the saved
Verification setting. A Fast-mode job ends COPIED · NOT VERIFIED, never
VERIFIED, so `wait` exits 5 when such a job finished with every file copied
and none failed, and `wait --accept-copied` exits 0 for it. A verified job
the window shows amber (a file left behind, the card changed mid-copy, a
failed flush, damage found later) exits 1, Fast or full. Exit 0 does not mean
the card can be cleared: the job line says "Keep the card" when it can't, and
`dumptruck-ctl job A001` lists the reasons. Ctrl-C ends `wait`, not the copy.

The source Homebrew formula installs `dumptruck-ctl`; the cask and the DMG
install only the app. From an app bundle, run
`/Applications/Dumptruck.app/Contents/Resources/engine/.venv/bin/python /Applications/Dumptruck.app/Contents/Resources/engine/dumptruck/ctl.py`,
and from a checkout, `python3 dumptruck/ctl.py`. `--json` prints the app's
reply as is and goes before or after the command.

The app listens on a Unix socket at
`~/Library/Application Support/Dumptruck/control.sock` (mode 0600, current user
only, no network listener). `DUMPTRUCK_HOME` moves it to
`$DUMPTRUCK_HOME/control.sock`, `DUMPTRUCK_CONTROL_SOCKET` names another path,
and `DUMPTRUCK_CONTROL_SOCKET=off` turns it off.

## Included code

- Python engine in `dumptruck/`, with copy verification, generation history,
  ASC MHL v2.0, and legacy MHL v1.1 support.
- Native SwiftUI app in `DumptruckApp/`, with checksum and report views, queue controls,
  history, and optional remote notifications.
- HTML and PDF reports and JSON receipts for offload results.

The public source package includes the project artwork and sounds. See
[asset credits](assets/PROVENANCE.md). Proprietary SDK helpers are excluded.
ARRI Reference Tool and REDline integration
remain available when those vendor applications are installed separately. FFmpeg supplies optional media metadata and
thumbnails through a separate installation. These extras do not control the
copy verification verdict.

## Verification

The adversarial suite also uses ASC's separately installed schema validator.

```sh
.venv/bin/python -m pip install ascmhl==1.2
.venv/bin/python tests/adversarial.py
.venv/bin/python tests/cards_and_identity.py
.venv/bin/python -m unittest discover -s tests -p 'test_*.py'
DumptruckApp/run_checks.sh
cd DumptruckApp
swift build -c release
```

## License and release

Dumptruck's original public code is Apache-2.0, selected by its maintainer.
See [LICENSE](LICENSE), [NOTICE](NOTICE), and
[third-party notices](THIRD_PARTY_NOTICES.md). Third-party components retain
their own licenses. Product and vendor names do not imply endorsement.

See [data handling](PRIVACY.md) before sharing reports or enabling webhooks.
The [public release procedure](legal/PUBLIC_RELEASE.md) explains how to export
reviewed source without private files or Git history. The private development
repository must not be made public without resolving the remaining audit items.

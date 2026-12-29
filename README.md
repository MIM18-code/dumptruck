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
If Dumptruck detects a write but can only identify the drive, it withdraws
verification for every copy on that drive. Keep the card and copy it again.

If you count files from the engine’s JSON output, a later `file_failed` can
withdraw a `file_done` result. Its `withdrawn` field names the folder and
the previous file status. On a failed job, `invalidated_destinations` in
`offload_complete` lists any folders that lost verification as a whole.

For scripts using `--json`, wait for `offload_complete` and a successful
process exit. An earlier `attestation` can be withdrawn before the job ends.

**Empty clips**

An empty camera clip can match its backup exactly. Dumptruck copies the
file as recorded, shows a warning and leaves the card mounted even when
automatic eject is on. Check with the camera team before clearing the
card. Empty sidecars do not trigger this warning. A zero-byte clip does
not change the checksum verdict.

An empty clip makes `dumptruck-ctl wait` exit 1, even with
`--accept-copied`. Run `dumptruck-ctl job A001 --json` to check
`emptyClipCount` and `needsAttention`. The receipt uses `empty_clip_count`.

For `offload --json`, read `safe_to_clear` on the last `offload_complete`
event after a successful exit. If the field is false or missing, keep the
card. The older `safe_to_wipe_source` field must match the last copy
attestation. It can be true when the media warning says to keep the card.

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
  archive locations, later approvals and handoffs. **Awaiting approval**
  shows verified whole cards that still need QC or editorial sign-off.
  **Only issues** lists problems with rolls and archive copies. **Export CSV**
  includes only the rolls shown, with their notes, locations and handoffs.
- **Clips** searches local receipts across shoot days, including disconnected
  backups and files saved under numbered names. Select a mounted copy to
  play or scrub supported picture and sound, use Quick Look, flag a take
  or add notes. A listed path records where the file was at offload. Run a check to
  confirm the bytes currently at that location. Unfinished clip and roll
  notes stay in place while you switch rows. Click **Save Notes** or
  **Save Details** before quitting. If someone else changed a note,
  compare both versions before replacing the saved text.
- **Verify and repair** scans the ASC MHL rolls under a drive or project
  folder. Select a damaged roll, choose another copy of it and confirm the
  repair. Dumptruck checks each replacement against the original checksums.
  If it can't read the backup record or a replacement fails, it may check
  the whole backup roll and withdraw clearance. It keeps displaced files
  outside the outermost roll and verifies the repaired roll again. Allow free space for all replacements. An interruption
  can leave a partially restored roll. Check the roll and the **Recovered
  originals** folder before use. On exFAT and FAT, keep the damaged roll and
  make a fresh copy in another folder. These drives lack the file operations
  Dumptruck needs to prevent accidental overwrites during a repair.
- In **Shoot Day > Backup queue**, choose an archive folder on another drive
  or a mounted network share. Leave Dumptruck open. Newly verified rolls
  queue automatically. New offloads recheck files already on the drives.
  Each archive job checks the source against its original local receipt
  and ASC MHL, then verifies the new copy. It never releases a card.
  **Archives left** sits beside the missing rolls in Roll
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

If a file changes during a check, Dumptruck cannot give it a clean result,
even if the file later has the same size and timestamp. Finish copying or editing
the clip, then run the check again.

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

Open Dumptruck. If you installed the app in Applications, run these lines
in Terminal. The first one puts this copy of the command on your path for
the current Terminal session.

```sh
export PATH="/Applications/Dumptruck.app/Contents/Resources/bin:$PATH"
dumptruck-ctl status
```

For an agent that needs an executable path, use
`/Applications/Dumptruck.app/Contents/Resources/bin/dumptruck-ctl`.
If you move the app, choose **Help > Show Agent Command in Finder** to find
the new path. Agents can also read `state.app.controlExecutable` from
`status --json` in a packaged app. The Homebrew source formula
installs `dumptruck-ctl` on your path. In a checkout, use
`python3 dumptruck/ctl.py`. Run `dumptruck-ctl --help`
for the syntax and `dumptruck-ctl capabilities --json` for the commands
the running app understands. Add `--json` before or after a command to get
the app's reply as JSON. A refusal exits 1 and tells you why. A script or agent
uses the same checks as the app window.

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
dumptruck-ctl start --wait 30 --json      # wait for the initial card read
```

Use each `jobs[].id` in the reply to follow the right transfer. Labels can
repeat or gain a suffix. A job can be in the queue before copying starts.
The job's `cardFolders` lists the paths chosen at Start.

```sh
dumptruck-ctl wait "$job_id" --json       # set job_id to the returned ID first
dumptruck-ctl job "$job_id" --json
```

Check the current verdict before returning a card. **Keep the card** if
the app says to, even after a successful copy.

### Shoot Day and checks

```sh
dumptruck-ctl project --copies 3 --qc on --archive /Volumes/Archive/Show
dumptruck-ctl expect A001 A002 --unit "Camera A"
dumptruck-ctl rolls --issues
dumptruck-ctl rolls --pending-approvals
dumptruck-ctl clips --project Show --day 2026-10-02 --json
dumptruck-ctl clip-note "$clip_id" --project Show --day 2026-10-02 --notes "Best take"
dumptruck-ctl check-roll A001             # exits 0 only when nothing is wrong
dumptruck-ctl check-drive "Crucial X10 Pro" --no-wait --json
dumptruck-ctl task drive --id "$task_id" --json
```

`approve` signs for the person named with `--by`. Run it only after that
person has said they approve that card. The last sign-off looks for changes on
the card and copies first, like the button. The roll's log records that the
sign-off came from the command line.

Clip commands search the entire catalog by default. Limit them with
`--project`, `--day` or `--roll`. If two clips have the same name, use
`clips.rows[].id` from the search result as `clip_id`. Even an exact ID
must match the filters you gave.

Checks normally print their progress until they finish. With `--no-wait --json`,
set `task_id` to the returned `task.id`. Use `task drive --id "$task_id"` to
read its status or `stop-task drive --id "$task_id"` to stop it. Both refuse
if a different check has taken its place. A long issue list shows up to 50
lines. Check `issueCount` and `issuesTruncated` before treating it as complete.

Three things stay in the window: typing the webhook secret, accepting the
camera makers' terms and playing clips.

`status`, `add-dest`, `stage` and `mirror` print where the card will land,
for example `card lands in: /Volumes/X9/Show/11232026/Raws/A001`. The
Organize template (Settings, `{Project}/Raws` by default) adds its folder
under the mirrored folder, so mirroring a folder that already ends in `Raws`
gives `…/Raws/Raws/A001`; the reply notes a folder name that repeats. A
mirrored folder may be a full path, a path that starts with the drive's name
(`X9/Show/11232026`), or a folder inside the one staged destination drive
(`Show/11232026`). A template that uses `{JobID}` shows a preview until
Start assigns the ID. To follow a transfer, use the ID from Start.

`start --verify fast` runs that one job in Fast mode (size check only) and
`--verify full` in full verification, without changing the saved
Verification setting. A Fast-mode job ends COPIED · NOT VERIFIED, never
VERIFIED, so `wait` exits 5 when such a job finished with every file copied
and none failed. With `--accept-copied` that same result exits 0. A verified job
the window shows amber (a file left behind, the card changed mid-copy, a
failed flush, damage found later) exits 1, Fast or full. Exit 0 does not mean
the card can be cleared. Check `safeToClear` in `job "$job_id" --json`
and the current verdict in the app.

`dumptruck-ctl wait "$job_id" --timeout 60 --json` waits up to a minute,
including time spent checking the copies. If time runs out, it exits 4 and
returns `ok: false` with the last job details it received. Run `wait` again
with the same ID. A timeout or Ctrl-C ends the wait. The copy continues.

Run `dumptruck-ctl wait "$job_id" --events` for live progress, one JSON object
per line. Each `progress` line shows counts and activity. Wait for `result`
and check `exitCode`. Never clear a card from progress alone. Check
`safeToClear` on the current job and the app’s verdict first. Use `--json`
for a single reply.

The app listens on a Unix socket at
`~/Library/Application Support/Dumptruck/control.sock` (mode 0600, current user
only, no network listener). `DUMPTRUCK_HOME` moves it to
`$DUMPTRUCK_HOME/control.sock`, `DUMPTRUCK_CONTROL_SOCKET` names another path,
and `DUMPTRUCK_CONTROL_SOCKET=off` turns it off.

### Choose the copy for an archive

For a previous offload, choose **Earlier roll** in **Shoot Day > Backup queue**.
**From** shows the connected copies and the one **Auto** recommends. To use
a different copy, pick its roll folder and click **Queue Backup**. **Retry**
waits for the same source and archive folders.

Auto prefers a different volume from the archive when it can identify one.
It favors an SSD. When all the remaining copies have measured read speeds,
it switches to a faster one if the difference exceeds 10%. The speeds come
from the original verification. Short reads may have no measurement.

For new transfers, Dumptruck offers only copies fully checked during the
original run. Choose an archive folder outside every verified roll.

A camera card never waits for an archive backup, even on the same drive. An
archive can start beside a card when Dumptruck can confirm they use separate
local drives. If they share a drive, use a network share, read a selection of
files or use an unidentified drive, the archive waits.
A backup never grants card clearance.
Choose **One transfer at a time** to make all later transfers wait their turn.

```sh
dumptruck-ctl backup sources A001
dumptruck-ctl backup add A001 --from "/Volumes/West/Show/Raws/A001"
dumptruck-ctl backup list --json
```

Use a path returned by `backup sources`. With `--from`, the command checks
that the running app can use that exact folder. If an older version cannot,
nothing is queued. Open the matching version of Dumptruck and try again.
Omit `--from` for Auto. The list shows the saved choice and why a copy is waiting.

### Follow jobs from a local agent

```sh
dumptruck-ctl events --follow
dumptruck-ctl events --after "$last_cursor" --follow
```

The first command writes a snapshot, then one JSON object per change.
Save the cursor only after you process a complete line. Pass it to
`--after` to resume. Omit `--follow` for a single read. An empty response
after a cursor means there were no changes.

- On `snapshot` or `reset`, replace your local job list and `dispatchPaused`
  value. A reset means the app restarted or the cursor is outside the last
  1,024 changes. This feed keeps no permanent history.
- On `job`, replace the entry for that job’s `id`. Two runs can share a
  label. Sort waiting jobs by `queuePosition`, starting at 1. A change
  in order sends a new `job` line for each affected job.
  On `removed`, drop the entry by ID. On `queue`, update
  `dispatchPaused`.
- After a disconnect, a running follower retries from its last cursor.
  Progress is sampled. A completed job or a progress message never
  authorizes clearing a card. Check the current job and follow the
  production’s sign-off rules.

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

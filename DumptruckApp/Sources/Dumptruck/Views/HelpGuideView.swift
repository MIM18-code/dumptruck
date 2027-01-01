import SwiftUI

/// The in-app guide, reachable from the Help menu and ⌘?.
/// Plain prose about what the app does and what its words mean. This window
/// explains; it never mutates state or renders live safety verdicts.
struct HelpGuideView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Group {
                    Text("Dumptruck help")
                        .typeFont(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)

                    section("What this app does", """
                    Dumptruck copies camera cards, folders and files to one \
                    or more destinations. By default it reads each new copy \
                    back and compares its checksum with the source. It never \
                    deletes anything from the card.

                    Simple view (View menu, on by default) shows progress and \
                    the result and leaves out speed graphs and step-by-step \
                    detail. Errors and anything that needs a look always show. \
                    Copying and checking work the same either way.
                    """)

                    section("Your first offload", """
                    1.  Plug in your card. In the list of available drives, choose \
                    Source beside the card to copy the whole card. To copy \
                    less, use Folder… or Files… at the bottom left. Only a whole card can earn SAFE TO CLEAR.

                    2.  Choose Destination beside each backup drive. One drive \
                    works. Clearing the card requires two or three independent \
                    backups, depending on the project. Two partitions count as \
                    at most one. A copy on the source disk counts as zero.

                    A network share (a NAS over SMB, for example) counts as \
                    one drive once its copy is verified, as long as it is \
                    another machine. For SMB, Dumptruck checks which server \
                    the share is actually connected to, so a NAS picked from \
                    Finder's sidebar counts. A share of this Mac itself never \
                    counts, and all network shares together count as one. \
                    For other kinds of share, connect by IP address (Go > \
                    Connect to Server) so Dumptruck can check.

                    3.  Check the card name. Dumptruck uses it for the folder \
                    on each destination. It recognizes a returning card by its \
                    files and suggests the name used last time.

                    4.  Click Start Offload (⌘R). Watch the progress under each \
                    destination. Wait for the verdict before clearing a card.

                    Keep the card and drives connected while paused. Resume \
                    continues the transfer. File > Pause Transfers (⌥⌘P) \
                    pauses or resumes all jobs. Stop Transfer ends the job.
                    """)

                    section("Reading the verdict", """
                    VERIFIED means the new copies passed their checks. A top-up \
                    can skip earlier copies. The card shows how many files were \
                    checked this time and how many were skipped.

                    VERIFIED alone does not mean the card can be cleared. \
                    Keep it until the verdict says SAFE TO CLEAR.

                    VERIFIED AT OFFLOAD is an earlier result. It does not \
                    describe the card or drives as they are now.

                    CHECKING · KEEP CARD means the final check is still running. \
                    Leave the card and backup drives connected.

                    VERIFIED · SAFE TO CLEAR applies to the whole card as it \
                    was copied. Dumptruck confirmed the required independent \
                    backups, checks and approvals. Adding footage or \
                    changing files means you need a new offload. History shows \
                    the result at the time of each job.

                    An empty camera clip can match its backup exactly. \
                    Dumptruck copies the file, shows a warning and leaves the \
                    card mounted even when automatic eject is on. Check with \
                    the camera team before clearing the card.

                    FOLDER VERIFIED · KEEP CARD covers only the selected folder. \
                    To back up the rest, use the folder menu on the source \
                    and choose Use All of followed by the card name.

                    An archive copy duplicates an existing backup on another \
                    drive. ARCHIVE COPY VERIFIED means it matched that backup. \
                    It was read from a backup drive, not the card, so it never \
                    makes a card safe to clear. ARCHIVE COPY FAILED means the \
                    archive drive was too full to start, was unplugged, or \
                    became read-only. It doesn't change the card's own result. \
                    Any other archive failure shows FAILED · KEEP CARD. Read \
                    the failure message to see whether the backup or the \
                    archive drive caused it.

                    VERIFIED · KEEP CARD means a check needs attention. Read the \
                    message under the verdict. If a backup has changed, keep \
                    the original and check the affected drive.

                    COPIED · NOT VERIFIED means Fast mode checked file sizes. \
                    FAILED · KEEP CARD and STOPPED · KEEP CARD mean the job did \
                    not finish successfully. Keep your originals in all three cases.
                    """)

                    section("Same card, more footage", """
                    When you shoot more on a card without formatting, Dumptruck \
                    reuses an earlier folder only when its records confirm the \
                    card and no other card claims that folder. If it can’t confirm \
                    both, it picks a free name such as A001_2. Files it already \
                    verified may be marked trusted and skipped.

                    Nothing already on a destination is overwritten. If a \
                    different file with the same name is there, the card's \
                    file is saved beside it with _2 added (C0001_2).

                    Earlier files need a fresh check before the card can earn \
                    SAFE TO CLEAR. In Full mode, click Recheck Earlier Copies… \
                    when offered. Check the staged source and destinations, \
                    then click Start Offload. You can also enable Re-verify \
                    previously offloaded files in Settings > Transfers before \
                    the next offload.
                    """)

                    section("Batch sources", """
                    Choose Source beside each card or drag the cards to the \
                    left rail. Review Batch… lets you check the list, change \
                    card names or remove a source. Start Offload copies the \
                    cards marked Ready. Any card that cannot start stays on \
                    the list with its reason.

                    Batch… at the bottom left lets you pick multiple folders in one pass. \
                    Choose whether to run the jobs together or one at a time \
                    at the bottom of the batch window or in Settings > Transfers.
                    """)

                    section("Picked files", """
                    Drag clips onto the left rail. Download any files still in \
                    iCloud first. Dumptruck suggests the folder name for the \
                    set. Change it if needed. The result covers only those \
                    clips. Keep the originals.
                    """)
                }
                Group {
                    section("Presets and folder templates", """
                    The Presets menu at the bottom of the destinations rail \
                    saves a set of destinations so tomorrow's setup is one \
                    click. The folder template in Settings > Organize controls \
                    where cards land on each drive, for example \
                    Project/Raws/CardName. Click the folder button on a \
                    destination drive (or press ⇧⌘O) to mirror a folder on \
                    every drive. That folder comes before the Organize \
                    template. If the folder ends with Raws and the template \
                    starts with Raws, pick the parent to avoid Raws/Raws. \
                    A path with {JobID} is a preview until Start assigns an ID.
                    """)

                    section("Shoot Day", """
                    Set your project in Settings > Organize. Open Shoot Day \
                    with ⇧⌘D. Use Project settings to choose two \
                    or three independent drives and any required approvals. \
                    For a night shoot, set the date before the first offload.

                    Enter the expected camera and sound rolls in Roll call. \
                    Use the same labels on the workbench. Mark arrivals and \
                    record the names of the people who take the backups.

                    Choose Awaiting approval to find verified whole cards that \
                    still need QC or editorial sign-off. Only issues lists problems \
                    with rolls and archive copies. Export CSV includes only the \
                    rolls shown, with their notes, locations and handoffs.

                    Keep the card and backup drives connected while recording \
                    QC or editorial approval. Each reviewer can sign off \
                    only on their own step. A failed check still holds the card. \
                    If you quit or eject with approvals pending, connect the \
                    card and its drives, open the roll and press Check Card \
                    and Resume Review. Dumptruck reads every file on the card \
                    and every copy again. If anything changed, the card stays held. \
                    The receipt shows the original transfer result. Export \
                    the roll call CSV to include later approvals and handoffs.
                    """)

                    section("Reviewing picture and sound", """
                    Clips searches local receipts across all shoot days. \
                    Choose a mounted copy for playback. Flag a take and save \
                    your notes, or check a clip or roll against its receipt.

                    Unsaved clip and roll notes stay in place while you switch \
                    rows. Use Save Notes or Save Details before quitting. If \
                    someone changed the notes elsewhere, compare both versions \
                    before replacing the saved text.

                    Technical QC scans supported audio and video for decode \
                    errors, timing gaps and changes in format or frame rate. \
                    Roll checks also look for missing numbered segments. \
                    Review any issues and check unsupported formats with the \
                    camera software. Confirm picture and sound yourself \
                    before recording QC approval.

                    A verified copy matches the card, but a camera can record \
                    damaged frames. QC looks for broken picture data in \
                    every ProRes frame, decodes ProRes, H.264 and HEVC clips \
                    with Apple's decoder, and lists the timecode of each bad \
                    frame. Quick Check Roll does only this, on ProRes clips. \
                    It is much faster than Check Roll but skips sound, \
                    timecode and checksums. Neither runs during an offload. \
                    Use one before you erase a card that matters.

                    If a check finds damaged frames, keep the card connected \
                    and press Reread Clip from Card. Dumptruck reads only the \
                    damaged clips. If the card returns the same data, the \
                    frames were recorded damaged and another offload will not \
                    fix them. If the data does not match, it was a read error. \
                    Dumptruck holds the card. Try another reader or cable and \
                    offload the card again under a new name.
                    """)

                    section("Verifying old copies", """
                    Use Verify Old Copies (the shield in the toolbar) to check \
                    a backup against its saved checksums. Keep the folder idle \
                    while the check runs. Dumptruck flags missing or changed \
                    files and files outside the saved list.

                    View Checksums opens Checksums and reports. It shows the \
                    results from the offload without reading the files again.

                    Verify and repair finds ASC MHL rolls in a project folder \
                    or mounted drive. To restore missing or damaged files, \
                    select a roll and choose Repair from Another Copy. \
                    \(AuditRow.repairAdvice)

                    Leave room for the new files. On exFAT or FAT, keep the \
                    damaged roll and make a fresh copy in another folder.
                    """)

                    section("Run commands from Terminal", """
                    Keep Dumptruck open. If you installed it in Applications, \
                    paste this command into Terminal to list the commands in \
                    your copy of the app.

                    /Applications/Dumptruck.app/Contents/Resources/bin/dumptruck-ctl --help

                    Use capabilities --json to check the running app. Start \
                    with a read-only command like rolls --pending-approvals \
                    or clips --project "My film". Each command follows the \
                    same rules as the window.

                    Card labels can repeat. Follow each job by the ID in jobs \
                    from start --json. The wait command reports the transfer \
                    result. Check the current verdict before returning a card.
                    """)

                    section("Secondary backups", """
                    In Shoot Day > Backup queue, choose an archive folder on \
                    another drive or a mounted share. Leave Dumptruck open. \
                    Newly verified rolls queue automatically. Each backup \
                    checks the original receipt and verifies the new copy. \
                    It never clears a card.

                    To back up an earlier roll, choose Earlier roll. From \
                    shows the copy Auto recommends. Auto prefers a separate \
                    volume and an SSD. When it can compare read speeds, it \
                    uses a faster copy if the difference exceeds 10%. To \
                    choose a copy yourself, pick its folder in From, then \
                    click Queue Backup. Retry waits for the same folders.

                    For new transfers, Dumptruck offers only copies fully \
                    checked during the original run. Choose an archive \
                    folder outside every verified roll.

                    A camera card never waits for an archive backup, even on \
                    the same drive. An archive can start beside a card when \
                    they use known separate local drives. If they share a \
                    drive, use a network share, read a selection of files or \
                    use an unidentified drive, the archive waits.

                    Choose One transfer at a time to run jobs in order. \
                    Turn off automatic backups to stop adding jobs. \
                    Cancel existing requests individually.

                    At wrap, check Archives left in Roll call. It counts \
                    archive copies that are waiting, copying or failed. The \
                    CSV lists them too. If you no longer need a failed copy, \
                    cancel it to remove it from the count.
                    """)

                    section("Follow jobs from an agent", """
                    Choose Help > Show Agent Command in Finder and give \
                    your agent the path to dumptruck-ctl. Keep Dumptruck \
                    open and start with status.

                    Use events --follow to track every job. Save the cursor \
                    after processing each complete line. If the feed returns \
                    a reset, replace your saved list with the jobs in that \
                    line. Check the current verdict before returning a card.
                    """)

                    section("Ejecting drives and cards", """
                    An unused card, a cleanly verified card or one with a current \
                    SAFE TO CLEAR result can eject in one click. That does not \
                    mean the card can be cleared. If a transfer still needs the card, \
                    a copy is unverified or the verdict is stale, Dumptruck \
                    asks first. Ejecting a card leaves its files in place.
                    """)

                    section("Reports", """
                    With reports on (the default), an offload writes an HTML \
                    report and a receipt into Reports/ on each destination, \
                    plus a local library copy, with clip thumbnails and the \
                    full verification record. The PDF rides along when Chrome \
                    or Chromium is installed to render it. Report writing is \
                    best effort and never touches the verdict. If a report \
                    cannot be written somewhere, the job says so and the \
                    verified copies stand. The clock \
                    button in the toolbar (or ⌘Y) opens the job history, which \
                    can export CSV and build a Wrap Report across a whole day \
                    of cards.
                    """)

                    section("The Dump Yard", """
                    Choose Window > The Dump Yard (⌥⌘Y) or click the controller \
                    to play while files copy. Pick one of seven games from the \
                    list. Each keeps its own best score. All Games (⌘[) goes \
                    back to the list and keeps your run paused. The transfer \
                    status stays above the game, and a failed card stops play. \
                    Turn sounds off in Settings > General.
                    """)

                    section("Software updates", """
                    Choose Check for Updates… in the Dumptruck menu, or click \
                    Update… above the jobs when a new version is available. \
                    What's New opens the release notes on GitHub.

                    Download Update saves and verifies the new version. You \
                    choose when to click Install and Relaunch. Finish queued \
                    jobs and active transfers first. Dumptruck also waits for \
                    checks, scans and ejects to finish. Choose Later to return \
                    to work, or Discard to remove the staged update.

                    To update in the app, run Dumptruck.app from Applications \
                    on this Mac or in your home folder. If your copy uses an \
                    external engine, use the original installation method.

                    Private builds stay private. To download a private update, \
                    sign in to the GitHub CLI (gh) with an account that has \
                    access. If you already have the matching private disk \
                    image, use Choose Disk Image… in Software Update.
                    """)

                    section("Menu bar and Dock", """
                    The truck in the menu bar shows active jobs and total \
                    speed, and warns when a finished job needs attention. The \
                    Dock icon carries live progress and a count of running \
                    jobs; a warning badge from any job in this session \
                    outranks both, and a checkmark appears only while the \
                    staged card's SAFE TO CLEAR verdict is current.
                    """)
                }
                Group {
                    Text("Settings, explained")
                        .typeFont(.title.bold())
                        .padding(.top, 8)
                        .accessibilityAddTraits(.isHeader)

                    section("Transfers", """
                    Standard reads each new file once on the card and reads \
                    back each new copy. Maximum also reads the card again, \
                    checks previous offloads and adds MD5, SHA-1, SHA-256 \
                    and C4 to the receipt alongside xxHash64. Adjust individual \
                    settings to switch to Custom.

                    Queueing. Off lets cards run together. One transfer at a \
                    time makes later cards and backups wait their turn. \
                    Use it when multiple writes slow down a hard drive.

                    Full reads back each new copy and compares it with the \
                    source. Fast checks sizes only and skips the checksum \
                    manifests. A Fast copy cannot earn SAFE TO CLEAR.

                    Read the card a second time. Dumptruck compares two reads \
                    of every source file used in this run. A mismatch fails \
                    the job. This option takes longer on slow cards and is \
                    off by default.

                    Re-verify previously offloaded files. On a top-up, re-read \
                    the old files at the destinations instead of trusting the \
                    saved history. Slower on big continuation cards, and \
                    required before a continued card can earn SAFE TO CLEAR. \
                    Also the right tool when a destination drive has been out \
                    of your hands.

                    Extra checksums. xxHash64 always runs and is what the \
                    manifests record. MD5, SHA-1, SHA-256 and C4 can ride along \
                    at no extra disk reads, for post houses that ask for a \
                    specific format. They are saved in the per-file table of \
                    each offload's receipt JSON in Reports/, which is saved \
                    after every offload whether or not reports are on.

                    Auto-eject. Dumptruck ejects a card only while the whole \
                    card has a current SAFE TO CLEAR result.
                    """)

                    section("Organize", """
                    The project name and folder template control where cards \
                    land on each drive, for example Project/Raws. The card \
                    name folder is always appended last. That folder is how \
                    Dumptruck recognizes top-ups. When the card comes back with more \
                    footage, Dumptruck finds its earlier copies at \
                    the same path. So leave date tokens out of \
                    the template. A folder that moves every day \
                    breaks top-ups.
                    """)

                    section("Presets", """
                    A preset saves a set of destination drives, the project \
                    name, and the transfer settings that travel with them. \
                    Applying one \
                    checks that the drives are mounted first. It \
                    never creates folders, starts a transfer, or grants a \
                    verdict. Delete them here; apply them from the Presets \
                    menu under the destinations rail. Use Last Destinations, \
                    in the same menu, puts back the drives from your last \
                    offload. Extra folders added \
                    with "Also Copy to Another Folder on This Drive…" (in the \
                    folder button's menu on the destination card, or \
                    right-click the card) are saved too and come back only \
                    when that folder is on a mounted drive; a message names \
                    any that were skipped.
                    """)

                    section("Reports", """
                    With reports on, Dumptruck saves an HTML report and a PDF \
                    when available. PDFs need Chrome or Chromium. Large reports \
                    may be HTML only. With reports off, Dumptruck still saves \
                    the checksum receipt on this Mac and under Reports on each \
                    destination when those locations are available.

                    Include clip thumbnails in reports. Most clips get three \
                    previews. Choose Use the first frame for slate logging to \
                    include frame zero in those previews. Camera RAW clips may \
                    get one preview. The RED and Blackmagic RAW helpers can \
                    still decode a frame for metadata with thumbnails off.
                    """)

                    section("General", """
                    Auto-select a newly mounted volume. Any volume that mounts \
                    while nothing is staged gets staged and inspected \
                    automatically. Transfers still wait for you to press \
                    Start.

                    Notifications, truck sounds, and trackpad haptics are \
                    each their own toggle. Haptics need a Force Touch \
                    trackpad; a mouse feels nothing either way.

                    The HTTPS webhook posts a JSON payload when a transfer \
                    finishes, for a Slack bridge or a shop dashboard. It \
                    carries the job name (usually the card name), verdict, \
                    phase and counts. Local paths and file names are never \
                    included, and the secret \
                    lives in the macOS Keychain, not in preferences. Send \
                    Test posts a sample payload marked TEST. Redirects are \
                    never followed, so enter the final URL.

                    Check for updates daily asks GitHub once a day and shows \
                    a notice above the jobs when an update is available. The \
                    request includes the Dumptruck version and omits job and \
                    drive details. Check Now works even with daily checks off.
                    """)

                    section("Display", """
                    Text size enlarges every label in the workbench, verdicts \
                    included. Column widths stay put, so very long names \
                    truncate rather than reflow. The menu bar toggle controls \
                    the truck in the menu bar. Simple view (also in the View \
                    menu) hides speed graphs and step detail.
                    """)

                    section("Engine", """
                    The engine is the separate copy process that does the \
                    actual reading, writing and verifying. The app you \
                    downloaded carries its own engine inside; this tab mostly \
                    matters for development, where it can point at a source \
                    checkout instead. Leave the folder blank to use the \
                    packaged engine; Use Packaged Engine clears an override. \
                    "Test Engine" confirms the app and \
                    engine speak the same protocol version. If a strip in the \
                    main window ever says the packaged engine was not used, \
                    this is where you look.
                    """)
                }
            }
            .padding(28)
            .frame(maxWidth: 620, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(minWidth: 520, idealWidth: 680, minHeight: 480, idealHeight: 760)
    }

    private func section(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).typeFont(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text(body).typeFont(.body).foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Lives inside the Help command group; a plain Button cannot reach
/// openWindow from the commands builder.
struct HelpMenuCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Dumptruck Help") { openWindow(id: "help") }
            .keyboardShortcut("?", modifiers: [.command])
        let command = AppControl.bundledCommand()
        Button("Show Agent Command in Finder") {
            guard let command else { return }
            NSWorkspace.shared.activateFileViewerSelecting([command])
        }
        .disabled(command == nil)
        .help(command?.path ?? "The command ships in the packaged app. In a checkout, use python3 dumptruck/ctl.py.")
        Divider()
        // The notices live inside the bundle, where nobody browses; this
        // opens Finder there. A dev build has no legal folder, so the item
        // says why instead of doing nothing.
        let legal = Bundle.main.resourceURL?.appendingPathComponent("legal")
        let hasLegal = legal.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        Button("Licenses and Notices") {
            guard let legal else { return }
            NSWorkspace.shared.activateFileViewerSelecting(
                [legal.appendingPathComponent("THIRD_PARTY_NOTICES.md")])
        }
        .disabled(!hasLegal)
        .help(hasLegal ? "" : "Notices ship only in a packaged app.")
    }
}

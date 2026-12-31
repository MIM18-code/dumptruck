import AVKit
import QuickLook
import SwiftUI

struct CatalogClip: Codable, Identifiable {
    let id, run, project, day, label, camera, reel, relative, status, digest, timecode, spec: String
    let bytes: Int64
    let flagged, secondary: Bool
    /// When the offload that recorded this clip wrote its receipt.
    let generated: String?
    /// Another offload lists this clip under the same roll. Search results only.
    let repeated: Bool?
    var name: String { (relative as NSString).lastPathComponent }
    var passed: Bool { status == "Passed" || status == "Quick pass" }
    var heading: String {
        [day, project, label, secondary ? "Archive" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }
    /// The offload time, for a roll that was offloaded more than once.
    var offloadTime: String {
        // Receipts carry fractions of a second, which older macOS versions won't parse by default.
        guard let date = generated.flatMap({ text in
            (try? Date(text, strategy: .iso8601.year().month().day().timeZone(separator: .colon)
                .time(includingFractionalSeconds: true))) ?? (try? Date(text, strategy: .iso8601))
        }) else { return "" }
        return "Offloaded " + date.formatted(date: .omitted, time: .shortened)
    }
}

struct ClipLocation: Codable, Identifiable {
    let path, root, state, run: String
    let online, secondary: Bool
    let roll, day: String?
    var id: String { path }
    var label: String {
        let copyState = switch state {
        case "size-only": "Size check only"
        case "skipped": "Already copied"
        default: state.capitalized
        }
        return [online ? "Connected" : "Offline", secondary ? "Archive" : "Copy", copyState]
            .joined(separator: ", ")
    }

    @MainActor
    func playbackURL(bytes: Int64, book: ShootBook) -> URL? {
        let url = URL(fileURLWithPath: path)
        guard online, let canonical = realpath(path, nil) else { return nil }
        defer { free(canonical) }
        guard String(cString: canonical) == path,
              let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .volumeUUIDStringKey]),
              info.isRegularFile == true, let size = info.fileSize, Int64(size) == bytes else { return nil }
        let runID = UUID(uuidString: run)
        let key = URL(fileURLWithPath: root).standardizedFileURL.path
        let expected = secondary
            ? book.data.backups.first { URL(fileURLWithPath: $0.roll).standardizedFileURL.path == key }?.destination.volumeUUID
            : book.data.rolls.first { $0.runID == runID }?.volumeIDs?[key]
        if let expected, info.volumeUUIDString != expected { return nil }
        return url
    }
}

struct ClipDetails: Codable {
    let clip: CatalogClip
    let notes, checked, checkedPath: String
    let findings: [String]
    let copies: [ClipLocation]
    /// This clip, and how many on its roll, have damaged frames the card can be asked about.
    let suspect: Bool
    let suspects: Int

    /// The copy a check reads: the chosen one, else the first that is mounted.
    func copy(_ chosen: String? = nil) -> ClipLocation? {
        copies.first { $0.path == chosen } ?? copies.first { $0.online } ?? copies.first
    }
}

struct ClipPage: Codable {
    let total, pageSize, skipped: Int
    let rows: [CatalogClip]
}

enum ClipFilter: String, CaseIterable, Identifiable {
    case all = "All", flagged = "Flagged", issues = "QC issues"
    var id: Self { self }
}

@MainActor
final class ClipLibrary: ObservableObject {
    let searchTask = ProductionTask(), detailsTask = ProductionTask(), qcTask = ProductionTask()
    @Published var query = ""
    @Published var filter: ClipFilter = .all
    @Published var page: ClipPage?
    @Published var detail: ClipDetails?
    @Published var selected: String?
    var drafts: [String: NoteDraft<Bool>] = [:]
    @Published var offset = 0
    @Published var outcome = ""
    /// Whether the last finished check found nothing to look at.
    @Published private(set) var clean = false
    /// Why the card could not be read again. Shown beside the button, for that roll.
    @Published private(set) var rereadRefusal: (run: String, reason: String)?
    private var run: UUID?
    private var reload = false
    /// Whether the list may move the selection when its clip drops out.
    private var keepSelection = false

    static func searchArguments(query: String, filter: ClipFilter, run: UUID?, offset: Int) -> [String] {
        var args = ["search", "--query=\(query)", "--offset", String(offset)]
        if let run { args.append("--run=\(run.uuidString)") }
        if filter == .flagged { args.append("--flagged") }
        if filter == .issues { args.append("--issues") }
        return args
    }

    /// What is left out keeps its saved value.
    static func noteArguments(_ id: String, flag: Bool?, notes: String?) -> [String] {
        ["note", id] + (notes.map { ["--notes=\($0)"] } ?? []) + (flag.map { ["--flag=\($0 ? "on" : "off")"] } ?? [])
    }

    func search(_ model: AppModel, run: UUID?, offset: Int = 0, keepSelection: Bool = false) {
        self.run = run
        self.offset = max(0, offset)
        if searchTask.running {
            reload = true
            self.keepSelection = self.keepSelection && keepSelection
            return
        }
        self.keepSelection = keepSelection
        let args = Self.searchArguments(query: query, filter: filter, run: run, offset: self.offset)
        var result: ClipPage?
        searchTask.start(model, module: "catalog", arguments: args, consume: { line in
            result = try JSONDecoder().decode(ClipPage.self, from: line)
        }, finished: { [self] succeeded in
            if reload {
                reload = false
                search(model, run: self.run, offset: self.offset, keepSelection: self.keepSelection)
                return
            }
            guard succeeded, let result else { return }
            page = result
            if selected == nil || !(self.keepSelection || result.rows.contains { $0.id == selected }) { selected = result.rows.first?.id }
            show(model)
        })
    }

    /// Shows a change made outside this window, if the list has been opened.
    /// The clip on screen stays: its notes may be half typed.
    func refresh(_ model: AppModel) {
        if page != nil { search(model, run: run, offset: offset, keepSelection: true) }
    }

    func show(_ model: AppModel, save: (flag: Bool?, notes: String?)? = nil) {
        if save != nil && detail?.clip.id != selected { return }
        if detail?.clip.id != selected { detail = nil }
        guard let selected, !detailsTask.running else { return }
        var args = ["show", selected]
        if let save {
            args = Self.noteArguments(selected, flag: save.flag, notes: save.notes)
        }
        var result: ClipDetails?
        detailsTask.start(model, module: "catalog", arguments: args, consume: { line in
            result = try JSONDecoder().decode(ClipDetails.self, from: line)
        }, finished: { [self] succeeded in
            if self.selected != selected { show(model); return }
            guard succeeded, let result else { return }
            detail = result
            if save != nil { search(model, run: run, offset: offset) }
        })
    }

    func scan(_ model: AppModel, clip: CatalogClip, location: ClipLocation, wholeRoll: Bool, quick: Bool = false) {
        guard !qcTask.running else { return }
        let rate = model.shootBook.settings(clip.project).expectedFPS
        var args = [clip.run, "--root=\(location.root)"]
        if !wholeRoll { args += ["--clip=\(clip.id)", "--path=\(location.path)"] }
        if let rate { args.append("--expected-fps=\(rate)") }
        if quick { args.append("--quick") }
        outcome = ""
        clean = false
        rereadRefusal = nil
        var reportedDamage = false
        qcTask.start(model, module: "qc", arguments: args, media: [location.root], consume: { [self] line in
            struct Update: Decodable { let event, text: String; let clean: Bool? }
            let update = try JSONDecoder().decode(Update.self, from: line)
            switch update.event {
            case "complete": (outcome, clean) = (update.text, update.clean == true)
            case "progress": qcTask.detail = update.text
            case "mismatch":
                // One confirmed difference is enough to withdraw clearance.
                // Decoder findings and a passing spot check never grant it.
                guard !reportedDamage, let id = UUID(uuidString: location.run) else { return }
                reportedDamage = true
                model.recordLaterVerification(folder: location.root,
                    summary: .init(passed: 0, failed: [update.text], missing: [], new: [],
                                   unverifiable: [], chainProblems: [], seconds: 0), runID: id)
            default: throw ProductionError("Unexpected clip check result. Check the roll again.")
            }
        }, finished: { [self] ok in
            if !ok { outcome = "" }
            else if outcome.isEmpty { qcTask.error = "The scan ended without a result. Check the roll again." }
            search(model, run: run, offset: offset, keepSelection: true)
        })
    }

    /// Reads damaged clips from the card again, started by hand. The answer
    /// says whether the frames were recorded that way or misread.
    func reread(_ model: AppModel, clip: CatalogClip, wholeRoll: Bool) {
        guard !qcTask.running else { return }
        rereadRefusal = nil
        outcome = ""
        clean = false
        let card: String, id: UUID
        switch model.cardForReread(clip.run) {
        case .failure(let refusal):
            rereadRefusal = (clip.run, refusal.message)
            return
        case .success(let job): (card, id) = (job.sourcePath, job.runID)
        }
        var args = [clip.run, "--source=\(card)"]
        if !wholeRoll { args.append("--clip=\(clip.id)") }
        qcTask.start(model, module: "reread", arguments: args, media: [card], consume: { [self] line in
            struct Update: Decodable { let event, text: String; let run: UUID?; let clean: Bool? }
            let update = try JSONDecoder().decode(Update.self, from: line)
            switch update.event {
            case "complete": (outcome, clean) = (update.text, update.clean == true)
            case "progress": qcTask.detail = update.text
            case "readError": model.recordReadError(update.text, runID: update.run ?? id, card: id)
            default: throw ProductionError("Unexpected result from the card. Try rereading the clips.")
            }
        }, finished: { [self] ok in
            if !ok {
                outcome = ""
                rereadRefusal = qcTask.error.map { (clip.run, $0) }
                qcTask.error = nil
            } else if outcome.isEmpty { qcTask.error = "The card reread returned no result. Try rereading the clips." }
            search(model, run: run, offset: offset, keepSelection: true)
        })
    }
}

struct ClipCatalogView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: ShootBook
    @ObservedObject private var library: ClipLibrary
    @ObservedObject private var search: ProductionTask
    @ObservedObject private var details: ProductionTask
    @ObservedObject private var qc: ProductionTask

    init(book: ShootBook) {
        self.book = book
        library = book.library
        search = book.library.searchTask
        details = book.library.detailsTask
        qc = book.library.qcTask
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Find a clip, roll, date, project, timecode or drive", text: $library.query)
                    .textFieldStyle(.roundedBorder).onSubmit { library.search(model, run: book.clipRun) }
                Picker("Filter", selection: $library.filter) {
                    ForEach(ClipFilter.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Button("Search") { library.search(model, run: book.clipRun) }
                if book.clipRun != nil {
                    Button("All Shoot Days") {
                        library.query = ""
                        library.filter = .all
                        book.clipRun = nil
                    }
                }
                if search.running {
                    ProgressView().controlSize(.small)
                } else {
                    Button { library.search(model, run: book.clipRun, offset: library.offset) } label: {
                        Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }.help("Refresh the clip list")
                }
            }
            if let error = search.error ?? details.error ?? qc.error {
                Text(error).foregroundStyle(Semantics.dangerText).lineLimit(4).textSelection(.enabled)
            }
            if let skipped = library.page?.skipped, skipped > 0 {
                Text("\(skipped) unreadable \(skipped == 1 ? "receipt" : "receipts") skipped. Results may be incomplete.")
                    .foregroundStyle(Semantics.warningText)
            }
            if qc.running {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(qc.detail.isEmpty ? "Preparing check…" : qc.detail).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Stop") { qc.stop() }.disabled(qc.stopping)
                }
            } else if !library.outcome.isEmpty {
                Text(library.outcome).typeFont(.callout.weight(.medium)).textSelection(.enabled)
            }
            HSplitView {
                VStack(spacing: 8) {
                    List(library.page?.rows ?? [], selection: $library.selected) { clip in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                if clip.flagged { Image(systemName: "flag.fill").foregroundStyle(.orange) }
                                Text(clip.name).typeFont(.headline).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if !clip.status.isEmpty {
                                    Text(clip.status).typeFont(.caption.bold())
                                        .foregroundStyle(clip.passed ? Semantics.successText : Semantics.warningText)
                                }
                            }
                            Text(clip.repeated == true && !clip.offloadTime.isEmpty
                                 ? "\(clip.heading), \(clip.offloadTime)" : clip.heading)
                                .lineLimit(1).foregroundStyle(.secondary)
                            if !clip.timecode.isEmpty { Text(clip.timecode).typeFont(.caption.monospacedDigit()) }
                        }.tag(clip.id).padding(.vertical, 4)
                    }.overlay {
                        if !search.running && library.page?.rows.isEmpty == true {
                            ContentUnavailableView("No matching clips", systemImage: "film",
                                                   description: Text(library.query.isEmpty && library.filter == .all
                                                       ? "Clips appear here after an offload finishes."
                                                       : "Try another search or filter."))
                        }
                    }
                    if let page = library.page {
                        HStack {
                            Text(page.total == 0 || page.rows.isEmpty ? "\(page.total) clips" :
                                "\(library.offset + 1)–\(library.offset + page.rows.count) of \(page.total)")
                                .monospacedDigit()
                            Spacer()
                            Button("Previous") { library.search(model, run: book.clipRun, offset: library.offset - page.pageSize) }
                                .disabled(library.offset == 0)
                            Button("Next") { library.search(model, run: book.clipRun, offset: library.offset + page.pageSize) }
                                .disabled(library.offset + page.rows.count >= page.total)
                        }.typeFont(.caption).padding(.horizontal, 6)
                    }
                }.frame(minWidth: 260, idealWidth: 310, maxHeight: .infinity)
                if let detail = library.detail {
                    ClipInspector(data: detail, library: library, busy: qc.running || details.running, saving: details.running)
                        .id(detail.clip.id).frame(minWidth: 370)
                } else {
                    ContentUnavailableView("Select a clip", systemImage: "play.rectangle",
                        description: Text("Review picture and sound, run technical checks or flag a take."))
                        .frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // Before the first list arrives, the panes sat at the bottom of the window.
            .frame(maxHeight: .infinity)
        }.padding(20)
        .onAppear { library.search(model, run: book.clipRun) }
        .onChange(of: book.clipRun) { _, value in library.search(model, run: value) }
        .onChange(of: library.filter) { _, _ in library.search(model, run: book.clipRun) }
        .onChange(of: library.selected) { _, _ in library.show(model) }
    }
}

private struct ClipInspector: View {
    @EnvironmentObject private var model: AppModel
    let data: ClipDetails
    @ObservedObject var library: ClipLibrary
    let busy: Bool
    let saving: Bool
    @State private var chosen: String?
    @State private var player: AVPlayer?
    @State private var preview: URL?
    @State private var playbackError: String?
    @State private var draft = NoteDraft("", false)

    private static let checkedParser = ISO8601DateFormatter()

    private var clip: CatalogClip { data.clip }
    private var current: ClipLocation? { data.copy(chosen) }
    private var checkedText: String {
        Self.checkedParser.date(from: data.checked)?
            .formatted(date: .abbreviated, time: .shortened) ?? data.checked
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(clip.name).typeFont(.title3.bold()).textSelection(.enabled)
                Text(clip.heading).foregroundStyle(.secondary)
                if let loc = current, loc.online {
                    playback(loc)
                    HStack {
                        Button("Check Clip") { library.scan(model, clip: clip, location: loc, wholeRoll: false) }
                            .disabled(busy)
                        Button("Quick Look") { preview = checkCopy(loc) }
                        Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: loc.path)]) }
                    }
                    HStack {
                        Button("Check Roll") { library.scan(model, clip: clip, location: loc, wholeRoll: true) }
                            .disabled(busy || loc.run != clip.run)
                        Button("Quick Check Roll") { library.scan(model, clip: clip, location: loc, wholeRoll: true, quick: true) }
                            .disabled(busy || loc.run != clip.run)
                            .help("Look for damaged frames in every ProRes clip on this roll. Much faster than Check Roll, but picture only.")
                    }
                    if loc.run != clip.run {
                        Text("This copy belongs to another offload. To check this roll, connect one of its drives, refresh, and choose a copy under Recorded copies.")
                            .typeFont(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Label("Offline. Connect a listed drive and refresh.", systemImage: "externaldrive")
                        .foregroundStyle(.secondary)
                }
                if let playbackError { Text(playbackError).foregroundStyle(Semantics.warningText) }
                if !clip.spec.isEmpty { Text(clip.spec).textSelection(.enabled) }
                Text([clip.camera == "Generic data" ? "" : clip.camera, clip.reel, clip.timecode, ByteCountFormatter.string(fromByteCount: clip.bytes, countStyle: .file)]
                        .filter { !$0.isEmpty }.joined(separator: ", ")).monospacedDigit().textSelection(.enabled)
                if !clip.digest.isEmpty {
                    Text("xxHash64 \(clip.digest)").typeFont(.caption.monospaced()).textSelection(.enabled)
                }
                if !clip.status.isEmpty {
                    Text("QC: \(clip.status)").typeFont(.headline)
                    let summaryLine = [checkedText, data.checkedPath].filter { !$0.isEmpty }.joined(separator: ", ")
                    if !summaryLine.isEmpty {
                        Text(summaryLine).typeFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    ForEach(Array(data.findings.enumerated()), id: \.offset) { _, line in
                        Text(line).foregroundStyle(Semantics.warningText).textSelection(.enabled)
                    }
                }
                if data.suspects > 0 {
                    HStack {
                        if data.suspect {
                            Button("Reread Clip from Card") { library.reread(model, clip: clip, wholeRoll: false) }
                        }
                        if data.suspects > (data.suspect ? 1 : 0) {
                            Button("Reread \(data.suspects) Damaged \(data.suspects == 1 ? "Clip" : "Clips") from Card") {
                                library.reread(model, clip: clip, wholeRoll: true)
                            }
                        }
                    }.disabled(busy)
                    Text("Checks whether the frames were recorded damaged or misread. Reads only damaged clips.")
                        .typeFont(.caption).foregroundStyle(.secondary)
                    if let refusal = library.rereadRefusal, refusal.run == clip.run {
                        Text(refusal.reason).foregroundStyle(Semantics.warningText)
                    }
                }
                Text("Technical checks never approve a card for reuse.")
                    .typeFont(.caption).foregroundStyle(.secondary)
                Divider()
                if draft.conflict {
                    Text("Someone changed the notes. Saved notes: \(data.notes)")
                        .foregroundStyle(Semantics.warningText).textSelection(.enabled)
                }
                HStack {
                    Toggle("Flag take", isOn: $draft.option).toggleStyle(.checkbox)
                    if draft.changed {
                        Text("Unsaved. Save before quitting.").typeFont(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    // Only what was edited here: the command line may have changed the rest.
                    Button(draft.conflict ? "Replace Saved Notes" : "Save Notes") {
                        guard library.selected == clip.id else { return }
                        library.show(model, save: (draft.option == clip.flagged ? nil : draft.option,
                                                   draft.notes == data.notes ? nil : draft.notes))
                    }
                    .disabled(saving || !draft.changed)
                }
                TextField("Notes for editorial", text: $draft.notes, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...6)
                Divider()
                Text("Recorded copies").typeFont(.headline)
                Text("Locations come from receipts. Connected means the file is present. Run a check to confirm its contents.")
                    .typeFont(.caption).foregroundStyle(.secondary)
                ForEach(ownCopies) { copyRow($0) }
                if !matches.isEmpty {
                    Text("Same file in other offloads").typeFont(.headline).padding(.top, 4)
                    Text("Matched by checksum and size. These belong to another roll or backup.")
                        .typeFont(.caption).foregroundStyle(.secondary)
                    ForEach(matches) { copyRow($0) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16)
        }
        .onAppear {
            draft = library.drafts.removeValue(forKey: clip.id) ?? NoteDraft(data.notes, clip.flagged)
            draft.update(data.notes, clip.flagged)
        }
        .onChange(of: data.notes) { draft.update(data.notes, clip.flagged) }
        .onChange(of: clip.flagged) { draft.update(data.notes, clip.flagged) }
        .onChange(of: current?.path) { _, _ in
            stopPlayback()
            playbackError = nil
        }
        .onDisappear {
            library.drafts[clip.id] = draft.changed ? draft : nil
            stopPlayback()
        }
        .quickLookPreview($preview)
    }

    /// This offload's own copies, apart from files elsewhere that happen to
    /// match. In one list, another roll's path looked like a backup of this one.
    private var ownCopies: [ClipLocation] { data.copies.filter { $0.run == clip.run } }
    private var matches: [ClipLocation] { data.copies.filter { $0.run != clip.run } }

    private func copyRow(_ loc: ClipLocation) -> some View {
        HStack {
            Image(systemName: current?.id == loc.id ? "largecircle.fill.circle" : "circle")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if loc.run != clip.run, let roll = loc.roll, !roll.isEmpty {
                        RollTape(name: roll, size: .small)
                        Text(loc.day ?? "").typeFont(.caption).foregroundStyle(.secondary)
                    }
                    Text(loc.label).typeFont(.caption.weight(.medium))
                }
                Text(loc.path).textSelection(.enabled).typeFont(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if loc.online && current?.id != loc.id { Button("Use") { chosen = loc.path } }
        }
    }

    @ViewBuilder
    private func playback(_ location: ClipLocation) -> some View {
        if let player {
            VideoPlayer(player: player).aspectRatio(16.0 / 9, contentMode: .fit)
            HStack {
                Button("Close Player", action: stopPlayback)
                Text("If playback is unavailable, try Quick Look.").typeFont(.caption).foregroundStyle(.secondary)
            }
        } else {
            Button {
                guard let url = checkCopy(location) else { return }
                let player = AVPlayer(url: url)
                self.player = player
                player.play()
            } label: {
                Label("Play Clip", systemImage: "play.circle.fill")
                    .typeFont(.headline).padding(.vertical, 12).frame(maxWidth: .infinity)
            }
        }
    }

    private func checkCopy(_ location: ClipLocation) -> URL? {
        let url = location.playbackURL(bytes: clip.bytes, book: model.shootBook)
        playbackError = url == nil ? "This copy is missing or the drive or file size changed. Reconnect the recorded drive and check the clip." : nil
        return url
    }

    private func stopPlayback() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

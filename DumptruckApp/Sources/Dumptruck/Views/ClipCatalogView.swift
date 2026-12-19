import AVKit
import QuickLook
import SwiftUI

struct CatalogClip: Decodable, Identifiable {
    let id, run, project, day, label, camera, reel, relative, status, digest, timecode, spec: String
    let bytes: Int64
    let flagged, secondary: Bool
    var name: String { (relative as NSString).lastPathComponent }
    var heading: String {
        [day, project, label, secondary ? "Archive" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct ClipLocation: Decodable, Identifiable {
    let path, root, state, run: String
    let online, secondary: Bool
    var id: String { path }
    var label: String {
        [online ? "Mounted" : "Offline", secondary ? "Archive" : "Copy", state]
            .joined(separator: " · ")
    }
}

struct ClipDetails: Decodable {
    let clip: CatalogClip
    let notes, checked, checkedPath: String
    let findings: [String]
    let copies: [ClipLocation]
}

struct ClipPage: Decodable {
    let total, pageSize, skipped: Int
    let rows: [CatalogClip]
}

@MainActor
final class ClipLibrary: ObservableObject {
    let searchTask = ProductionTask(), detailsTask = ProductionTask(), qcTask = ProductionTask()
    @Published var query = ""
    @Published var filter = "All"
    @Published var page: ClipPage?
    @Published var detail: ClipDetails?
    @Published var selected: String?
    @Published var offset = 0
    @Published var outcome = ""
    private var run: UUID?
    private var reload = false

    func search(_ model: AppModel, run: UUID?, offset: Int = 0) {
        self.run = run
        self.offset = max(0, offset)
        if searchTask.running { reload = true; return }
        var args = ["search", "--query=\(query)", "--offset", String(self.offset)]
        if let run { args.append("--run=\(run.uuidString)") }
        if filter == "Flagged" { args.append("--flagged") }
        if filter == "QC issues" { args.append("--issues") }
        var result: ClipPage?
        searchTask.start(model, module: "catalog", arguments: args, consume: { line in
            result = try JSONDecoder().decode(ClipPage.self, from: line)
        }, finished: { [self] succeeded in
            if reload {
                reload = false
                search(model, run: self.run, offset: self.offset)
                return
            }
            guard succeeded, let result else { return }
            page = result
            if !result.rows.contains(where: { $0.id == selected }) { selected = result.rows.first?.id }
            show(model)
        })
    }

    func show(_ model: AppModel, save: (flag: Bool, notes: String)? = nil) {
        if detail?.clip.id != selected { detail = nil }
        guard let selected, !detailsTask.running else { return }
        var args = ["show", selected]
        if let save {
            args = ["note", selected, "--notes=\(save.notes)"] + (save.flag ? ["--flag"] : [])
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

    func scan(_ model: AppModel, location: ClipLocation, wholeRoll: Bool) {
        guard let clip = detail?.clip else { return }
        let rate = model.shootBook.settings(clip.project).expectedFPS
        var args = [clip.run, "--root=\(location.root)"]
        if !wholeRoll { args.append("--clip=\(clip.id)") }
        if let rate { args.append("--expected-fps=\(rate)") }
        outcome = ""
        qcTask.start(model, module: "qc", arguments: args, media: [location.root], consume: { [self] line in
            struct Update: Decodable { let event, text: String }
            let update = try JSONDecoder().decode(Update.self, from: line)
            if update.event == "complete" { outcome = update.text }
            else { qcTask.detail = update.text }
        }, finished: { [self] ok in
            if !ok { outcome = "" }
            else if outcome.isEmpty { qcTask.error = "The scan ended without a result. Check the roll again." }
            search(model, run: run, offset: offset)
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
                Text("Clips").font(.title2.weight(.semibold))
                if book.clipRun != nil {
                    Button("All shoot days") {
                        library.query = ""
                        library.filter = "All"
                        book.clipRun = nil
                    }
                }
                Spacer()
                if search.running { ProgressView().controlSize(.small) }
                Button { library.search(model, run: book.clipRun, offset: library.offset) } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }.disabled(search.running)
            }
            HStack {
                TextField("Find a clip, roll, date, project, timecode or drive", text: $library.query)
                    .textFieldStyle(.roundedBorder).onSubmit { library.search(model, run: book.clipRun) }
                Picker("Filter", selection: $library.filter) {
                    ForEach(["All", "Flagged", "QC issues"], id: \.self) { Text($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Button("Search") { library.search(model, run: book.clipRun) }
            }
            if let error = search.error ?? details.error ?? qc.error {
                Text(error).foregroundStyle(Semantics.dangerText).lineLimit(4).textSelection(.enabled)
            }
            if let skipped = library.page?.skipped, skipped > 0 {
                Text("\(skipped) unreadable receipts skipped. Results may be incomplete.")
                    .foregroundStyle(Semantics.warningText)
            }
            if qc.running {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(qc.detail.isEmpty ? "Preparing QC…" : qc.detail).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Stop QC") { qc.stop() }.disabled(qc.stopping)
                }
            } else if !library.outcome.isEmpty {
                Text(library.outcome).font(.callout.weight(.medium)).textSelection(.enabled)
            }
            HSplitView {
                VStack(spacing: 8) {
                    List(library.page?.rows ?? [], selection: $library.selected) { clip in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                if clip.flagged { Image(systemName: "flag.fill").foregroundStyle(.orange) }
                                Text(clip.name).font(.headline).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if !clip.status.isEmpty {
                                    Text(clip.status).font(.caption.bold())
                                        .foregroundStyle(clip.status == "Passed" ? Semantics.successText : Semantics.warningText)
                                }
                            }
                            Text(clip.heading).lineLimit(1).foregroundStyle(.secondary)
                            if !clip.timecode.isEmpty { Text(clip.timecode).font(.caption.monospacedDigit()) }
                        }.tag(clip.id).padding(.vertical, 4)
                    }.overlay {
                        if !search.running && library.page?.rows.isEmpty == true {
                            ContentUnavailableView("No matching clips", systemImage: "film",
                                                   description: Text("Local offload receipts populate this list."))
                        }
                    }
                    if let page = library.page {
                        HStack {
                            Text(page.total == 0 ? "0 clips" :
                                "\(library.offset + 1)–\(library.offset + page.rows.count) of \(page.total)")
                                .monospacedDigit()
                            Spacer()
                            Button("Previous") { library.search(model, run: book.clipRun, offset: library.offset - page.pageSize) }
                                .disabled(library.offset == 0)
                            Button("Next") { library.search(model, run: book.clipRun, offset: library.offset + page.pageSize) }
                                .disabled(library.offset + page.rows.count >= page.total)
                        }.font(.caption).padding(.horizontal, 6)
                    }
                }.frame(minWidth: 260, idealWidth: 310)
                if let detail = library.detail {
                    ClipInspector(data: detail, library: library, busy: qc.running || details.running)
                        .id(detail.clip.id).frame(minWidth: 370)
                } else {
                    ContentUnavailableView("Select a clip", systemImage: "play.rectangle",
                        description: Text("Review picture and sound, run technical checks or flag a take."))
                        .frame(minWidth: 350, maxWidth: .infinity)
                }
            }
        }.padding(18)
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
    @State private var chosen: String?
    @State private var player: AVPlayer?
    @State private var preview: URL?
    @State private var notes = ""
    @State private var flagged = false

    private var clip: CatalogClip { data.clip }
    private var current: ClipLocation? {
        data.copies.first { $0.path == chosen } ?? data.copies.first { $0.online } ?? data.copies.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(clip.name).font(.title3.bold()).textSelection(.enabled)
                Text(clip.heading).foregroundStyle(.secondary)
                if let loc = current, loc.online {
                    playback(loc)
                    HStack {
                        Button("Check clip") { library.scan(model, location: loc, wholeRoll: false) }
                        Button("Check roll") { library.scan(model, location: loc, wholeRoll: true) }
                            .disabled(loc.run != clip.run)
                        Spacer()
                        Button("Quick Look") { preview = URL(fileURLWithPath: loc.path) }
                        Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: loc.path)]) }
                    }.disabled(busy)
                } else {
                    Label("Offline · Connect a listed drive and refresh.", systemImage: "externaldrive.badge.questionmark")
                        .foregroundStyle(.secondary)
                }
                if !clip.spec.isEmpty { Text(clip.spec).textSelection(.enabled) }
                Text([clip.camera, clip.reel, clip.timecode, ByteCountFormatter.string(fromByteCount: clip.bytes, countStyle: .file)]
                        .filter { !$0.isEmpty }.joined(separator: " · ")).monospacedDigit().textSelection(.enabled)
                if !clip.digest.isEmpty {
                    Text("xxHash64  \(clip.digest)").font(.caption.monospaced()).textSelection(.enabled)
                }
                if !clip.status.isEmpty {
                    Text("QC · \(clip.status) · \(data.checked)").font(.headline)
                    Text(data.checkedPath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    ForEach(Array(data.findings.enumerated()), id: \.offset) { _, line in
                        Text(line).foregroundStyle(Semantics.warningText).textSelection(.enabled)
                    }
                }
                Text("Technical checks never approve a card for reuse.")
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                HStack {
                    Toggle("Flag take", isOn: $flagged).toggleStyle(.checkbox)
                    Spacer()
                    Button("Save notes") { library.show(model, save: (flagged, notes)) }
                        .disabled(busy || (flagged == clip.flagged && notes == data.notes))
                }
                TextField("Notes for editorial", text: $notes, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...6)
                Divider()
                Text("Recorded copies").font(.headline)
                Text("Locations come from receipts. Mounted means a file is present. Run a check to confirm its contents.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(data.copies) { loc in
                    HStack {
                        Image(systemName: current?.id == loc.id ? "largecircle.fill.circle" : "circle")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(loc.label).font(.caption.weight(.medium))
                            Text(loc.path).textSelection(.enabled).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if loc.online && current?.id != loc.id { Button("Use") { chosen = loc.path } }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16)
        }
        .onAppear { notes = data.notes; flagged = clip.flagged }
        .onChange(of: current?.path) { _, _ in stopPlayback() }
        .onDisappear(perform: stopPlayback)
        .quickLookPreview($preview)
    }

    @ViewBuilder
    private func playback(_ location: ClipLocation) -> some View {
        if let player {
            VideoPlayer(player: player).aspectRatio(16.0 / 9, contentMode: .fit)
            HStack {
                Button("Close player", action: stopPlayback)
                Text("If playback is unavailable, try Quick Look.").font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Button {
                let player = AVPlayer(url: URL(fileURLWithPath: location.path))
                self.player = player
                player.play()
            } label: {
                Label("Play picture or audio", systemImage: "play.circle.fill")
                    .font(.headline).padding(.vertical, 12).frame(maxWidth: .infinity)
            }
        }
    }

    private func stopPlayback() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

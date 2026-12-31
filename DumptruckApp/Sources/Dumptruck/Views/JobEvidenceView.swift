import AppKit
import QuickLook
import SwiftUI

/// Sheet displaying recorded checksum evidence and Finder/Quick Look actions
/// loaded directly from the engine-generated receipt JSON.
///
/// INVARIANTS:
/// - Checksums are loaded only from receipt evidence; never invented or
///   recomputed on the UI thread.
/// - The receipt is not cryptographically signed/sealed and never grants
///   source-card wipe or eject authority.
struct JobEvidenceView: View {
    @ObservedObject var job: Job
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var worker = JobEvidenceWorker()
    @State private var loaded: LoadedJobEvidence?
    @State private var rows: ChecksumRows?
    @State private var copying = false
    @State private var searchQuery = ""
    @State private var filterOutcome = "all"
    @State private var gonePaths: Set<String> = []
    @State private var quickLookURL: URL?
    @State private var copiedChecksumPath: String?
    @State private var copiedArtifactPath: String?
    /// Short confirmation beside the footer copy buttons.
    @State private var copyNote: String?
    @State private var sortOrder: [KeyPathComparator<FileChecksumRecord>] = [
        KeyPathComparator(\FileChecksumRecord.path)
    ]

    init(job: Job) {
        self.job = job
    }

    var body: some View {
        let request = JobEvidenceRequest(job)
        // A changed job must hide old paths, rows and clipboard actions
        // immediately, before SwiftUI even starts the replacement task.
        let current = loaded?.request == request ? loaded : nil
        VStack(alignment: .leading, spacing: 14) {
            header
            safetyDisclaimer
            if !job.wipeBlockers.isEmpty {
                blockersSection
            }
            if let current { artifactsSection(current) }

            switch current?.result {
            case .none:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading checksums and reports…").typeFont(Typo.safety)
                }
                .padding(.vertical, 12)
                Spacer()

            case let .failure(error):
                if let current { failureView(error, current) }
                Spacer()

            case let .success(evidence):
                if let current { evidenceContent(evidence, query: query(for: current)) }
            }

            footer(current)
        }
        .padding(20)
        // Bounded to the screen: an unbounded sheet grew past a 700pt main
        // window with ten artifact rows and macOS clipped BOTH the header
        // and the Close button (2026-09-04 UI audit). The artifact list
        // scrolls once it is tall; the table absorbs the rest.
        .frame(minWidth: 780, idealWidth: 860,
               minHeight: 520, idealHeight: 640, maxHeight: Self.sheetHeightCap)
        .quickLookPreview($quickLookURL)
        .task(id: request) {
            loaded = nil
            rows = nil
            copyNote = nil
            copying = false
            gonePaths = []
            guard let result = try? await worker.load(request),
                  !Task.isCancelled, request == JobEvidenceRequest(job) else { return }
            loaded = result
        }
    }

    /// Tallest the sheet may be and still clear the title bar and a
    /// margin on the screen that hosts it.
    private static var sheetHeightCap: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 900
        return max(520, screen - 140)
    }

    // MARK: - Header & Safety

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("Checksums and reports")
                        .typeFont(.title2.weight(.semibold))
                    Text(job.label)
                        .typeFont(.title2.weight(.bold))
                        .foregroundStyle(Semantics.sourceText)
                }
                Text("These are the results from this offload. To check the files again, use Verify Old Copies.")
                    .typeFont(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VerdictBadge(job: job, liveClearanceNote: model.liveClearanceNote(for: job))
        }
    }

    private var safetyDisclaimer: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundStyle(Semantics.destinationText)
                .typeFont(.body)
            VStack(alignment: .leading, spacing: 2) {
                Text("Check the job card before clearing or ejecting the card")
                    .typeFont(.caption.weight(.semibold))
                    .foregroundStyle(Semantics.destinationText)
                Text("Anyone can edit a receipt. Use the current job verdict to decide whether to keep the card.")
                    .typeFont(Typo.safety)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Semantics.destination.opacity(Semantics.wash), in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Semantics.destination.opacity(0.25)))
    }

    /// The reasons behind the History row's note, in plain words. Serious
    /// ones in amber, routine ones quiet, as on the workbench.
    private var blockersSection: some View {
        GroupBox(job.isVerifiedArchive ? "Archive copy" : "Why this card can't be cleared") {
            VStack(alignment: .leading, spacing: 2) {
                if job.isVerifiedArchive, let note = JobHeaderBand.keepCardNote(for: job) {
                    Text(note)
                        .typeFont(Typo.safety).foregroundStyle(.secondary)
                }
                ForEach(job.isVerifiedArchive ? [] : job.wipeBlockers, id: \.self) { b in
                    Text(Job.plainWipeBlocker(b))
                        .typeFont(Typo.safety)
                        .foregroundStyle(Job.isRoutineWipeBlocker(b) ? AnyShapeStyle(.secondary)
                                                                   : AnyShapeStyle(Semantics.warningText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    // MARK: - Artifacts & Finder Actions

    private func artifactsSection(_ current: LoadedJobEvidence) -> some View {
        GroupBox("Reports and checksum lists") {
          ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                // Emitted Reports
                let reports = current.reports
                if !reports.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Reports")
                            .typeFont(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(reports, id: \.self) { path in
                            artifactRow(
                                title: (path as NSString).lastPathComponent,
                                path: path,
                                exists: current.availablePaths.contains(path),
                                icon: path.hasSuffix(".pdf") ? "doc.richtext.fill" : "doc.text.fill",
                                canQuickLook: true
                            )
                        }
                    }
                }

                // ASC MHL manifests. Only paths validated against this job's
                // frozen destination/card roots are exposed to Finder.
                let manifests = current.manifests
                if !manifests.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ASC MHL manifests")
                            .typeFont(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(manifests, id: \.self) { path in
                            artifactRow(
                                title: (path as NSString).lastPathComponent,
                                path: path,
                                exists: current.availablePaths.contains(path),
                                icon: "checkmark.seal.fill",
                                canQuickLook: true
                            )
                        }
                    }
                }

                // Destination Folders
                let dests = current.request.folders
                if !dests.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Destination folders")
                            .typeFont(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(dests, id: \.self) { path in
                            artifactRow(
                                title: (path as NSString).lastPathComponent,
                                path: path,
                                exists: current.availablePaths.contains(path),
                                icon: "folder.fill",
                                canQuickLook: false
                            )
                        }
                    }
                }
            }
            .padding(.top, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: 210)
          .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func artifactRow(title: String, path: String, exists: Bool,
                             icon: String, canQuickLook: Bool) -> some View {
        // The same report and manifest names recur once per destination;
        // the volume is the only thing that tells the rows apart, so it
        // leads the row instead of hiding inside a head-truncated path.
        let location = path.hasPrefix("/Volumes/") ? endpointName(path) : "This Mac"
        // Availability is read once per load; a click can find the drive gone.
        let exists = exists && !gonePaths.contains(path)
        return HStack(spacing: 8) {
            Image(systemName: icon)
                .imageScale(.small)
                .foregroundStyle(exists ? Semantics.destinationText : .secondary)
            Text(location)
                .typeFont(Typo.evidence)
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(width: 88, alignment: .leading)
            Text(title)
                .typeFont(Typo.evidence.monospaced())
                .lineLimit(1).truncationMode(.middle)
            Text(path)
                .typeFont(Typo.evidenceQuiet.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.head)
            Spacer(minLength: 0)

            if exists {
                Button("Open") {
                    // No app opens some checksum lists. Show the file instead;
                    // only a path that is gone reads "unavailable".
                    if !FinderEvidenceActions.openFileOrFolder(path), !FinderEvidenceActions.revealInFinder(path) {
                        gonePaths.insert(path)
                    }
                }
                .buttonStyle(HoverHighlightButtonStyle())
                .typeFont(.caption)

                if canQuickLook {
                    Button("Quick Look") {
                        // As with Open and Reveal, never trust the cached
                        // availability after a drive or link could change.
                        guard FinderEvidenceActions.isSafeExistingPath(path) else {
                            gonePaths.insert(path)
                            return
                        }
                        quickLookURL = URL(fileURLWithPath: path)
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .typeFont(.caption)
                }

                Button("Reveal") {
                    if !FinderEvidenceActions.revealInFinder(path) { gonePaths.insert(path) }
                }
                .buttonStyle(HoverHighlightButtonStyle())
                .typeFont(.caption)
            } else {
                Text("unavailable")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
            }

            Button {
                FinderEvidenceActions.copyToPasteboard(path)
                copiedArtifactPath = path
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if copiedArtifactPath == path { copiedArtifactPath = nil }
                }
            } label: {
                Image(systemName: copiedArtifactPath == path ? "checkmark" : "doc.on.doc")
                    .imageScale(.small)
                    .foregroundStyle(copiedArtifactPath == path ? Semantics.successText : .secondary)
            }
            .buttonStyle(HoverHighlightButtonStyle())
            .help("Copy path to clipboard")
            .accessibilityLabel(copiedArtifactPath == path ? "Path copied" : "Copy path")
        }
    }

    // MARK: - Evidence Content & Checksum Table

    private func query(for current: LoadedJobEvidence) -> ChecksumQuery {
        ChecksumQuery(loadID: current.id, search: searchQuery, outcome: filterOutcome, order: sortOrder)
    }

    private func evidenceContent(_ evidence: JobReceiptEvidence, query: ChecksumQuery) -> some View {
        let ready = rows?.query == query
        let shown = ready ? rows?.shown ?? [] : []
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                TextField("Filter files or checksums…", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .typeFont(Typo.evidence)
                    .frame(maxWidth: 280)

                Picker("Outcome", selection: $filterOutcome) {
                    Text("All (\(evidence.files.count))").tag("all")
                    Text("Verified").tag("verified")
                    Text("Skipped").tag("skipped")
                    Text("Size-only").tag("size-only")
                    Text("Failed").tag("failed")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 340)

                Spacer()

                if !ready {
                    ProgressView().controlSize(.small).accessibilityLabel("Updating checksums")
                } else if evidence.isTruncated {
                    Text("Showing first \(evidence.files.count.formatted()) of \(evidence.totalFilesInReceipt.formatted()) files")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                } else {
                    Text(fileCount(shown.count))
                        .typeFont(Typo.evidenceQuiet.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            checksumTable(shown, ready: ready)
        }
        .task(id: query) {
            if !query.search.isEmpty, rows?.query.search != query.search {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled,
                  let result = try? await worker.rows(evidence.files, matching: query, previous: rows),
                  !Task.isCancelled, let loaded, loaded.id == query.loadID,
                  query == self.query(for: loaded) else { return }
            rows = result
        }
    }

    /// `files` arrives already filtered and sorted (see evidenceContent).
    private func checksumTable(_ files: [FileChecksumRecord], ready: Bool) -> some View {
        Table(files, sortOrder: $sortOrder) {
            TableColumn("File", value: \.path) { file in
                Text(file.path)
                    .typeFont(Typo.evidence.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                    .contextMenu {
                        Button("Copy Path") {
                            FinderEvidenceActions.copyToPasteboard(file.path)
                        }
                    }
            }

            TableColumn("Size", value: \.size) { file in
                Text(file.formattedSize)
                    .typeFont(Typo.evidenceQuiet.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80, max: 110)

            TableColumn("Algorithm") { file in
                Text(file.primaryChecksum?.algorithm.uppercased() ?? "—")
                    .typeFont(.caption2.weight(.semibold).monospaced())
                    .foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 75, max: 110)

            TableColumn("Recorded Checksum") { file in
                checksumCell(file)
            }
            .width(min: 180, ideal: 240)

            TableColumn("Status", value: \.outcomeDisplayRank) { file in
                statusBadge(file.outcome)
            }
            .width(min: 60, ideal: 70, max: 100)
        }
        .alternatingRowBackgrounds(.enabled)
        // The artifacts section above grows with manifests/destinations;
        // the floor keeps the evidence rows from being squeezed to just a
        // header row at the sheet's minimum height.
        .frame(minHeight: 200, maxHeight: .infinity)
        .layoutPriority(1)
        .overlay {
            if ready && files.isEmpty {
                Text("No files match the filter.")
                    .typeFont(Typo.evidenceQuiet)
                    .foregroundStyle(.tertiary)
                    .padding(10)
                    .background(.background, in: .rect(cornerRadius: 8))
            }
        }
    }

    @ViewBuilder
    private func checksumCell(_ file: FileChecksumRecord) -> some View {
        if let checksum = file.primaryChecksum {
            HStack(spacing: 4) {
                Text(checksum.hex)
                    .typeFont(Typo.evidenceQuiet.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(1)
                Button {
                    FinderEvidenceActions.copyToPasteboard(checksum.hex)
                    copiedChecksumPath = file.path
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if copiedChecksumPath == file.path { copiedChecksumPath = nil }
                    }
                } label: {
                    Image(systemName: copiedChecksumPath == file.path ? "checkmark" : "doc.on.doc")
                        .typeFont(.caption2)
                        .foregroundStyle(copiedChecksumPath == file.path ? Semantics.successText : .secondary)
                }
                .buttonStyle(HoverHighlightButtonStyle())
                .help("Copy checksum")
                .accessibilityLabel(copiedChecksumPath == file.path
                                    ? "Checksum copied" : "Copy checksum")
            }
        } else {
            Text("no checksum recorded")
                .typeFont(Typo.evidenceQuiet)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func statusBadge(_ outcome: String) -> some View {
        switch outcome {
        case "verified":
            Text("verified")
                .typeFont(.caption2.weight(.semibold))
                .foregroundStyle(Semantics.successText)
        case "skipped":
            Text("skipped")
                .typeFont(.caption2.weight(.semibold))
                .foregroundStyle(Semantics.warningText)
        case "size-only":
            Text("size-only")
                .typeFont(.caption2.weight(.semibold))
                .foregroundStyle(Semantics.warningText)
        default:
            Text("FAILED")
                .typeFont(.caption2.weight(.bold))
                .foregroundStyle(Semantics.dangerText)
        }
    }

    // MARK: - Failure State

    @ViewBuilder
    private func failureView(_ error: ReceiptParseError, _ current: LoadedJobEvidence) -> some View {
        if case .fileNotFound = error {
            missingReceiptView(current)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Label("Couldn’t read the receipt", systemImage: "exclamationmark.octagon.fill")
                    .typeFont(.headline.weight(.semibold))
                    .foregroundStyle(Semantics.dangerText)
                Text(error.localizedDescription)
                    .typeFont(Typo.safetyBody)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("Checksums are hidden because this receipt didn't pass Dumptruck's checks.")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Semantics.danger.opacity(Semantics.wash), in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Semantics.danger.opacity(0.35)))
        }
    }

    /// A missing receipt is usually a running copy or an ejected backup
    /// drive, not damage, so it gets a neutral note instead of the red state.
    private func missingReceiptView(_ current: LoadedJobEvidence) -> some View {
        let dests = current.request.folders
        let message: String
        if job.isRunning {
            message = "Checksums appear here when this copy finishes."
        } else if dests.contains(where: { !current.availablePaths.contains($0) }) {
            message = "A backup folder is unavailable. Connect the drive and choose View Checksums again."
        } else {
            message = "No receipt file was found for this job. A copy that failed or was refused before finishing may not have one."
        }
        return Label(message, systemImage: "externaldrive.badge.questionmark")
            .typeFont(Typo.safetyBody)
            .foregroundStyle(.secondary)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: .rect(cornerRadius: 8))
    }

    // MARK: - Footer

    private func footer(_ current: LoadedJobEvidence?) -> some View {
        HStack {
            if let current, case let .success(evidence) = current.result {
                Button(copying ? "Copying…" : "Copy All Checksums") {
                    copying = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Copy all recorded checksums in the table’s order, including files the search is hiding")
                .disabled(copying || rows?.query != query(for: current))
                .task(id: copying) {
                    guard copying else { return }
                    defer { copying = false }
                    guard let rows, rows.query.loadID == current.id,
                          let payload = try? await worker.clipboard(rows),
                          !Task.isCancelled, loaded?.id == current.id,
                          current.request == JobEvidenceRequest(job) else { return }
                    if payload.count > 0 { FinderEvidenceActions.copyToPasteboard(payload.text) }
                    let missing = rows.sorted.count - payload.count
                    let noun = payload.count == 1 ? "checksum" : "checksums"
                    var note = "Copied \(payload.count) \(noun)"
                    if missing > 0 {
                        note += missing == 1 ? ". 1 file has none." : ". \(missing) files have none."
                    }
                    showCopyNote(note)
                }

                Button("Copy Receipt Path") {
                    FinderEvidenceActions.copyToPasteboard(evidence.receiptFilePath)
                    showCopyNote("Receipt path copied")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let copyNote {
                    Label(copyNote, systemImage: "checkmark")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.successText)
                }
            }

            Spacer()

            Button("Close") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .controlSize(.regular)
        }
        .padding(.top, 4)
    }

    private func showCopyNote(_ note: String) {
        copyNote = note
        AccessibilityNotification.Announcement(note).post()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if copyNote == note { copyNote = nil }
        }
    }
}

import QuickLook
import SwiftUI

/// Persistent Searchable & Filterable Job History with Operator-Initiated CSV Export.
///
/// INVARIANTS:
/// 1. Backed exclusively by JobJournal (via AppModel.jobs) — the single persistent history source.
/// 2. Search operates strictly on safe display metadata without exposing or indexing file lists.
/// 3. Filterable by terminal result and date range with stable deterministic ordering.
/// 4. Historical display/actions never grant eject or wipe authority; restored entries remain historical.
/// 5. CSV export produces RFC 4180 output with formula-injection neutralization and privacy exclusions.
struct JobHistoryView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var searchQuery = ""
    @State private var statusFilter: JobHistoryStatusFilter = .all
    @State private var dateFilter: JobHistoryDateFilter = .allTime
    @State private var customStartDate = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var customEndDate = Date()
    @State private var sortOrder: JobHistorySortOrder = .newestFirst

    @State private var selectedEvidenceJob: Job?
    @State private var quickLookURL: URL?
    @State private var exportNotification: String?
    @State private var exportError: String?

    @State private var selectedJobIDs: Set<UUID> = []
    @State private var isSelectionMode: Bool = false
    @State private var isGeneratingWrapReport: Bool = false
    /// A refused single-card wrap shows under the row that was clicked.
    @State private var wrapRefusals: [UUID: String] = [:]

    private var customRange: ClosedRange<Date>? {
        if dateFilter == .custom {
            return JobHistoryDateFilter.customRange(from: customStartDate, to: customEndDate)
        }
        return nil
    }

    private var filteredJobs: [Job] {
        JobHistoryFilterEngine.filterAndSort(
            jobs: model.jobs,
            query: searchQuery,
            statusFilter: statusFilter,
            dateFilter: dateFilter,
            customDateRange: customRange,
            sortOrder: sortOrder
        )
    }

    /// Selected cards the current filter shows. Hidden selections are kept
    /// for when the filter clears, but the wrap report covers only these.
    private var visibleSelectedIDs: Set<UUID> {
        selectedJobIDs.intersection(filteredJobs.map(\.id))
    }

    var body: some View {
        // Filter and sort once per render; every count below reads this.
        let shown = filteredJobs
        return VStack(spacing: 0) {
            headerBar(shown)
            Divider()

            if let journalError = model.journalError {
                Label(journalError, systemImage: "exclamationmark.octagon.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.dangerText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Semantics.danger.opacity(Semantics.wash))
                Divider()
            }

            if let notice = exportNotification {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.successText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Semantics.success.opacity(Semantics.wash))
                Divider()
            }

            if let err = exportError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.dangerText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Semantics.danger.opacity(Semantics.wash))
                Divider()
            }

            filterToolbar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            summaryStrip(shown)

            Divider()

            if shown.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { job in
                            HistoryJobRow(
                                job: job,
                                isSelectionMode: isSelectionMode,
                                isSelected: selectedJobIDs.contains(job.id),
                                isGeneratingWrapReport: isGeneratingWrapReport,
                                wrapRefusal: wrapRefusals[job.id],
                                onDismissWrapRefusal: { wrapRefusals[job.id] = nil },
                                onToggleSelect: {
                                    if selectedJobIDs.contains(job.id) {
                                        selectedJobIDs.remove(job.id)
                                    } else {
                                        selectedJobIDs.insert(job.id)
                                    }
                                },
                                onInspectEvidence: { selectedEvidenceJob = job },
                                onQuickLook: { quickLookURL = $0 },
                                onWrapReportSingle: { triggerWrapReport(singleJob: job) }
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(minWidth: 800, idealWidth: 920, minHeight: 520, idealHeight: 640)
        .sheet(item: $selectedEvidenceJob) { job in
            JobEvidenceView(job: job)
        }
        .quickLookPreview($quickLookURL)
    }

    private func headerBar(_ shown: [Job]) -> some View {
        let visibleSelected = selectedJobIDs.intersection(shown.map(\.id))
        return HStack(spacing: 12) {
            Label("Job History", systemImage: "clock.arrow.circlepath")
                .typeFont(.headline)
            Spacer()

            Button {
                triggerWrapReport()
            } label: {
                Label(visibleSelected.isEmpty ? "Wrap Report…" : "Wrap Report (\(visibleSelected.count))…",
                      systemImage: "doc.richtext")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(shown.isEmpty || isGeneratingWrapReport)
            .help(visibleSelected.isEmpty
                  ? "Create a Wrap Report (HTML and PDF) for all \(shown.count) shown \(shown.count == 1 ? "card" : "cards")"
                  : "Create a Wrap Report (HTML and PDF) for \(visibleSelected.count) selected \(visibleSelected.count == 1 ? "card" : "cards")")
            .accessibilityLabel("Generate shoot day wrap report")

            Button {
                triggerCSVExport()
            } label: {
                Label("Export CSV…", systemImage: "arrow.down.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(shown.isEmpty)
            .help("Export the cards shown to a CSV spreadsheet")
            .accessibilityLabel("Export job history to CSV")

            Button("Done") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            // Escape closes History; Return stays in the search field.
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var filterToolbar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search cards…", text: boundedSearchQuery)
                        .textFieldStyle(.plain)
                        .typeFont(.callout)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(HoverHighlightButtonStyle())
                        .accessibilityLabel("Clear search text")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))

                Picker("Status", selection: $statusFilter) {
                    ForEach(JobHistoryStatusFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .frame(width: 170)

                Picker("Date", selection: $dateFilter) {
                    ForEach(JobHistoryDateFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .frame(width: 150)

                Picker("Sort", selection: $sortOrder) {
                    ForEach(JobHistorySortOrder.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .frame(width: 180)
            }

            if dateFilter == .custom {
                HStack(spacing: 12) {
                    DatePicker("From", selection: $customStartDate, displayedComponents: [.date])
                        .datePickerStyle(.compact)
                    DatePicker("To", selection: $customEndDate, displayedComponents: [.date])
                        .datePickerStyle(.compact)
                    Spacer()
                }
                .typeFont(.caption)
            }
        }
    }

    private func summaryStrip(_ shown: [Job]) -> some View {
        HStack(spacing: 8) {
            Text((shown.count == model.jobs.count ? "\(shown.count) card\(shown.count == 1 ? "" : "s")"
                  : "\(shown.count) of \(model.jobs.count) cards")
                 + (shown.isEmpty ? "" : ", \(bytesString(shown.reduce(0) { $0 + $1.bytesTotal }))"))
                .monospacedDigit()
                .typeFont(Typo.evidence.weight(.medium))
                .foregroundStyle(.secondary)

            // The journal drops the oldest finished jobs past its cap; say so,
            // or a missing card reads as never copied.
            if model.jobs.count >= JobJournalSchema.defaultHistoryLimit {
                Text("History keeps the latest \(JobJournalSchema.defaultHistoryLimit) cards. Older reports stay on each drive and on this Mac.")
                    .typeFont(Typo.evidenceQuiet)
                    .foregroundStyle(.secondary)
                    .help("Reports are in the Reports folder on each backup drive and in Application Support/Dumptruck/reports.")
            }

            if !shown.isEmpty {
                Button(isSelectionMode ? "Done Selecting" : "Select Cards") {
                    isSelectionMode.toggle()
                    if !isSelectionMode {
                        selectedJobIDs.removeAll()
                    }
                }
                .buttonStyle(.link).hoverHighlight()
                .typeFont(.caption)

                if isSelectionMode {
                    Button("Select All (\(shown.count))") {
                        selectedJobIDs = Set(shown.map(\.id))
                    }
                    .buttonStyle(.link).hoverHighlight()
                    .typeFont(.caption)

                    if !selectedJobIDs.isEmpty {
                        Button("Clear Selection") {
                            selectedJobIDs.removeAll()
                        }
                        .buttonStyle(.link).hoverHighlight()
                        .typeFont(.caption)
                    }
                }
            }

            Spacer()

            if isFilterActive {
                Button("Reset Filters") {
                    searchQuery = ""
                    statusFilter = .all
                    dateFilter = .allTime
                    sortOrder = .newestFirst
                }
                .buttonStyle(.link).hoverHighlight()
                .typeFont(.caption)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    private var isFilterActive: Bool {
        !searchQuery.isEmpty || statusFilter != .all || dateFilter != .allTime || sortOrder != .newestFirst
    }

    /// Keep untrusted paste/automation input bounded before it reaches the
    /// filter engine or participates in view invalidation.
    private var boundedSearchQuery: Binding<String> {
        Binding(
            get: { searchQuery },
            set: { searchQuery = String($0.prefix(HistoryExport.maxSearchQueryLength)) }
        )
    }

    private var emptyState: some View {
        // A failed save sets the same error while the history is in memory.
        let notLoaded = model.journalError != nil && model.jobs.isEmpty
        return ContentUnavailableView {
            Label(notLoaded ? "History Not Loaded" : "No Matching Cards", systemImage: "tray")
                .typeFont(.title3.weight(.medium))
        } description: {
            // A failed load leaves the list empty; don't claim no history exists.
            Text(notLoaded
                 ? "History could not be loaded, so this list is empty. See the message above."
                 : (isFilterActive
                    ? "No cards match your current search or filter settings."
                        + (model.jobs.count >= JobJournalSchema.defaultHistoryLimit
                           ? " History keeps only the latest \(JobJournalSchema.defaultHistoryLimit) cards; older reports stay on each drive."
                           : "")
                    : "No cards have been recorded in the job history yet."))
                .typeFont(.callout)
                .foregroundStyle(.secondary)
        } actions: {
            if isFilterActive, !notLoaded {
                Button("Clear All Filters") {
                    searchQuery = ""
                    statusFilter = .all
                    dateFilter = .allTime
                    sortOrder = .newestFirst
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func triggerCSVExport() {
        exportError = nil
        exportNotification = nil

        let jobsToExport = filteredJobs
        guard !jobsToExport.isEmpty else {
            exportError = "No cards available to export."
            return
        }

        let filename = HistoryExport.defaultFilename(count: jobsToExport.count)
        HistoryExport.exportWithSavePanel(
            jobs: jobsToExport,
            suggestedFilename: filename,
            parentWindow: NSApp.keyWindow
        ) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let url):
                    exportNotification = "Exported \(jobsToExport.count) \(jobsToExport.count == 1 ? "card" : "cards") to \(url.lastPathComponent)"
                case .failure(let error):
                    if let csvErr = error as? CSVExportError, csvErr == .exportCancelled {
                        // User clicked cancel in save panel — silent
                        return
                    }
                    exportError = error.localizedDescription
                }
            }
        }
    }

    private func triggerWrapReport(singleJob: Job? = nil) {
        exportError = nil
        exportNotification = nil
        if let singleJob { wrapRefusals[singleJob.id] = nil }
        // A row's refusal goes under that row; the header's goes in the banner.
        let refuse: (String) -> Void = { message in
            if let singleJob { wrapRefusals[singleJob.id] = message } else { exportError = message }
        }
        guard !isGeneratingWrapReport else {
            refuse("A Wrap Report is already being created.")
            return
        }

        let targetJobs: [Job]
        if let singleJob {
            targetJobs = [singleJob]
        } else if !visibleSelectedIDs.isEmpty {
            let visible = visibleSelectedIDs
            targetJobs = filteredJobs.filter { visible.contains($0.id) }
        } else {
            targetJobs = filteredJobs
        }

        let plan: WrapReportPlan
        switch WrapReportPlan.make(targetJobs) {
        case .failure(let error): refuse(error.message); return
        case .success(let made): plan = made
        }
        let skippedNote = plan.skippedNote

        let panel = NSOpenPanel()
        panel.title = "Select Output Folder for Shoot Day Wrap Report"
        panel.prompt = "Save Report Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        let count = plan.labels.count
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let selectedURL = panel.url else { return }
            isGeneratingWrapReport = true
            exportError = nil
            exportNotification = "Creating Wrap Report for \(count) \(count == 1 ? "card" : "cards")\(skippedNote)…"

            WrapReportRunner.generate(
                receiptPaths: plan.receiptPaths,
                outputDirectory: selectedURL,
                title: plan.title,
                enginePython: model.enginePython,
                engineRoot: model.engineRoot
            ) { result in
                DispatchQueue.main.async {
                    self.isGeneratingWrapReport = false
                    switch result {
                    case .success(let wrapRes):
                        self.exportNotification = wrapRes.summary(skippedNote: skippedNote)
                        self.quickLookURL = URL(fileURLWithPath: wrapRes.pdfGenerated
                            ? wrapRes.pdfPath ?? wrapRes.htmlPath : wrapRes.htmlPath)
                    case .failure(let error):
                        self.exportNotification = nil
                        if let singleJob {
                            self.wrapRefusals[singleJob.id] = error.localizedDescription
                        } else {
                            self.exportError = error.localizedDescription
                        }
                    }
                }
            }
        }

        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            let response = panel.runModal()
            handleResponse(response)
        }
    }
}

/// One row in the history list representing a persistent historical transfer.
/// Authority invariant: Eject/Wipe authority is NEVER granted here.
private struct HistoryJobRow: View {
    @AppStorage(Pref.verifyMode) private var verifyMode = "full"
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var job: Job
    let isSelectionMode: Bool
    let isSelected: Bool
    let isGeneratingWrapReport: Bool
    let wrapRefusal: String?
    let onDismissWrapRefusal: () -> Void
    let onToggleSelect: () -> Void
    let onInspectEvidence: () -> Void
    let onQuickLook: (URL) -> Void
    let onWrapReportSingle: () -> Void

    private var formattedDate: String {
        let date = job.finishedDate ?? job.startedDate ?? job.createdDate
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df.string(from: date)
    }

    var body: some View {
        let liveNote = model.liveClearanceNote(for: job)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if isSelectionMode {
                    Button {
                        onToggleSelect()
                    } label: {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            .typeFont(.title3)
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .accessibilityLabel(isSelected ? "Deselect \(job.label)" : "Select \(job.label)")
                }

                RollTape(name: job.label, size: .small)

                Text(formattedDate)
                    .typeFont(Typo.evidenceQuiet)
                    .foregroundStyle(.secondary)

                if job.errorCount > 0 {
                    Label("\(job.errorCount)", systemImage: "xmark.octagon.fill")
                        .typeFont(.caption.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(Semantics.dangerText)
                        .accessibilityLabel("\(job.errorCount) \(job.errorCount == 1 ? "error" : "errors")")
                }

                Spacer()

                VerdictBadge(job: job, liveClearanceNote: liveNote,
                             receipt: true, datedHistory: true)
                    .layoutPriority(1)
            }

            if let reason = job.destinationAuthorityWithdrawn, !job.destinationAuthorityWithdrawnByEjection {
                Label("Keep the card. " + reason, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let liveNote {
                Text(liveNote).typeFont(Typo.safetyBody)
                    .foregroundStyle(job.destinationCheckPending ? Semantics.runningText : Semantics.warningText)
            } else if job.verdict == .safeToWipe,
                      job.restoredFromJournal || job.destinationAuthorityWithdrawnByEjection {
                Text("Recorded at offload. Verify again before clearing the card.")
                    .typeFont(Typo.safetyBody)
                    .foregroundStyle(.secondary)
            }

            // Summary data strip
            HStack(spacing: 12) {
                let destCount = job.destinations.isEmpty ? job.laneRoots.count : job.destinations.count
                let clean = job.fullyVerified && !job.isRunning && job.trustedPrior == 0
                    && !job.verifiedNeedsAttention && job.destinationAuthorityWithdrawn == nil
                let summary = clean && liveNote == nil
                    ? JobHeaderBand.backupSummary(for: job) : StartSummary.destinationCount(destCount)
                Label(summary, systemImage: "externaldrive.fill")
                    .typeFont(Typo.evidence)
                    .foregroundStyle(.secondary)

                Text("\(job.filesCopied.formatted()) copied, \(job.filesSkipped.formatted()) skipped"
                     + (job.filesFailed > 0 ? ", \(job.filesFailed.formatted()) failed" : ""))
                    .typeFont(job.filesFailed > 0 ? Typo.safety.monospacedDigit() : Typo.safetyBody.monospacedDigit())
                    .foregroundStyle(job.filesFailed > 0 ? Semantics.dangerText : .secondary)

                Text("\(bytesString(job.bytesFinished)) of \(bytesString(job.bytesTotal))")
                    .typeFont(Typo.evidenceQuiet.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()
            }

            if job.trustedPrior > 0, job.verdict == .verifiedKeepCard {
                Text(JobHeaderBand.checkedFilesLine(for: job)).typeFont(Typo.safetyBody)
            }

            // Amber only for reasons that need a look; routine ones (one
            // drive, picked files) keep the row quiet, as on the workbench.
            if !job.attentionBlockers.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(job.attentionBlockers, id: \.self) { b in
                        Label(JobHeaderBand.attentionLine(b, recheck: job.launchPlanSnapshot != nil
                                && JobHeaderBand.recheckEarlier(job, verifyMode: verifyMode)),
                              systemImage: "info.circle")
                            .typeFont(Typo.safety)
                            .foregroundStyle(Semantics.warningText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if let note = JobHeaderBand.keepCardNote(for: job) {
                Text(note).typeFont(Typo.safetyBody)
            }

            // Action row — strictly inspect / report / retry. NEVER eject authority.
            HStack(spacing: 18) {
                if !job.recordedNothing {
                    Button {
                        onInspectEvidence()
                    } label: {
                        Label {
                            Text("View Checksums")
                        } icon: {
                            // This symbol is taller than its neighbours' and would make
                            // the button taller too.
                            Image(systemName: "doc.text.magnifyingglass").frame(height: 12)
                        }
                    }
                    .controlSize(.small)
                    .help("See the checksums, ASC MHL manifests and reports from this offload")
                }

                let safeReports = JobEvidenceParser.validatedReportPaths(for: job) ?? []
                // Primary first; the other drives and this Mac's copy are the
                // fallback, checked at click time.
                let reports = safeReports.filter { $0 == job.reportPath }
                    + safeReports.filter { $0 != job.reportPath }
                if let report = reports.first {
                    Menu {
                        Button("Open Report") {
                            model.withExistingEvidence(job.id, reports) {
                                FinderEvidenceActions.openFileOrFolder($0)
                            }
                        }
                        Button("Quick Look Report") {
                            model.withExistingEvidence(job.id, reports) {
                                onQuickLook(URL(fileURLWithPath: $0))
                            }
                        }
                        Button("Reveal in Finder") {
                            model.withExistingEvidence(job.id, reports) {
                                FinderEvidenceActions.revealInFinder($0)
                            }
                        }
                        Button("Copy Report Path") {
                            FinderEvidenceActions.copyToPasteboard(report)
                        }
                    } label: {
                        Label("Report", systemImage: "doc.text")
                    } primaryAction: {
                        model.withExistingEvidence(job.id, reports) {
                            FinderEvidenceActions.openFileOrFolder($0)
                        }
                    }
                    .menuStyle(.button)
                    .controlSize(.small)
                }

                // Outside the Report menu: a wrap needs only the receipt,
                // and reports-off jobs have a receipt but no report.
                if job.receiptPath != nil, !job.isRunning {
                    Button {
                        onWrapReportSingle()
                    } label: {
                        Label("Wrap Report…", systemImage: "doc.richtext")
                    }
                    .controlSize(.small)
                    .disabled(isGeneratingWrapReport)
                    .help("Create a Wrap Report (HTML and PDF) for this card")
                }

                if job.launchPlanSnapshot != nil, !job.isRunning {
                    Button {
                        // Close History on success so the staged card on the
                        // bench is visible; a refusal keeps the sheet and its line.
                        if job.isArchive {
                            model.shootBook.section = .backups
                            openWindow(id: "shoot")
                            dismiss()
                        } else if model.stageRetry(job) { dismiss() }
                    } label: {
                        Label(JobHeaderBand.retryTitle(
                                recheckEarlier: JobHeaderBand.recheckEarlier(job, verifyMode: verifyMode),
                                copyAgain: JobHeaderBand.offersCopyAgain(job), archive: job.isArchive),
                              systemImage: job.isArchive ? "externaldrive" : "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help(job.isArchive ? "Archive copies are retried in Shoot Day." : "Stage this card on the workbench and close History. Nothing starts until you press Start Offload.")
                }

                Spacer()
            }
            // Text buttons: four bordered ones on every row outweighed the
            // cards they belong to.
            .buttonStyle(.borderless)
            .typeFont(.subheadline)
            .foregroundStyle(Typo.factInk)
            .padding(.top, 2)
            if let refusal = model.retryRefusals[job.id] {
                // Same per-card refusal as the workbench: a refused
                // Retry here must not look like a button that did nothing.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(refusal, systemImage: "exclamationmark.triangle.fill")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        model.dismissRetryRefusal(job.id)
                    } label: {
                        Image(systemName: "xmark")
                            .imageScale(.small).frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .help("Dismiss this message")
                    .accessibilityLabel("Dismiss retry message")
                }
            }
            if let wrapRefusal {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(wrapRefusal, systemImage: "exclamationmark.triangle.fill")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        onDismissWrapRefusal()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .help("Dismiss this message")
                    .accessibilityLabel("Dismiss wrap report message")
                }
            }
            if let note = model.evidenceNotes[job.id] {
                // A report on a drive that is gone says so here, not nothing.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(note, systemImage: "exclamationmark.triangle.fill")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        model.dismissEvidenceNote(job.id)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .help("Dismiss this message")
                    .accessibilityLabel("Dismiss report message")
                }
            }
        }
        // Flat rows and hairlines, as on the workbench. The verdict carries
        // the colour; boxes and edge stripes said it three times.
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Divider() }
    }
}

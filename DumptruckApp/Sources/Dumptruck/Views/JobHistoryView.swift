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
                    .font(Typo.safety)
                    .foregroundStyle(Semantics.dangerText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Semantics.danger.opacity(Semantics.wash))
                Divider()
            }

            if let notice = exportNotification {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(Typo.safety)
                    .foregroundStyle(Semantics.successText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Semantics.success.opacity(Semantics.wash))
                Divider()
            }

            if let err = exportError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(Typo.safety)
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
                    LazyVStack(spacing: 10) {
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
                .font(.headline)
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
                  ? "Generate shoot-day wrap report (HTML + PDF) for all \(shown.count) filtered card(s)"
                  : "Generate shoot-day wrap report (HTML + PDF) for \(visibleSelected.count) selected card(s)")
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
                        .font(.callout)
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
                .font(.caption)
            }
        }
    }

    private func summaryStrip(_ shown: [Job]) -> some View {
        HStack(spacing: 8) {
            Text("Showing \(shown.count) of \(model.jobs.count) cards")
                .font(Typo.evidence.weight(.medium))
                .foregroundStyle(.secondary)

            // The journal drops the oldest finished jobs past its cap; say so,
            // or a missing card reads as never copied.
            if model.jobs.count >= JobJournalSchema.defaultHistoryLimit {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text("History keeps the latest \(JobJournalSchema.defaultHistoryLimit) cards. Older reports stay on each drive and on this Mac.")
                    .font(Typo.evidenceQuiet)
                    .foregroundStyle(.secondary)
                    .help("Reports are in the Reports folder on each backup drive and in Application Support/Dumptruck/reports.")
            }

            if !shown.isEmpty {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text("\(bytesString(shown.reduce(0) { $0 + $1.bytesTotal })) total data")
                    .font(Typo.evidenceQuiet.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if !shown.isEmpty {
                Text("·")
                    .foregroundStyle(.tertiary)
                Button(isSelectionMode ? "Done Selecting" : "Select Cards") {
                    isSelectionMode.toggle()
                    if !isSelectionMode {
                        selectedJobIDs.removeAll()
                    }
                }
                .buttonStyle(.link).hoverHighlight()
                .font(.caption)

                if isSelectionMode {
                    Button("Select All (\(shown.count))") {
                        selectedJobIDs = Set(shown.map(\.id))
                    }
                    .buttonStyle(.link).hoverHighlight()
                    .font(.caption)

                    if !selectedJobIDs.isEmpty {
                        Button("Clear Selection") {
                            selectedJobIDs.removeAll()
                        }
                        .buttonStyle(.link).hoverHighlight()
                        .font(.caption)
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
                .font(.caption)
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
        ContentUnavailableView {
            Label(model.journalError != nil ? "History Not Loaded" : "No Matching Cards", systemImage: "tray")
                .font(.title3.weight(.medium))
        } description: {
            // A failed load leaves the list empty; don't claim no history exists.
            Text(model.journalError != nil
                 ? "History could not be loaded, so this list is empty. See the message above."
                 : (isFilterActive
                    ? "No cards match your current search or filter settings."
                        + (model.jobs.count >= JobJournalSchema.defaultHistoryLimit
                           ? " History keeps only the latest \(JobJournalSchema.defaultHistoryLimit) cards; older reports stay on each drive."
                           : "")
                    : "No cards have been recorded in the job history yet."))
                .font(.callout)
                .foregroundStyle(.secondary)
        } actions: {
            if isFilterActive, model.journalError == nil {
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
            refuse("A wrap report is already being generated.")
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

        guard !targetJobs.isEmpty else {
            refuse("No cards selected for wrap report.")
            return
        }

        // A wrap report protects no footage, so cards without a receipt are
        // left out and named in the notice instead of refusing the whole day.
        var skipped: [String] = []
        var receiptPaths: [String] = []
        var includedJobs: [Job] = []
        for job in targetJobs {
            if let url = JobEvidenceParser.findReceiptURL(for: job) {
                receiptPaths.append(url.path)
                includedJobs.append(job)
            } else {
                let reason = job.isRunning ? "still copying"
                    : (job.verdict == .failed ? "stopped or failed before a receipt"
                       : "receipt not found, is its drive connected?")
                skipped.append("\(job.label) (\(reason))")
            }
        }
        let skippedList = skipped.prefix(3).joined(separator: ", ")
            + (skipped.count > 3 ? " (and \(skipped.count - 3) more)" : "")

        guard !receiptPaths.isEmpty else {
            refuse("Cannot generate wrap report: no receipt on record for \(skippedList).")
            return
        }
        let skippedNote = skipped.isEmpty ? "" : ". Not included (no receipt): \(skippedList)"

        let uniqueReceipts = Array(Set(receiptPaths))
        guard uniqueReceipts.count == receiptPaths.count else {
            refuse("Duplicate receipts detected among selected cards.")
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Select Output Folder for Shoot Day Wrap Report"
        panel.prompt = "Save Report Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        let count = includedJobs.count
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let selectedURL = panel.url else { return }
            isGeneratingWrapReport = true
            exportError = nil
            exportNotification = "Generating shoot-day wrap report for \(count) card(s)\(skippedNote)…"

            let title = (count == 1
                ? "Shoot Day Wrap Report: \(includedJobs[0].label)"
                : "Shoot Day Wrap Report: \(count) Cards")
                + (skipped.isEmpty ? "" : " (Partial)")

            WrapReportRunner.generate(
                receiptPaths: receiptPaths,
                outputDirectory: selectedURL,
                title: title,
                enginePython: model.enginePython,
                engineRoot: model.engineRoot
            ) { result in
                DispatchQueue.main.async {
                    self.isGeneratingWrapReport = false
                    switch result {
                    case .success(let wrapRes):
                        if wrapRes.pdfGenerated, let pdf = wrapRes.pdfPath {
                            self.exportNotification = "Generated Wrap Report PDF & HTML (\(URL(fileURLWithPath: pdf).lastPathComponent))"
                                + skippedNote
                            self.quickLookURL = URL(fileURLWithPath: pdf)
                        } else {
                            let name = URL(fileURLWithPath: wrapRes.htmlPath).lastPathComponent
                            self.exportNotification = "Generated Wrap Report HTML (\(name))"
                                + (wrapRes.pdfNotice.map { ". No PDF: \($0)" } ?? "")
                                + skippedNote
                            self.quickLookURL = URL(fileURLWithPath: wrapRes.htmlPath)
                        }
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
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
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

    private var cardStroke: AnyShapeStyle {
        switch job.verdict {
        case .running:
            return AnyShapeStyle(Semantics.running.opacity(0.35))
        case .failed:
            return AnyShapeStyle(Semantics.danger.opacity(0.6))
        case .unverified:
            return AnyShapeStyle(Semantics.warning.opacity(0.6))
        case .safeToWipe, .verifiedKeepCard:
            return AnyShapeStyle(Color(nsColor: .separatorColor))
        }
    }

    private var cardRail: AnyShapeStyle {
        switch job.verdict {
        case .running:
            return AnyShapeStyle(Semantics.running)
        case .failed:
            return AnyShapeStyle(Semantics.danger)
        case .unverified:
            return AnyShapeStyle(Semantics.warning)
        case .safeToWipe, .verifiedKeepCard:
            return AnyShapeStyle(.quaternary)
        }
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
                            .font(.title3)
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .accessibilityLabel(isSelected ? "Deselect \(job.label)" : "Select \(job.label)")
                }

                Text(job.label)
                    .font(.headline.monospaced())
                    .lineLimit(1)

                Text("·")
                    .foregroundStyle(.tertiary)

                Text(formattedDate)
                    .font(Typo.evidenceQuiet)
                    .foregroundStyle(.secondary)

                if job.errorCount > 0 {
                    Label("\(job.errorCount)", systemImage: "xmark.octagon.fill")
                        .font(.caption.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(Semantics.dangerText)
                        .accessibilityLabel("\(job.errorCount) \(job.errorCount == 1 ? "error" : "errors")")
                }

                Spacer()

                VerdictBadge(job: job, liveClearanceNote: liveNote, datedHistory: true)
                    .layoutPriority(1)
            }

            if let reason = job.destinationAuthorityWithdrawn, !job.destinationAuthorityWithdrawnByEjection {
                Label("Keep the card. " + reason, systemImage: "exclamationmark.triangle.fill")
                    .font(Typo.safety)
                    .foregroundStyle(Semantics.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let liveNote {
                Text(liveNote).font(Typo.safetyBody)
                    .foregroundStyle(job.destinationCheckPending ? Semantics.runningText : Semantics.warningText)
            } else if job.verdict == .safeToWipe,
                      job.restoredFromJournal || job.destinationAuthorityWithdrawnByEjection {
                Text("Recorded at offload. Verify again before clearing the card.")
                    .font(Typo.safetyBody)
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
                    .font(Typo.evidence)
                    .foregroundStyle(.secondary)

                Text("·")
                    .foregroundStyle(.tertiary)

                Text("\(job.filesCopied.formatted()) copied · \(job.filesSkipped.formatted()) skipped"
                     + (job.filesFailed > 0 ? " · \(job.filesFailed.formatted()) FAILED" : ""))
                    .font(job.filesFailed > 0 ? Typo.safety.monospacedDigit() : Typo.safetyBody.monospacedDigit())
                    .foregroundStyle(job.filesFailed > 0 ? Semantics.dangerText : .secondary)

                Text("·")
                    .foregroundStyle(.tertiary)

                Text("\(bytesString(job.bytesFinished)) of \(bytesString(job.bytesTotal))")
                    .font(Typo.evidenceQuiet.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()
            }

            if job.trustedPrior > 0, job.verdict == .verifiedKeepCard {
                Text(JobHeaderBand.checkedFilesLine(for: job)).font(Typo.safetyBody)
            }

            // Amber only for reasons that need a look; routine ones (one
            // drive, picked files) keep the row quiet, as on the workbench.
            if !job.attentionBlockers.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(job.attentionBlockers, id: \.self) { b in
                        Label(Job.plainWipeBlocker(b), systemImage: "info.circle")
                            .font(Typo.safety)
                            .foregroundStyle(Semantics.warningText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if let note = JobHeaderBand.keepCardNote(for: job) {
                Text(note).font(Typo.safetyBody)
            }

            // Action row — strictly inspect / report / retry. NEVER eject authority.
            HStack(spacing: 10) {
                Button {
                    onInspectEvidence()
                } label: {
                    Label("View checksums", systemImage: "doc.text.magnifyingglass")
                }
                .controlSize(.small)
                .help("See the checksums, ASC MHL manifests and reports from this offload")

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
                    .help("Generate a shoot-day wrap report (HTML + PDF) for just this card")
                }

                if job.launchPlanSnapshot != nil, !job.isRunning {
                    Button {
                        // Close History on success so the staged card on the
                        // bench is visible; a refusal keeps the sheet and its line.
                        if model.stageRetry(job) { dismiss() }
                    } label: {
                        Label("Stage Retry", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("Stage this card back onto the workbench and close History (Start remains manual)")
                }

                Spacer()
            }
            .padding(.top, 2)
            if let refusal = model.retryRefusals[job.id] {
                // Same per-card refusal as the workbench: a refused Stage
                // Retry here must not look like a button that did nothing.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(refusal, systemImage: "exclamationmark.triangle.fill")
                        .font(Typo.safety)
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
                        .font(Typo.safety)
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
                        .font(Typo.safety)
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
        .padding(12)
        .background(.background.secondary, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(cardStroke, lineWidth: 1))
        .overlay(alignment: .leading) {
            UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8)
                .fill(cardRail)
                .frame(width: 4)
        }
    }
}

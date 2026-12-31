import AppKit
import SwiftUI
import UniformTypeIdentifiers

func displayProject(_ name: String) -> String {
    name.isEmpty ? "Untitled" : name
}

private func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
}

struct ShootDayView: View {
    @ObservedObject var book: ShootBook
    @AppStorage(Pref.projectName) private var project = ""

    var body: some View {
        NavigationSplitView {
            List(ShootBook.Section.allCases, selection: $book.section) { item in
                Label(item.rawValue, systemImage: item.icon).tag(item)
            }
            .navigationSplitViewColumnWidth(min: 162, ideal: 184)
            .safeAreaInset(edge: .bottom) {
                let current = book.context(project: project)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Active project").typeFont(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(displayProject(project)).typeFont(.headline).lineLimit(2)
                    Text(current.day).monospacedDigit()
                    Text(current.rules.summary).typeFont(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        } detail: {
            VStack(spacing: 0) {
                if let error = book.storageWarning {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Semantics.dangerText).padding(10)
                }
                switch book.section {
                case .rolls: RollCallView(book: book)
                case .rules: ShootSettingsView(book: book)
                case .clips: ClipCatalogView(book: book)
                case .verify: DriveAuditView(book: book)
                case .backups: BackupQueueView(book: book)
                }
            }
            .frame(minWidth: 740, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
            .navigationTitle("Shoot Day")
            .navigationSubtitle(book.section.rawValue)
        }
    }
}

private struct RollCallView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: ShootBook
    @AppStorage(Pref.projectName) private var activeProject = ""
    @State private var filter: RollGroup?
    @State private var adding = false
    @State private var exportError: String?
    @State private var showing = ShootBook.RollFilter.all

    private var current: ShootContext { book.context(project: activeProject) }
    private struct RollGroup: Hashable {
        let day: String
        let project: String
        var title: String { project.isEmpty ? day : "\(day), \(project)" }
    }
    private var currentGroup: RollGroup { RollGroup(day: current.day, project: activeProject) }
    private var group: RollGroup { filter ?? currentGroup }
    private var groups: [RollGroup] {
        Set(book.data.rolls.map { RollGroup(day: $0.day, project: $0.project) } + [currentGroup])
            .sorted { $0.title > $1.title }
    }
    private var rows: [DayRoll] {
        let target = group
        return book.data.rolls.filter { $0.day == target.day && $0.project == target.project }.sorted {
            $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    var body: some View {
        let all = rows
        let visible = book.filtered(all, by: showing)
        let selected = visible.first { $0.id == book.selectedRoll }
        let archives = all.flatMap(book.unfinishedBackups)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Shoot day", selection: Binding(get: { group }, set: { value in
                    filter = value == currentGroup ? nil : value
                    book.selectedRoll = nil
                    showing = .all
                })) {
                    ForEach(groups, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
                Spacer()
                Button(action: addExpected) { Label("Expected Rolls", systemImage: "plus") }
                    .help("Add camera or sound rolls to the active day")
                Button { export(visible) } label: {
                    Label("Export CSV (\(visible.count))", systemImage: "square.and.arrow.up")
                }
                .help("Export the visible rolls, including notes and handoffs")
                .disabled(visible.isEmpty)
            }
            HStack(spacing: 24) {
                total("Rolls", all.count)
                total("Missing", all.filter(\.missing).count, warning: true)
                total("Archives left", archives.count, warning: true)
                total("Whole cards", all.filter(\.wholeCardVerified).count)
                total("Partial", all.filter { $0.hasCopy && !$0.wholeCardVerified }.count, warning: true)
                total("Check copy", all.filter { $0.stage == .attention }.count, warning: true)
                total("Handed off", all.filter(\.isDelivered).count)
                Spacer()
            }
            if !all.isEmpty {
                Picker("Show rolls", selection: $showing) {
                    Text("All (\(all.count))").tag(ShootBook.RollFilter.all)
                    Text("Only issues (\(book.filtered(all, by: .issues).count))").tag(ShootBook.RollFilter.issues)
                    Text("Awaiting approval (\(book.filtered(all, by: .approvals).count))").tag(ShootBook.RollFilter.approvals)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if !archives.isEmpty {
                HStack {
                    Label(archiveSummary(archives), systemImage: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(Semantics.warningText)
                    Button("Open Backup Queue") { book.section = .backups }
                }
            }
            Divider()
            if all.isEmpty {
                ContentUnavailableView {
                    Label("No rolls logged", systemImage: "list.clipboard")
                } description: {
                    Text("Enter the rolls you expect from camera and sound. Offloads appear here automatically.")
                } actions: {
                    Button("Add Expected Rolls…", action: addExpected).buttonStyle(.borderedProminent)
                }
            } else {
                HSplitView {
                    rollList(visible)
                    if let selected {
                        RollDetail(book: book, roll: selected,
                                   job: model.jobs.first { $0.id == selected.jobID && $0.runID == selected.runID })
                            .id(selected.id)
                            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("Select a roll", systemImage: "rectangle.and.text.magnifyingglass",
                                               description: Text("Review copies, approvals and handoff notes."))
                            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxHeight: .infinity)
            }
            if let exportError { Text(exportError).foregroundStyle(Semantics.dangerText) }
        }
        .padding(20)
        .sheet(isPresented: $adding) { ExpectedRollSheet(book: book, context: current) }
        .onAppear { followSelection() }
        .onChange(of: book.selectedRoll) { _, _ in followSelection() }
        .onChange(of: currentGroup) { _, _ in
            filter = nil
            book.selectedRoll = nil
            showing = .all
        }
    }

    /// New rolls go to the active day, so show that day first.
    private func addExpected() {
        filter = nil
        book.selectedRoll = nil
        showing = .all
        adding = true
    }

    private func rollList(_ visible: [DayRoll]) -> some View {
        List(selection: $book.selectedRoll) {
            ForEach(departments(visible), id: \.self) { dept in
                let items = visible.filter { $0.department == dept }
                Section("\(dept): \(items.filter(\.wholeCardVerified).count) of \(items.count) whole cards verified") {
                    ForEach(items) { roll in rollRow(roll) }
                }
            }
        }
        .listStyle(.inset)
        .overlay {
            if visible.isEmpty {
                Text(showing == .approvals ? "No verified rolls are waiting for approval."
                    : "No missing, partial or damaged rolls, and no archive copies left to make.")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 270, idealWidth: 350, maxWidth: 550, maxHeight: .infinity)
    }

    private func archiveSummary(_ items: [BackupRequest]) -> String {
        let failed = items.filter { $0.state == .failed }.count
        let left = items.count - failed
        let parts = (failed > 0 ? ["\(failed) \(failed == 1 ? "needs" : "need") attention"] : [])
            + (left > 0 ? ["\(left) not finished"] : [])
        return "Archive copies: " + parts.joined(separator: ", ")
    }

    private func rollRow(_ roll: DayRoll) -> some View {
        let archives = book.unfinishedBackups(roll)
        return HStack {
            RollTape(name: roll.label, size: .small)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(roll.status)
                    .foregroundStyle(roll.needsAttention ? AnyShapeStyle(Semantics.warningText)
                                     : roll.wholeCardVerified ? AnyShapeStyle(Semantics.successText)
                                     : AnyShapeStyle(.secondary))
                if !roll.pendingApprovals.isEmpty {
                    Text("Needs " + roll.pendingApprovals.map { $0 == .qc ? "QC" : "editorial sign-off" }.joined(separator: " and "))
                        .foregroundStyle(Semantics.warningText)
                }
                // The worst one speaks for the rest.
                if let item = archives.first(where: { $0.state == .failed }) ?? archives.first {
                    Text(item.archiveStatus).foregroundStyle(Semantics.warningText)
                }
            }.typeFont(.callout)
            Image(systemName: book.isIssue(roll) ? "exclamationmark.triangle.fill"
                  : roll.wholeCardVerified ? "checkmark.circle" : "circle.dotted")
                .foregroundStyle(book.isIssue(roll) ? AnyShapeStyle(Semantics.warningText)
                                 : roll.wholeCardVerified ? AnyShapeStyle(Semantics.successText)
                                 : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
        }
        .padding(.vertical, 5)
        .tag(roll.id)
    }

    private func followSelection() {
        guard let roll = book.data.rolls.first(where: { $0.id == book.selectedRoll }) else { return }
        let value = RollGroup(day: roll.day, project: roll.project)
        if value != group { filter = value == currentGroup ? nil : value }
        if book.filtered([roll], by: showing).isEmpty { showing = .all }
    }

    private func departments(_ rows: [DayRoll]) -> [String] { Set(rows.map(\.department)).sorted() }

    private func total(_ label: String, _ count: Int, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(count.formatted()).typeFont(Typo.readout)
                .foregroundStyle(warning && count > 0 ? Semantics.warningText : Color.primary)
            Text(label).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }

    private func export(_ rows: [DayRoll]) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Roll call \(rows.first?.day ?? current.day).csv"
        panel.message = "Export \(rows.count) \(rows.count == 1 ? "roll" : "rolls") with copy locations, reviewer names, handoff notes and the roll log."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try book.csv(rows).write(to: url, atomically: true, encoding: .utf8)
            exportError = nil
        } catch { exportError = error.localizedDescription }
    }
}

private struct ExpectedRollSheet: View {
    @ObservedObject var book: ShootBook
    let context: ShootContext
    @Environment(\.dismiss) private var dismiss
    @State private var department = "Camera A"
    @State private var names = ""
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Expected rolls").typeFont(.title2.bold())
            Text("\(displayProject(context.project)), \(context.day)")
                .foregroundStyle(.secondary)
            TextField("Camera or sound unit", text: $department)
            HStack {
                ForEach(["Camera A", "Camera B", "Sound"], id: \.self) { d in
                    Button(d) { department = d }.controlSize(.small)
                }
            }
            Text("Use the same labels as the offload. Separate rolls with commas or new lines.")
            TextEditor(text: $names).typeFont(.body.monospaced()).frame(height: 120)
                .border(Color.secondary.opacity(0.35))
                .accessibilityLabel("Expected roll labels")
            if !note.isEmpty { Text(note).foregroundStyle(Semantics.warningText) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Rolls") {
                    if let refusal = ShootBook.labelRefusal(names) { note = refusal; return }
                    let count = book.expect(names, department: department, context: context)
                    if count == 0 { note = book.error ?? ShootBook.noNewLabels }
                    else { dismiss() }
                }.keyboardShortcut(.defaultAction)
                    .disabled(trimmed(department).isEmpty)
            }
        }.padding(22).frame(width: 444)
    }
}

private struct RollDetail: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: ShootBook
    let roll: DayRoll
    let job: Job?
    @State private var draft = NoteDraft("", "")
    @State private var recipient = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    RollTape(name: roll.label)
                    Spacer()
                    Text(roll.status).foregroundStyle(.secondary)
                }
                if let job {
                    RollDecision(job: job)
                } else if roll.runID != nil {
                    Text(roll.stage == .returned ? "This offload is no longer in the job history."
                         : "This offload is no longer in the job history. Offload the card again before you reuse it.")
                        .foregroundStyle(.secondary)
                }
                if !roll.destinations.isEmpty {
                    if roll.hasCopy {
                        let driveUnit = roll.copies == 1 ? "drive" : "drives"
                        Text("\(roll.copies) independent \(driveUnit) verified, \(ByteCountFormatter.string(fromByteCount: roll.bytes, countStyle: .file))")
                            .typeFont(.headline)
                    }
                    ForEach(roll.copyFolders, id: \.self) { root in
                        Button {
                            book.verifyPath = root
                            book.section = .verify
                        } label: {
                            Label(volumeRelativePath(root), systemImage: "externaldrive")
                                .lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(.link).help("Verify \(root)")
                    }
                    Button("Browse Clips and Run QC…") { book.showClips(roll) }
                }
                ForEach(book.unfinishedBackups(roll)) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.archiveStatus).typeFont(.headline).foregroundStyle(Semantics.warningText)
                        if item.state == .waiting { Text(model.backupWaitReason(item)) }
                        if item.state == .failed { Text(item.message).fixedSize(horizontal: false, vertical: true) }
                        Text("To \(item.roll)").lineLimit(1).truncationMode(.middle).help(item.roll)
                            .foregroundStyle(.secondary)
                        Button("Open Backup Queue") { book.section = .backups }
                    }
                }
                Divider()
                if roll.stage == .expected {
                    Button("Mark Received") { _ = book.markReceived(roll.id) }
                        .buttonStyle(.borderedProminent)
                    Button("Remove from Expected List") {
                        _ = book.removeExpected(roll.id)
                        book.selectedRoll = nil
                    }
                }
                if roll.stage == .verified || roll.stage == .handedOff {
                    TextField("Name of recipient", text: $recipient)
                    HStack {
                        if roll.stage == .verified {
                            Button(roll.wholeCardVerified ? "Log Drive Handoff" : "Log Partial Handoff") {
                                if book.handOff(roll.id, to: recipient) == nil { recipient = "" }
                            }
                        }
                        Button("Log Card Return") {
                            if model.cardReturnRefusal(roll) == nil,
                               book.returnCard(roll.id, to: recipient) == nil { recipient = "" }
                        }
                            .disabled(model.cardReturnRefusal(roll) != nil)
                            .help("Records a physical return after clearance. Never grants release.")
                    }.disabled(trimmed(recipient).isEmpty)
                    if let why = model.cardReturnRefusal(roll) {
                        Text(why).typeFont(.caption).foregroundStyle(.secondary)
                    }
                }
                TextField("Unit", text: $draft.option)
                TextField("Roll notes", text: $draft.notes, axis: .vertical).lineLimit(2...6)
                if draft.conflict {
                    Text("Someone changed this roll. Saved unit: \(roll.department). Saved notes: \(roll.notes)")
                        .foregroundStyle(Semantics.warningText).textSelection(.enabled)
                }
                HStack {
                    Button(draft.conflict ? "Replace Saved Details" : "Save Details") {
                        _ = book.saveDetails(roll.id, department: draft.option == roll.department ? nil : draft.option,
                                             notes: draft.notes == roll.notes ? nil : draft.notes)
                    }.disabled(draft.option.isEmpty || !draft.changed)
                    if draft.changed {
                        Text("Unsaved. Save before quitting.").typeFont(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text("Activity").typeFont(.headline)
                ForEach(Array(roll.log.reversed().enumerated()), id: \.offset) { _, event in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(event.text)
                        Text("\(event.at.formatted(date: .abbreviated, time: .standard)), \(event.by)")
                            .typeFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.bottom, 12)
        }
        .onAppear {
            draft = book.drafts.removeValue(forKey: roll.id) ?? NoteDraft(roll.notes, roll.department)
            draft.update(roll.notes, roll.department)
        }
        .onChange(of: roll.notes) { draft.update(roll.notes, roll.department) }
        .onChange(of: roll.department) { draft.update(roll.notes, roll.department) }
        .onDisappear { book.drafts[roll.id] = draft.changed ? draft : nil }
    }
}

private struct RollDecision: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var job: Job
    @State private var reviewer = ""
    @State private var reason: String?
    @State private var pending: ApprovalKind?
    @State private var recording = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if job.isRunning {
                ProgressView(job.activityText, value: Double(job.bytesFinished),
                             total: Double(max(job.bytesTotal, job.bytesFinished, 1)))
            } else if job.verdict == .safeToWipe && !job.destinationCheckPending
                        && !job.restoredFromJournal && model.isCurrentSourceVerdict(job) {
                Label("Cleared for reuse", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(Semantics.successText).typeFont(.headline)
            } else {
                Label(job.restoredFromJournal && !job.onlyApprovalsPending ? "Past offload check" : "Keep the card",
                      systemImage: "lock.fill").foregroundStyle(Semantics.warningText).typeFont(.headline)
                if let why = job.destinationAuthorityWithdrawn ?? model.liveClearanceNote(for: job) { Text(why) }
                ForEach(job.wipeBlockers.filter { reason in
                    !reason.hasPrefix("Pending approval:") &&
                        !(job.isFolderOffload && Job.isRoutineWipeBlocker(reason) && !reason.hasPrefix("selected folder:"))
                }, id: \.self) { blocker in
                    Text(Job.plainWipeBlocker(blocker)).typeFont(.callout)
                }
                if job.verdict == .failed || job.verdict == .unverified {
                    Text(job.verdictLine).foregroundStyle(Semantics.dangerText)
                }
            }
            if let rules = job.launchPlanSnapshot?.shoot?.rules {
                Text(rules.summary).foregroundStyle(.secondary)
            }
            ForEach(job.approvals, id: \.kind) { item in
                Label("\(item.kind.title): \(item.reviewer)", systemImage: "checkmark.circle")
            }
            if job.launchPlanSnapshot?.shoot?.rulesUnavailable == true {
                Text("Project rules were unavailable at launch. Offload the card again after restoring Shoot Day.")
                    .foregroundStyle(Semantics.warningText)
            } else if job.onlyApprovalsPending {
                if job.awaitingApproval && job.destinationCheckPending {
                    Text("Wait for the copy check to finish.").foregroundStyle(.secondary)
                } else if model.approvalRefusal(job) == nil {
                    TextField("Approved by", text: $reviewer)
                    ForEach(job.pendingApprovals, id: \.self) { kind in
                        Button("Record \(kind.title)…") { pending = kind }
                            .disabled(trimmed(reviewer).isEmpty || recording)
                    }
                }
                if recording {
                    ProgressView("Checking for changes").controlSize(.small)
                }
            } else if job.restoredFromJournal && !job.pendingApprovals.isEmpty {
                Text("This transfer ended with approvals pending. Offload the card again before signing off.")
                    .foregroundStyle(Semantics.warningText)
            }
            ReviewResumeView(review: model.shootBook.review, job: job,
                             offered: job.onlyApprovalsPending && !job.destinationCheckPending
                                 && model.approvalRefusal(job) != nil)
            if let reason { Text(reason).foregroundStyle(Semantics.dangerText) }
        }
        .alert("Record approval for \(job.label)?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending
        ) { kind in
            Button("Record Approval") {
                let name = reviewer
                reviewer = ""
                reason = nil
                recording = true
                Task {
                    reason = await model.approve(kind, for: job, reviewer: name)
                    recording = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { kind in
            Text("Confirm that \(reviewer) completed \(kind.title). The last approval can release this card and trigger auto-eject.")
        }
    }
}

private struct ShootSettingsView: View {
    @ObservedObject var book: ShootBook
    @AppStorage(Pref.projectName) private var project = ""

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private func binding<T>(_ path: WritableKeyPath<ProjectSettings, T>) -> Binding<T> {
        Binding(get: { book.settings(project)[keyPath: path] },
                set: { newValue in book.update(project) { $0[keyPath: path] = newValue } })
    }

    private var shootDate: Binding<Date> {
        Binding(get: {
            Self.dayFormatter.date(from: book.context(project: project).day) ?? Date()
        }, set: { date in book.update(project) { $0.dayOverride = ShootContext.dateKey(date) } })
    }

    var body: some View {
        let usesToday = book.settings(project).dayOverride == nil
        Form {
            Section("Production") {
                LabeledContent("Project", value: displayProject(project))
                HStack {
                    Text("Change the project and its folder template in Settings > Organize.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    SettingsLink { Text("Open Settings…") }
                }
                Toggle("Use today’s date", isOn: Binding(
                    get: { usesToday },
                    set: { automatic in book.update(project) {
                        $0.dayOverride = automatic ? nil : ShootContext.dateKey()
                    } }))
                if !usesToday {
                    DatePicker("Shoot day", selection: shootDate, displayedComponents: .date)
                }
            }
            Section("Card release") {
                Picker("Independent verified drives", selection: binding(\.rules.copies)) {
                    Text("Two").tag(2)
                    Text("Three").tag(3)
                }.pickerStyle(.segmented)
                Toggle("Require picture and sound QC", isOn: binding(\.rules.requireQC))
                Toggle("Require editorial sign-off", isOn: binding(\.rules.requireEditorial))
                Text("Record approvals by name in Roll call while the original card and its copies are still connected. These rules apply to new jobs. A background backup never releases a card.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section("Clip QC") {
                Picker("Expected frame rate", selection: binding(\.expectedFPS)) {
                    Text("Use each clip’s rate").tag(Double?.none)
                    ForEach(ProjectSettings.frameRates, id: \.self) { rate in
                        Text("\(rate.formatted()) fps").tag(Optional(rate))
                    }
                }
                Text("The Clips page flags off-speed footage for review. Use Check Clip or Check Roll to find unreadable frames.")
                    .foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
}

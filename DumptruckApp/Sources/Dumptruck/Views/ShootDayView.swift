import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
                    Text("ACTIVE PROJECT").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(project.isEmpty ? "Untitled" : project).font(.headline).lineLimit(2)
                    Text(current.day).monospacedDigit()
                    Text(current.rules.summary).font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        } detail: {
            VStack(spacing: 0) {
                if let error = book.error {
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
            .navigationTitle(book.section.rawValue)
        }
    }
}

private struct RollCallView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: ShootBook
    @AppStorage(Pref.projectName) private var activeProject = ""
    @State private var filter: String?
    @State private var adding = false
    @State private var exportError: String?
    @State private var unresolvedOnly = false

    private var current: ShootContext { book.context(project: activeProject) }
    private var group: String { filter ?? key(current.day, activeProject) }
    private func key(_ day: String, _ project: String) -> String {
        "\(day)   ·   \(project.isEmpty ? "Untitled" : project)"
    }
    private var groups: [String] {
        Set(book.data.rolls.map { key($0.day, $0.project) } + [key(current.day, activeProject)]).sorted(by: >)
    }
    private var rows: [DayRoll] {
        book.data.rolls.filter { key($0.day, $0.project) == group }.sorted {
            $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    var body: some View {
        let all = rows
        let selected = all.first { $0.id == book.selectedRoll }
        let problems = all.filter { $0.missing || $0.stage == .attention }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Shoot day", selection: Binding(get: { group }, set: { value in
                    filter = value == key(current.day, activeProject) ? nil : value
                    book.selectedRoll = nil
                    unresolvedOnly = false
                })) {
                    ForEach(groups, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().frame(maxWidth: 340)
                Spacer()
                Button { adding = true } label: { Label("Expected rolls", systemImage: "plus") }
                    .disabled(filter != nil)
                    .help("Add camera or sound rolls to the active day")
                Button { export(all) } label: { Label("Export CSV", systemImage: "square.and.arrow.up") }
                    .disabled(all.isEmpty)
            }
            HStack(spacing: 24) {
                total("Rolls", all.count)
                total("Missing", all.filter(\.missing).count, warning: true)
                total("Verified", all.filter(\.hasCopy).count)
                total("Check copy", all.filter { $0.stage == .attention }.count, warning: true)
                total("Handed off", all.filter(\.isDelivered).count)
                Spacer()
                Toggle("Only issues", isOn: $unresolvedOnly)
                    .toggleStyle(.button)
                    .disabled(problems.isEmpty && !unresolvedOnly)
            }
            Divider()
            if all.isEmpty {
                ContentUnavailableView {
                    Label("No rolls logged", systemImage: "list.clipboard")
                } description: {
                    Text("Enter the rolls you expect from camera and sound. Offloads appear here automatically.")
                } actions: {
                    Button("Add expected rolls…") { adding = true }.buttonStyle(.borderedProminent)
                }
            } else {
                HSplitView {
                    VStack(alignment: .leading, spacing: 8) {
                        List(selection: $book.selectedRoll) {
                            ForEach(departments(all), id: \.self) { dept in
                                let items = all.filter { $0.department == dept }
                                let visible = unresolvedOnly ? items.filter { !$0.hasCopy && ($0.missing || $0.stage == .attention) } : items
                                if !visible.isEmpty {
                                    Section("\(dept)   ·   \(items.filter(\.hasCopy).count) of \(items.count) verified") {
                                        ForEach(visible) { roll in
                                            HStack {
                                                Image(systemName: roll.missing ? "circle.dashed"
                                                      : roll.hasCopy ? "checkmark.circle" : "circle.dotted")
                                                Text(roll.label).font(.body.monospaced().weight(.medium))
                                                    .lineLimit(1).truncationMode(.middle)
                                                Spacer()
                                                Text(roll.stage.rawValue).font(.callout)
                                                if roll.stage == .attention || roll.missing {
                                                    Image(systemName: "exclamationmark.triangle.fill")
                                                        .foregroundStyle(Semantics.warningText)
                                                }
                                            }.padding(.vertical, 5).tag(roll.id)
                                        }
                                    }
                                }
                            }
                        }.listStyle(.inset)
                        .overlay {
                            if unresolvedOnly && problems.isEmpty { Text("No missing or damaged rolls.").foregroundStyle(.secondary) }
                        }
                    }.frame(minWidth: 270, idealWidth: 350, maxWidth: 550)
                    if let selected {
                        RollDetail(book: book, roll: selected,
                                   job: model.jobs.first { $0.id == selected.jobID })
                            .id(selected.id)
                            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("Select a roll", systemImage: "rectangle.and.text.magnifyingglass",
                                               description: Text("Review copies, approvals and handoff notes."))
                            .frame(minWidth: 340, maxWidth: .infinity)
                    }
                }
            }
            if let exportError { Text(exportError).foregroundStyle(Semantics.dangerText) }
        }
        .padding(20)
        .sheet(isPresented: $adding) { ExpectedRollSheet(book: book, context: current) }
        .onAppear { followSelection() }
        .onChange(of: book.selectedRoll) { _, _ in followSelection() }
    }

    private func followSelection() {
        guard let roll = book.data.rolls.first(where: { $0.id == book.selectedRoll }) else { return }
        let value = key(roll.day, roll.project)
        if value != group { filter = value == key(current.day, activeProject) ? nil : value }
        if roll.hasCopy { unresolvedOnly = false }
    }

    private func departments(_ rows: [DayRoll]) -> [String] { Set(rows.map(\.department)).sorted() }

    private func total(_ label: String, _ count: Int, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(count.formatted()).font(.title.monospacedDigit().weight(.semibold))
                .foregroundStyle(warning && count > 0 ? Semantics.warningText : Color.primary)
            Text(label).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }

    private func export(_ rows: [DayRoll]) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Roll call \(rows.first?.day ?? current.day).csv"
        panel.message = "Includes copy locations, review names, handoff notes and the roll log."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ShootBook.csv(rows).write(to: url, atomically: true, encoding: .utf8)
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
            Text("Expected rolls").font(.title2.bold())
            Text("\(context.project.isEmpty ? "Untitled" : context.project) · \(context.day)")
                .foregroundStyle(.secondary)
            TextField("Camera or sound unit", text: $department)
            HStack {
                ForEach(["Camera A", "Camera B", "Sound"], id: \.self) { d in
                    Button(d) { department = d }.controlSize(.small)
                }
            }
            Text("Use the same labels as the offload. Separate rolls with commas or new lines.")
            TextEditor(text: $names).font(.body.monospaced()).frame(height: 120)
                .border(Color.secondary.opacity(0.35))
                .accessibilityLabel("Expected roll labels")
            if !note.isEmpty { Text(note).foregroundStyle(Semantics.warningText) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add rolls") {
                    let count = book.expect(names, department: department, context: context)
                    if count == 0 { note = book.error ?? "Enter at least one new, valid roll label." }
                    else { dismiss() }
                }.keyboardShortcut(.defaultAction)
                    .disabled(department.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 444)
    }
}

private struct RollDetail: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: ShootBook
    let roll: DayRoll
    let job: Job?
    @State private var department = ""
    @State private var notes = ""
    @State private var recipient = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(roll.label).font(.title2.monospaced().weight(.semibold)).textSelection(.enabled)
                    Spacer()
                    Text(roll.stage.rawValue).foregroundStyle(.secondary)
                }
                if let job {
                    RollDecision(job: job, book: book)
                } else if roll.runID != nil {
                    Text("Historical record. Recheck the mounted source before releasing a card.")
                        .foregroundStyle(.secondary)
                }
                if !roll.destinations.isEmpty {
                    Text("\(roll.copies) independent drives · \(ByteCountFormatter.string(fromByteCount: roll.bytes, countStyle: .file))")
                        .font(.headline)
                    ForEach(roll.destinations, id: \.self) { base in
                        let root = (base as NSString).appendingPathComponent(roll.label)
                        Button {
                            book.verifyPath = root
                            book.section = .verify
                        } label: {
                            Label(volumeRelativePath(root), systemImage: "externaldrive")
                                .lineLimit(2).truncationMode(.middle)
                        }.buttonStyle(.link).help("Verify this copy")
                    }
                    Button("Browse clips and run QC…") {
                        book.clipRun = roll.runID
                        book.section = .clips
                    }
                }
                Divider()
                if roll.stage == .expected {
                    Button("Mark received") { advance(.received, "Received on set") }
                        .buttonStyle(.borderedProminent)
                    Button("Remove from expected list") {
                        book.save { $0.rolls.removeAll { $0.id == roll.id && $0.stage == .expected } }
                        book.selectedRoll = nil
                    }
                }
                if roll.stage == .verified || roll.stage == .handedOff {
                    TextField("Name of recipient", text: $recipient)
                    HStack {
                        if roll.stage == .verified {
                            Button("Log handoff") { advance(.handedOff, "Handed off to \(recipient)") }
                        }
                        Button("Log card return") { advance(.returned, "Card returned to \(recipient)") }
                            .disabled(!roll.releaseRecorded)
                            .help("Records a physical return after clearance. Never grants release.")
                    }.disabled(recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                TextField("Unit", text: $department)
                TextField("Roll notes", text: $notes, axis: .vertical).lineLimit(2...6)
                Button("Save details") {
                    book.editRoll(roll.id) {
                        $0.department = department
                        $0.notes = notes
                        $0.log.append(.init(text: "Updated roll details"))
                    }
                }.disabled(department.isEmpty || (notes == roll.notes && department == roll.department))
                Divider()
                Text("Activity").font(.headline)
                ForEach(Array(roll.log.reversed().enumerated()), id: \.offset) { _, event in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(event.text)
                        Text("\(event.at.formatted(date: .abbreviated, time: .standard)) · \(event.by)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.bottom, 12)
        }.onAppear { department = roll.department; notes = roll.notes }
    }

    private func advance(_ stage: DayRoll.Stage, _ text: String) {
        book.editRoll(roll.id) {
            $0.stage = stage
            $0.log.append(.init(text: text))
        }
        recipient = ""
    }
}

private struct RollDecision: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var job: Job
    @ObservedObject var book: ShootBook
    @State private var reviewer = ""
    @State private var reason: String?
    @State private var pending: ApprovalKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if job.isRunning {
                ProgressView(job.phase.displayName, value: Double(job.bytesFinished),
                             total: Double(max(job.bytesTotal, job.bytesFinished, 1)))
            } else if job.verdict == .safeToWipe && model.isCurrentSourceVerdict(job) {
                Label("Cleared for reuse", systemImage: "checkmark.shield.fill")
                    .foregroundStyle(Semantics.successText).font(.headline)
            } else {
                Label(job.restoredFromJournal ? "Historical check" : "Keep the card",
                      systemImage: "lock.fill").foregroundStyle(Semantics.warningText).font(.headline)
                if let why = job.destinationAuthorityWithdrawn { Text(why) }
                ForEach(job.wipeBlockers.filter { !$0.hasPrefix("Pending approval:") }, id: \.self) { reason in
                    Text(Job.plainWipeBlocker(reason)).font(.callout)
                }
                if job.verdict == .failed || job.verdict == .unverified {
                    Text(job.verdictLine).foregroundStyle(Semantics.dangerText)
                }
            }
            if let rules = job.launchPlanSnapshot?.shoot?.rules {
                Text(rules.summary).foregroundStyle(.secondary)
            }
            ForEach(job.approvals, id: \.kind) { item in
                Label("\(item.kind.title) · \(item.reviewer)", systemImage: "checkmark.circle")
            }
            if job.awaitingApproval {
                if let message = model.approvalRefusal(job) {
                    Text(message).foregroundStyle(Semantics.warningText)
                } else {
                    TextField("Approved by", text: $reviewer)
                    ForEach(job.pendingApprovals, id: \.self) { kind in
                        Button("Record \(kind.title)…") { pending = kind }
                            .disabled(reviewer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            if let reason { Text(reason).foregroundStyle(Semantics.dangerText) }
        }
        .alert("Record approval for \(job.label)?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending
        ) { kind in
            Button("Record approval") {
                reason = model.approve(kind, for: job, reviewer: reviewer)
                reviewer = ""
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

    private func binding<T>(_ path: WritableKeyPath<ProjectSettings, T>) -> Binding<T> {
        Binding(get: { book.settings(project)[keyPath: path] },
                set: { newValue in book.update(project) { $0[keyPath: path] = newValue } })
    }

    private var shootDate: Binding<Date> {
        Binding(get: {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.date(from: book.context(project: project).day) ?? Date()
        }, set: { date in book.update(project) { $0.dayOverride = ShootContext.dateKey(date) } })
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Project", value: project.isEmpty ? "Untitled" : project)
                Text("Use Settings › Organize to change the active project and its destination template.")
                    .foregroundStyle(.secondary)
                Toggle("Use today’s date", isOn: Binding(
                    get: { book.settings(project).dayOverride == nil },
                    set: { automatic in book.update(project) {
                        $0.dayOverride = automatic ? nil : ShootContext.dateKey()
                    } }))
                if book.settings(project).dayOverride != nil {
                    DatePicker("Shoot day", selection: shootDate, displayedComponents: .date)
                }
            } header: { Text("Production") }
            Section {
                Picker("Independent verified drives", selection: binding(\.rules.copies)) {
                    Text("Two").tag(2)
                    Text("Three").tag(3)
                }.pickerStyle(.segmented)
                Toggle("Require picture and sound QC", isOn: binding(\.rules.requireQC))
                Toggle("Require editorial sign-off", isOn: binding(\.rules.requireEditorial))
                Text("Approvals are recorded by name in Roll call while the original card and its copies are still connected. These rules apply to new jobs. A background backup never releases a card.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: { Text("Card release") }
            Section {
                Picker("Expected frame rate", selection: binding(\.expectedFPS)) {
                    Text("Use each clip’s rate").tag(Double?.none)
                    ForEach([23.976, 24, 25, 29.97, 30, 47.952, 48, 50, 59.94, 60, 120], id: \.self) { rate in
                        Text("\(rate.formatted()) fps").tag(Optional(rate))
                    }
                }
                Text("The clip inspector flags off-speed material for review. Run a full decode to check for unreadable frames.")
                    .foregroundStyle(.secondary)
            } header: { Text("Clip QC") }
        }.formStyle(.grouped)
    }
}

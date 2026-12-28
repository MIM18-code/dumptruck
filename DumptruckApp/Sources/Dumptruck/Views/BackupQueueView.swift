import SwiftUI

struct BackupQueueView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: ShootBook
    @AppStorage(Pref.projectName) private var project = ""
    @State private var rollID: UUID?
    @State private var issue: String?
    @State private var checkedAt: Date?
    @State private var cancelling: BackupRequest?

    private var destination: BackupLocation? { book.settings(project).secondary }
    private var rolls: [DayRoll] {
        book.data.rolls.filter { $0.project == project && $0.hasCopy && $0.runID != nil }
            .sorted { $0.day > $1.day || ($0.day == $1.day && $0.label < $1.label) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Automatic backups for \(project.isEmpty ? "Untitled" : project)").typeFont(.headline)
                        Spacer()
                        if model.isDispatchPaused { Label("Queue on hold", systemImage: "pause.circle") }
                        Button("Check Connections") {
                            model.refreshVolumes()
                            model.dispatchBackupIfIdle()
                            checkedAt = Date()
                        }
                    }
                    if let checkedAt {
                        Text("Checked the connected drives at \(checkedAt.formatted(date: .omitted, time: .standard)).")
                            .typeFont(.caption).foregroundStyle(.secondary)
                    }
                    if let destination {
                        HStack {
                            Label(destination.connected ? "Connected" : "Waiting for drive",
                                  systemImage: "externaldrive")
                            Text(destination.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            Spacer()
                            Button("Change…", action: chooseTarget)
                            Button("Turn Off") { book.update(project) { $0.secondary = nil } }
                        }
                    } else {
                        Button("Choose Archive Folder…", action: chooseTarget)
                            .buttonStyle(.borderedProminent)
                    }
                    Text("Choose a separate drive or network folder. Dumptruck copies newly verified rolls there when the queue is idle and checks them against the original receipt. Queue earlier rolls below. While this is on, new offloads also recheck files already on your drives. Backups never release a card.")
                        .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                    if !book.data.backups.isEmpty {
                        Text("Changing the folder or turning off automatic backups keeps existing backups in the list.")
                            .typeFont(.caption).foregroundStyle(.secondary)
                    }
                    if let destination, !rolls.isEmpty {
                        Divider()
                        HStack {
                            Picker("Earlier roll", selection: $rollID) {
                                Text("Choose a verified roll").tag(UUID?.none)
                                ForEach(rolls) { row in
                                    Text("\(row.label), \(row.day), \(row.scope?.title ?? "Copy")").tag(Optional(row.id))
                                }
                            }.frame(maxWidth: 350)
                            Button("Queue Backup") {
                                if let roll = rolls.first(where: { $0.id == rollID }) {
                                    issue = model.queueBackup(roll, to: destination)
                                }
                            }.disabled(rollID == nil)
                        }
                    }
                    if let issue { Text(issue).foregroundStyle(Semantics.warningText) }
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading).stagePanel()
            }
            if book.data.backups.isEmpty {
                ContentUnavailableView("No backups queued", systemImage: "externaldrive",
                                       description: Text("Each backup copies from an existing verified drive, never the original camera card."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(book.data.backups) { item in
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: item.state == .done ? "checkmark.circle.fill" : "externaldrive")
                            .foregroundStyle(item.state == .done ? Semantics.successText : Color.secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                RollTape(name: item.label, size: .small)
                                Text(item.state.rawValue).typeFont(.headline)
                                Text("\(item.scope?.title ?? "Copy"), \(item.context.day)").foregroundStyle(.secondary)
                            }
                            if !item.context.project.isEmpty { Text(item.context.project) }
                            Text("From \(item.source.path)").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Text("To \(item.roll)").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            if item.state == .waiting {
                                Text(model.backupWaitReason(item)).foregroundStyle(Semantics.warningText)
                            } else if item.state == .failed || item.state == .cancelled {
                                Text(item.message).foregroundStyle(Semantics.warningText)
                            } else if let job = model.jobs.first(where: { $0.id == item.jobID && $0.isRunning }) {
                                BackupProgress(job: job)
                            }
                        }.textSelection(.enabled)
                        Spacer()
                        switch item.state {
                        case .running, .waiting:
                            Button("Cancel…") { cancelling = item }
                        case .failed:
                            Button("Cancel…") { cancelling = item }
                            Button("Retry") { model.retryBackup(item) }
                        case .cancelled:
                            Button("Retry") { model.retryBackup(item) }
                        case .done:
                            Button("Check Copy…") { book.verifyPath = item.roll; book.section = .verify }
                        }
                    }.padding(.vertical, 6)
                }
            }
        }.padding(20)
        .onAppear { model.dispatchBackupIfIdle() }
        .alert(item: $cancelling) { item in
            Alert(title: Text("Cancel the backup of \(item.label)?"),
                  message: Text("Files already copied stay on the archive drive."),
                  primaryButton: .destructive(Text("Cancel Backup")) { model.cancelBackup(item) },
                  secondaryButton: .cancel(Text("Keep Backup")))
        }
    }

    private func chooseTarget() {
        guard let path = selectProductionFolder("Choose a folder for automatic backups",
                                                prompt: "Enable Backups", create: true) else { return }
        guard let target = BackupLocation(path: path) else {
            issue = "Choose an available archive folder."
            return
        }
        issue = nil
        book.update(project) { $0.secondary = target }
    }
}

private struct BackupProgress: View {
    @ObservedObject var job: Job
    var body: some View {
        ProgressView(job.activityText, value: Double(job.bytesFinished),
                     total: Double(max(job.bytesTotal, job.bytesFinished, 1)))
    }
}

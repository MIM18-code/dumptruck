import SwiftUI

struct BackupQueueView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: ShootBook
    @AppStorage(Pref.projectName) private var project = ""
    @State private var rollID: UUID?
    @State private var issue: String?
    @State private var cancelling: BackupRequest?

    private var destination: BackupLocation? { book.settings(project).secondary }
    private var rolls: [DayRoll] {
        book.data.rolls.filter { $0.project == project && $0.hasCopy && $0.runID != nil }
            .sorted { $0.day > $1.day || ($0.day == $1.day && $0.label < $1.label) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Backup queue").font(.title2.bold())
                Spacer()
                if model.isDispatchPaused { Label("Queue paused", systemImage: "pause.circle") }
                Button("Check connections") { model.refreshVolumes(); model.dispatchBackupIfIdle() }
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Automatic backups for \(project.isEmpty ? "Untitled" : project)").font(.headline)
                    if let destination {
                        HStack {
                            Label(destination.connected ? "Connected" : "Waiting for drive",
                                  systemImage: "externaldrive")
                            Text(destination.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            Spacer()
                            Button("Change…", action: chooseTarget)
                            Button("Turn off") { book.update(project) { $0.secondary = nil } }
                        }
                    } else {
                        Button("Choose archive folder…", action: chooseTarget)
                            .buttonStyle(.borderedProminent)
                    }
                    Text("Choose a different drive or a mounted network share. New verified rolls copy when Dumptruck is open and the transfer queue is idle. Each backup checks the original receipt and ASC MHL. Backups never release a card.")
                        .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                    if !book.data.backups.isEmpty {
                        Text("Changing the folder or turning off automatic backups leaves listed requests in place.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let destination, !rolls.isEmpty {
                        Divider()
                        HStack {
                            Picker("Earlier roll", selection: $rollID) {
                                Text("Choose a verified roll").tag(UUID?.none)
                                ForEach(rolls) { row in
                                    Text("\(row.day) · \(row.label)").tag(Optional(row.id))
                                }
                            }.frame(maxWidth: 350)
                            Button("Queue backup") {
                                if let roll = rolls.first(where: { $0.id == rollID }) {
                                    issue = model.queueBackup(roll, to: destination)
                                }
                            }.disabled(rollID == nil)
                        }
                    }
                    if let issue { Text(issue).foregroundStyle(Semantics.warningText) }
                }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
            }
            if book.data.backups.isEmpty {
                ContentUnavailableView("No backups queued", systemImage: "externaldrive.badge.clock",
                                       description: Text("The first verified copy is the source for each archive transfer."))
            } else {
                List(book.data.backups) { item in
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: item.state == .done ? "checkmark.circle.fill" : "externaldrive")
                            .foregroundStyle(item.state == .done ? Semantics.successText : Color.secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(item.label) · \(item.context.day) · \(item.state.rawValue)").font(.headline)
                            if !item.context.project.isEmpty { Text(item.context.project) }
                            Text("From \(item.source.path)").foregroundStyle(.secondary)
                            Text("To \(item.roll)").foregroundStyle(.secondary)
                            if item.state == .waiting {
                                Text(waitReason(item)).foregroundStyle(Semantics.warningText)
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
                        case .failed, .cancelled:
                            Button("Retry") { model.retryBackup(item) }
                        case .done:
                            Button("Check copy…") { book.verifyPath = item.roll; book.section = .verify }
                        }
                    }.padding(.vertical, 6)
                }
            }
        }.padding(20)
        .onAppear { model.dispatchBackupIfIdle() }
        .alert(item: $cancelling) { item in
            Alert(title: Text("Cancel the backup of \(item.label)?"),
                  message: Text("Files already copied stay on the archive drive."),
                  primaryButton: .destructive(Text("Cancel backup")) { model.cancelBackup(item) },
                  secondaryButton: .cancel(Text("Keep backup")))
        }
    }

    private func chooseTarget() {
        guard let path = selectProductionFolder("Automatically archive future verified rolls to this folder",
                                                prompt: "Enable Backups", create: true) else { return }
        guard let target = BackupLocation(path: path) else {
            issue = "Choose an available archive folder."
            return
        }
        issue = nil
        book.update(project) { $0.secondary = target }
    }

    private func waitReason(_ item: BackupRequest) -> String {
        if !item.source.connected { return "Reconnect the source copy." }
        if !item.destination.connected { return "Reconnect the original archive folder." }
        return "Waiting for the transfer queue and the drives to be free."
    }
}

private struct BackupProgress: View {
    @ObservedObject var job: Job
    var body: some View {
        ProgressView(job.phase.displayName, value: Double(job.bytesFinished),
                     total: Double(max(job.bytesTotal, job.bytesFinished, 1)))
    }
}

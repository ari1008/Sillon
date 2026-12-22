import SwiftUI
import UniformTypeIdentifiers

/// Réglages > Sauvegarde : faire un fichier de sauvegarde, ou en remettre un.
struct BackupView: View {
    @State private var file: URL?
    @State private var isWorking = false
    @State private var isChoosing = false
    @State private var candidate: Candidate?
    @State private var isWaiting = BackupService.live.isRestoreWaiting
    @State private var error: String?

    private struct Candidate: Identifiable {
        let id = UUID()
        let data: Data
        let date: Date
    }

    var body: some View {
        Form {
            if isWaiting { waitingSection }
            Section {
                if let file {
                    ShareLink(item: file) {
                        Label(LocalizedStringResource("backup.save", defaultValue: "Save or Send the Backup",
                                                      comment: "Button that opens the share sheet for the backup file just made."),
                              systemImage: "square.and.arrow.up")
                    }
                } else {
                    Button { make() } label: {
                        HStack {
                            Label(LocalizedStringResource("backup.make", defaultValue: "Make a Backup",
                                                          comment: "Button that makes a backup file of the whole app."),
                                  systemImage: "externaldrive.badge.plus")
                            if isWorking { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(isWorking)
                }
            } footer: {
                Text(LocalizedStringResource("backup.footer", defaultValue: "One file with your library, positions, history, favorites, playlists, notes, statistics and settings. It holds no audio and no passwords.",
                                             comment: "Explains what a backup file contains."))
            }
            Section {
                Button { isChoosing = true } label: {
                    Label(LocalizedStringResource("backup.restore", defaultValue: "Restore a Backup…",
                                                  comment: "Button that opens the file picker to choose a backup to restore."),
                          systemImage: "arrow.counterclockwise")
                }
            } footer: {
                Text(LocalizedStringResource("backup.restore.footer", defaultValue: "What is in the app now is replaced, and kept aside so you can go back.",
                                             comment: "Explains what restoring a backup does."))
            }
            if FileManager.default.fileExists(atPath: BackupService.live.previous.path), !isWaiting {
                Section {
                    Button { read(BackupService.live.previous) } label: {
                        Label(LocalizedStringResource("backup.undo", defaultValue: "Go Back to Before the Last Restore",
                                                      comment: "Button that restores the state saved just before the last restore."),
                              systemImage: "clock.arrow.circlepath")
                    }
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
        }
        .miniPlayerScrollInset()
        .navigationTitle(Text(Self.title))
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [UTType(filenameExtension: BackupArchive.fileExtension) ?? .data, .data]) { result in
            switch result {
            case .success(let url): read(url)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .alert(Text(LocalizedStringResource("backup.confirm.title", defaultValue: "Replace Everything?",
                                            comment: "Title of the alert before a backup replaces the app's data.")),
               isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }), presenting: candidate) { candidate in
            Button(role: .destructive) { schedule(candidate.data) } label: {
                Text(LocalizedStringResource("backup.confirm.action", defaultValue: "Restore", comment: "Button that confirms restoring a backup."))
            }
            Button("Cancel", role: .cancel) {}
        } message: { candidate in
            let date = candidate.date.formatted(date: .long, time: .shortened)
            Text(LocalizedStringResource("backup.confirm.message", defaultValue: "The app will go back to how it was on \(date).",
                                         comment: "Message of the alert before restoring. The argument is the date and time of the backup."))
        }
    }

    static let title = LocalizedStringResource("backup.title", defaultValue: "Backup", comment: "Title of the screen that makes and restores backups.")

    private var waitingSection: some View {
        Section {
            Text(LocalizedStringResource("backup.waiting", defaultValue: "The backup is ready. Close Sillon and open it again to finish.",
                                         comment: "Shown after choosing a backup: it is applied at the next launch."))
            Button {
                // iOS ne permet pas de se relancer soi-même : l'utilisateur rouvre l'app.
                exit(0)
            } label: {
                Text(LocalizedStringResource("backup.quit", defaultValue: "Close Sillon", comment: "Button that quits the app so that a backup is applied at the next launch."))
            }
            Button(role: .cancel) {
                BackupService.live.cancelRestore()
                isWaiting = false
            } label: { Text("Cancel") }
        }
    }

    private func make() {
        isWorking = true
        error = nil
        Task {
            do {
                file = try await Task.detached(priority: .userInitiated) {
                    let archive = try BackupService.live.make()
                    let day = archive.date.formatted(.iso8601.year().month().day())
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Sillon \(day).\(BackupArchive.fileExtension)")
                    try archive.encoded().write(to: url, options: .atomic)
                    return url
                }.value
            } catch { self.error = error.localizedDescription }
            isWorking = false
        }
    }

    private func read(_ url: URL) {
        error = nil
        let opened = url.startAccessingSecurityScopedResource()
        defer { if opened { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            candidate = Candidate(data: data, date: try BackupArchive.decoded(data).date)
        } catch { self.error = error.localizedDescription }
    }

    private func schedule(_ data: Data) {
        do {
            _ = try BackupService.live.scheduleRestore(of: data)
            isWaiting = true
        } catch { self.error = error.localizedDescription }
    }
}

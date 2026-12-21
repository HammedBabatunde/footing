import SwiftUI
import SwiftData

/// Settings › Backup › Automatic backup.
struct AutoBackupSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable private var backup = AutoBackup.shared
    @State private var showFolderPicker = false
    @State private var message: String?
    @State private var folderHasBackup = false
    @State private var confirmRestore = false

    var body: some View {
        Form {
            Section {
                Toggle("Back up automatically", isOn: $backup.isEnabled)
                LabeledContent("Last backup", value: lastBackupText)
                Button {
                    Task { await backUpNow() }
                } label: {
                    HStack {
                        Text(backup.status == .running ? "Backing up…" : "Back up now")
                        if backup.status == .running { Spacer(); ProgressView() }
                    }
                }
                .disabled(backup.status == .running)
            } footer: {
                Text("Backs up each time you leave the app. There's only ever one backup file in each place, and it's replaced with the newest copy, so you never get duplicates.")
            }

            Section {
                Toggle("Save on this iPhone", isOn: $backup.saveOnDevice)
            } header: {
                Text("On this iPhone")
            } footer: {
                Text("Saved in Files › On My iPhone › SpendScan as \"\(AutoBackup.filename)\". This copy is deleted if the app is deleted or stops opening, so keep the iCloud Drive copy on too.")
            }

            Section {
                if let name = backup.folderName {
                    LabeledContent("Folder", value: name)
                    Button("Choose a different folder") { showFolderPicker = true }
                    if folderHasBackup {
                        Button("Restore from this backup") { confirmRestore = true }
                    }
                    Button("Stop saving to this folder", role: .destructive) {
                        backup.forgetFolder()
                        folderHasBackup = false
                    }
                } else {
                    Button("Choose iCloud Drive folder") { showFolderPicker = true }
                }
                if let error = backup.folderError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text("iCloud Drive")
            } footer: {
                Text("Pick a folder once, for example iCloud Drive › SpendScan (tap the folder icon to make a new one). Your iPhone uploads the file to iCloud when it's online; backing up itself needs no internet. This copy survives reinstalling the app: use Restore from a backup and pick \"\(AutoBackup.filename)\".")
            }
        }
        .themedList()
        .navigationTitle("Automatic backup")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { outcome in
            chooseFolder(outcome)
        }
        .confirmationDialog("Restore from the backup in \(backup.folderName ?? "this folder")?",
                            isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore") { restoreFromFolder() }
        } message: {
            Text("Receipts already in the app are kept. Only missing ones are added, so nothing is doubled up.")
        }
        .alert("Automatic backup", isPresented: messageBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
        .onAppear { folderHasBackup = backup.folderHasBackup() }
    }

    private var lastBackupText: String {
        guard let date = backup.lastBackup else { return "Never" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private var messageBinding: Binding<Bool> {
        Binding(get: { message != nil }, set: { if !$0 { message = nil } })
    }

    private func backUpNow() async {
        try? modelContext.save()
        await backup.backUp(container: modelContext.container)
        switch backup.status {
        case .done:
            message = backup.folderName == nil && !backup.saveOnDevice
                ? "Turn on Save on this iPhone or choose an iCloud Drive folder first."
                : "Backup is up to date."
        case .skippedEmpty:
            message = "There are no receipts to back up yet, so your existing backup was left as it is."
        case .failed(let reason):
            message = reason
        case .idle, .running:
            break
        }
        folderHasBackup = backup.folderHasBackup()
    }

    private func chooseFolder(_ outcome: Result<URL, Error>) {
        do {
            try backup.chooseFolder(try outcome.get())
            folderHasBackup = backup.folderHasBackup()
            let receiptCount = (try? modelContext.fetchCount(FetchDescriptor<Receipt>())) ?? 0
            if folderHasBackup && receiptCount == 0 {
                // Likely a fresh install: offer the backup that's already there instead of overwriting it.
                confirmRestore = true
            } else {
                Task { await backUpNow() }
            }
        } catch {
            message = "Couldn't use that folder. \(error.localizedDescription)"
        }
    }

    private func restoreFromFolder() {
        do {
            let result = try Backup.restore(try backup.readFolderBackup(), into: modelContext)
            message = result.added == 0
                ? "Everything in that backup is already in the app."
                : "Restored \(result.added) receipts."
        } catch {
            message = error.localizedDescription
        }
    }
}

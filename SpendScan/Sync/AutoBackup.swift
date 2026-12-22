import Foundation
import SwiftData
import CryptoKit

/// Keeps one up-to-date backup file in two places, with no buttons to press:
/// - on this iPhone, in Files › On My iPhone › SpendScan
/// - in a folder you choose once in iCloud Drive (or anywhere else in Files)
///
/// It runs when you leave the app and when you tap Back up now. Each place holds a single file,
/// "SpendScan Backup.json", which is replaced every time, so backups never pile up as duplicates.
/// If nothing changed since the last backup, nothing is written.
///
/// The iCloud copy goes through the Files app's own iCloud Drive, so the app needs no iCloud
/// capability (a free Apple developer account can't add one) and no network code of its own.
@MainActor
@Observable
final class AutoBackup {
    static let shared = AutoBackup()

    nonisolated static let filename = "SpendScan Backup.json"

    enum Status: Equatable {
        case idle
        case running
        case done
        case skippedEmpty
        case failed(String)
    }

    private enum Keys {
        static let enabled = "autoBackupEnabled"
        static let saveOnDevice = "autoBackupOnDevice"
        static let folderBookmark = "autoBackupFolderBookmark"
        static let folderName = "autoBackupFolderName"
        static let lastBackup = "autoBackupLast"
        static let deviceHash = "autoBackupDeviceHash"
        static let folderHash = "autoBackupFolderHash"
        static let folderError = "autoBackupFolderError"
    }

    private let defaults = UserDefaults.standard

    var status: Status = .idle
    private(set) var lastBackup: Date?
    private(set) var folderName: String?
    /// Why the last copy to the chosen folder failed, kept until a copy works again.
    private(set) var folderError: String?

    var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Keys.enabled) }
    }

    var saveOnDevice: Bool {
        didSet { defaults.set(saveOnDevice, forKey: Keys.saveOnDevice) }
    }

    var hasFolder: Bool { defaults.data(forKey: Keys.folderBookmark) != nil }

    private init() {
        let stored = UserDefaults.standard
        isEnabled = stored.object(forKey: Keys.enabled) as? Bool ?? true
        saveOnDevice = stored.object(forKey: Keys.saveOnDevice) as? Bool ?? true
        lastBackup = stored.object(forKey: Keys.lastBackup) as? Date
        folderName = stored.string(forKey: Keys.folderName)
        folderError = stored.string(forKey: Keys.folderError)
    }

    // MARK: - Places

    /// The app's Documents folder. Info.plist turns on file sharing, so it shows in the Files app.
    /// Deleting the app deletes this copy too, which is why the iCloud Drive copy matters.
    nonisolated static var deviceFileURL: URL {
        URL.documentsDirectory.appending(path: filename)
    }

    /// Remembers a folder picked in Files, such as iCloud Drive › SpendScan.
    func chooseFolder(_ url: URL) throws {
        let canAccess = url.startAccessingSecurityScopedResource()
        defer { if canAccess { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: Keys.folderBookmark)
        defaults.set(url.lastPathComponent, forKey: Keys.folderName)
        // A new folder needs its own first copy, even if nothing in the app changed.
        defaults.removeObject(forKey: Keys.folderHash)
        folderName = url.lastPathComponent
        setFolderError(nil)
    }

    func forgetFolder() {
        defaults.removeObject(forKey: Keys.folderBookmark)
        defaults.removeObject(forKey: Keys.folderName)
        defaults.removeObject(forKey: Keys.folderHash)
        folderName = nil
        setFolderError(nil)
    }

    /// The chosen folder, or nil if none was chosen or it can't be found any more.
    private func resolveFolder() -> URL? {
        guard let bookmark = defaults.data(forKey: Keys.folderBookmark) else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                                 bookmarkDataIsStale: &isStale) else { return nil }
        if isStale {
            // The folder moved or was renamed: save a fresh bookmark so it keeps working.
            let canAccess = url.startAccessingSecurityScopedResource()
            defer { if canAccess { url.stopAccessingSecurityScopedResource() } }
            if let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                defaults.set(fresh, forKey: Keys.folderBookmark)
            }
        }
        return url
    }

    // MARK: - Backing up

    /// Called when you leave the app. Does nothing if automatic backup is off.
    func backUpIfEnabled(container: ModelContainer) async {
        guard isEnabled else { return }
        await backUp(container: container)
    }

    /// Writes the backup to every place that's turned on, skipping places that already hold
    /// exactly this data.
    func backUp(container: ModelContainer) async {
        guard status != .running else { return }
        status = .running

        let snapshot: Snapshot
        do {
            snapshot = try await Task.detached(priority: .utility) {
                try Snapshot.make(container: container)
            }.value
        } catch {
            status = .failed("Couldn't read your receipts. \(error.localizedDescription)")
            return
        }

        // Never replace a good backup with an empty one, for example straight after reinstalling
        // the app and choosing the same iCloud folder, before restoring from it.
        guard snapshot.receiptCount > 0 else {
            status = .skippedEmpty
            return
        }

        var anyFailure: String?
        var wroteSomething = false

        if saveOnDevice, defaults.string(forKey: Keys.deviceHash) != snapshot.hash {
            let target = Self.deviceFileURL
            let data = snapshot.data
            do {
                try await Task.detached(priority: .utility) {
                    try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }.value
                defaults.set(snapshot.hash, forKey: Keys.deviceHash)
                wroteSomething = true
            } catch {
                anyFailure = "Couldn't save the copy on this iPhone. \(error.localizedDescription)"
            }
        }

        if let folder = resolveFolder() {
            if defaults.string(forKey: Keys.folderHash) != snapshot.hash {
                let data = snapshot.data
                do {
                    try await Task.detached(priority: .utility) {
                        try Self.coordinatedWrite(data, into: folder)
                    }.value
                    defaults.set(snapshot.hash, forKey: Keys.folderHash)
                    setFolderError(nil)
                    wroteSomething = true
                } catch {
                    let message = "Couldn't save to \(folderName ?? "your folder"). \(error.localizedDescription)"
                    setFolderError(message)
                    anyFailure = anyFailure ?? message
                }
            }
        } else if hasFolder {
            let message = "Can't find \(folderName ?? "your backup folder") any more. Choose it again."
            setFolderError(message)
            anyFailure = anyFailure ?? message
        }

        if wroteSomething || lastBackup == nil {
            lastBackup = Date()
            defaults.set(lastBackup, forKey: Keys.lastBackup)
        }
        status = anyFailure.map(Status.failed) ?? .done
    }

    /// Replaces the file in a Files folder the way iCloud Drive expects: through a file coordinator,
    /// in one atomic step, so iCloud uploads the new version instead of making "Backup 2".
    nonisolated private static func coordinatedWrite(_ data: Data, into folder: URL) throws {
        let canAccess = folder.startAccessingSecurityScopedResource()
        defer { if canAccess { folder.stopAccessingSecurityScopedResource() } }
        let target = folder.appending(path: filename)
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordinationError) { url in
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let error = coordinationError ?? writeError { throw error }
    }

    // MARK: - Restoring

    /// Whether the chosen folder already holds a backup, for example after reinstalling the app.
    func folderHasBackup() -> Bool {
        guard let folder = resolveFolder() else { return false }
        let canAccess = folder.startAccessingSecurityScopedResource()
        defer { if canAccess { folder.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: folder.appending(path: Self.filename).path(percentEncoded: false))
    }

    /// Reads the backup in the chosen folder. iCloud Drive downloads it first if it's only in the cloud.
    func readFolderBackup() throws -> Data {
        guard let folder = resolveFolder() else { throw CocoaError(.fileNoSuchFile) }
        let canAccess = folder.startAccessingSecurityScopedResource()
        defer { if canAccess { folder.stopAccessingSecurityScopedResource() } }
        let target = folder.appending(path: Self.filename)
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileNoSuchFile))
        NSFileCoordinator().coordinate(readingItemAt: target, options: [], error: &coordinationError) { url in
            result = Result { try Data(contentsOf: url) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    private func setFolderError(_ message: String?) {
        folderError = message
        defaults.set(message, forKey: Keys.folderError)
    }
}

/// The backup file plus a fingerprint of what's in it. The fingerprint leaves out the time the
/// backup was made, so an unchanged app gives the same fingerprint and nothing is rewritten.
private struct Snapshot: Sendable {
    var data: Data
    var hash: String
    var receiptCount: Int

    static func make(container: ModelContainer) throws -> Snapshot {
        let context = ModelContext(container)
        var file = try Backup.makeFile(context: context)
        let createdAt = file.createdAt
        file.createdAt = Date(timeIntervalSince1970: 0)
        let fingerprintData = try Backup.encode(file)
        let hash = SHA256.hash(data: fingerprintData).map { String(format: "%02x", $0) }.joined()
        file.createdAt = createdAt
        return Snapshot(data: try Backup.encode(file), hash: hash, receiptCount: file.receipts.count)
    }
}

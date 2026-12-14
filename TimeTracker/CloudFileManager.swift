import Foundation
import CryptoKit
import SwiftUI

nonisolated final class CloudFileManager: @unchecked Sendable {
    static let shared = CloudFileManager()
    private init() {}

    private let appFolderName = "李知本时间管理"
    private let tombstoneDirName = ".tombstones"
    private let tombstoneSuffix = ".dead"
    private let recordsWriteQueue = DispatchQueue(label: "TimeTracker.records.cloudWrite")
    private var lastTargetRetry = Date.distantPast
    private let targetsQueue = DispatchQueue(label: "TimeTracker.targets.write")
    private var monthlyArchive: MonthlyRecordArchive?
    private var committedBase: (generation: UUID, digest: String)?
    private var latestAttemptedRecordsRevision = 0
    private var pendingRecordsURL: URL { getBackupsDir().appendingPathComponent("PendingCurrentTimeRecords.json") }

    struct PendingRecordsSnapshot: Codable {
        let data: Data
        let expectedCloudHash: String?
        var editedAt: Date? = nil
        var loadedMonths: [String]? = nil
        var replaceAll: Bool? = nil
    }

    var pendingRecordsSnapshot: PendingRecordsSnapshot? {
        guard let data = try? Data(contentsOf: pendingRecordsURL) else { return nil }
        guard var snapshot = try? JSONDecoder().decode(PendingRecordsSnapshot.self, from: data) else { return nil }
        if snapshot.editedAt == nil {
            snapshot.editedAt = (try? pendingRecordsURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        return snapshot
    }
    var hasPendingRecordsFile: Bool { FileManager.default.fileExists(atPath: pendingRecordsURL.path) }

    func discardPendingRecords() throws {
        try recordsWriteQueue.sync {
            guard hasPendingRecordsFile else { throw CocoaError(.fileReadNoSuchFile) }
            let copy = getBackupsDir().appendingPathComponent("discarded-\(UUID()).json")
            try FileManager.default.copyItem(at: pendingRecordsURL, to: copy)
            try FileManager.default.removeItem(at: pendingRecordsURL)
        }
    }

    private let legacyStateFileName = "currentRecordState_v20.json"

    // 【启动优化】：url(forUbiquityContainerIdentifier:) 每次调用都要和 iCloud 守护进程同步握手，
    // 首次调用（尤其是刚重新签名编译后）可能阻塞数秒。缓存解析结果，避免 getCloudDir 高频重复握手。
    private let iCloudRootLock = NSLock()
    private var cachedICloudRoot: URL?

    private var iCloudRoot: URL? {
        iCloudRootLock.lock()
        if let cached = cachedICloudRoot {
            iCloudRootLock.unlock()
            return cached
        }
        iCloudRootLock.unlock()

        guard let root = FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.com.Han.TimeTracker")?.appendingPathComponent("Documents") else {
            return nil
        }

        iCloudRootLock.lock()
        cachedICloudRoot = root
        iCloudRootLock.unlock()
        return root
    }

    private func retireMirror(_ oldName: String, as newName: String) throws {
        let source = getLocalMirrorDir(.records).appendingPathComponent(oldName)
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let data = try Data(contentsOf: source)
        let folder = getBackupsDir().appendingPathComponent("RecordMigration", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let label = URL(fileURLWithPath: newName).deletingPathExtension().lastPathComponent
        try data.write(to: folder.appendingPathComponent("mirror-\(label)-\(Self.hash(data)).json"), options: .atomic)
        try FileManager.default.removeItem(at: source)
    }

    func loadWeeklyTargets() throws -> Data? {
        try targetsQueue.sync {
            guard iCloudRoot != nil else { throw NSError(domain: "YearlyTargets", code: 1, userInfo: [NSLocalizedDescriptionKey: "iCloud 容器不可用"]) }
            let data = try YearlyTargetArchive(root: getCloudDir(.records), backupRoot: getBackupsDir()).load()
            if data != nil {
                try retireMirror("weekly_targets_v20.json", as: "weekly_targets.json")
                try retireMirror("weekly_targets.json", as: "weekly_targets.json")
            }
            return data
        }
    }

    func saveWeeklyTargets(_ data: Data) {
        let editedAt = Date()
        targetsQueue.async {
            do {
                try YearlyTargetArchive.persistPending(data, editedAt: editedAt, backupRoot: self.getBackupsDir())
                guard self.iCloudRoot != nil else { throw NSError(domain: "YearlyTargets", code: 1, userInfo: [NSLocalizedDescriptionKey: "iCloud 容器不可用，周目标已保留待重试"]) }
                _ = try YearlyTargetArchive(root: self.getCloudDir(.records), backupRoot: self.getBackupsDir()).load()
            }
            catch { DebugLogCenter.appendCloud("周目标保存失败：\(error.localizedDescription)") }
        }
    }

    func retryPendingTargets() {
        targetsQueue.async {
            guard Date().timeIntervalSince(self.lastTargetRetry) >= 3 else { return }
            self.lastTargetRetry = Date()
            guard self.iCloudRoot != nil else { return }
            let store = YearlyTargetArchive(root: self.getCloudDir(.records), backupRoot: self.getBackupsDir())
            guard FileManager.default.fileExists(atPath: store.pendingURL.path) else { return }
            do {
                _ = try store.load()
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .CloudFileDidChange, object: nil, userInfo: ["path": "记录/weekly_targets/"])
                }
            } catch { DebugLogCenter.appendCloud("周目标等待自动重试：\(error.localizedDescription)") }
        }
    }

    private func archive() throws -> MonthlyRecordArchive {
        if let monthlyArchive { return monthlyArchive }
        guard iCloudRoot != nil else { throw NSError(domain: "MonthlyRecords", code: 2, userInfo: [NSLocalizedDescriptionKey: "iCloud 容器不可用"] ) }
        let archive = MonthlyRecordArchive(root: getCloudDir(.records), backupRoot: getBackupsDir())
        monthlyArchive = archive
        return archive
    }

    func createArchiveIfMissing() throws {
        try recordsWriteQueue.sync {
            let store = try archive()
            let mirror = getLocalMirrorDir(.records)
            let names = ["timeRecords.json", "timeRecords_v20.json", "activeRecords.json"]
            guard !hasPendingRecordsFile, !names.contains(where: {
                FileManager.default.fileExists(atPath: mirror.appendingPathComponent($0).path)
            }) else { throw LatestCloudFile.conflict }
            try store.createIfMissing()
        }
    }

    func loadMonthlyRecords(months: Set<String>?) throws -> MonthlyRecordArchive.Loaded {
        try recordsWriteQueue.sync {
            let loaded = try archive().load(months: months)
            let folder = getBackupsDir().appendingPathComponent("RecordMigration", isDirectory: true)
            for name in ["timeRecords_v20.json", "timeRecords.json"] {
                let old = getLocalMirrorDir(.records).appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: old.path) {
                    let data = try Data(contentsOf: old)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: folder.appendingPathComponent("local-original-\(Self.hash(data)).json"), options: .atomic)
                    try FileManager.default.removeItem(at: old)
                }
            }
            return loaded
        }
    }

    var iCloudRecordsURL: URL? { iCloudRoot?.appendingPathComponent("记录/current.json") }

    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func saveRecordsSafely(data: Data, expectedHash: String?, generation: UUID, revision: Int, editedAt: Date, loadedMonths: Set<String>, replaceAll: Bool) -> Result<String?, Error> {
        recordsWriteQueue.sync {
            do {
                if revision < latestAttemptedRecordsRevision { return .success(nil) }
                latestAttemptedRecordsRevision = revision
                let baselineHash = committedBase?.generation == generation ? committedBase?.digest : expectedHash
                let snapshot = PendingRecordsSnapshot(data: data, expectedCloudHash: baselineHash, editedAt: editedAt, loadedMonths: loadedMonths.sorted(), replaceAll: replaceAll)
                try JSONEncoder().encode(snapshot).write(to: pendingRecordsURL, options: .atomic)
                let localURL = getLocalMirrorDir(.records).appendingPathComponent("activeRecords.json")
                try data.write(to: localURL, options: .atomic)
                DispatchQueue.main.async { CloudSyncManager.shared.noteLocalRecordsSave() }
                guard let cloudURL = iCloudRecordsURL else {
                    throw NSError(domain: "TimeTrackerSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "iCloud 容器不可用"])
                }
                let folder = cloudURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let records = try JSONDecoder().decode([TimeRecord].self, from: data)
                guard let baselineHash else { throw LatestCloudFile.conflict }
                let store = try archive()
                guard try store.save(records, loadedMonths: loadedMonths, editedAt: editedAt, replaceAll: replaceAll,
                                     baseline: .digest(baselineHash)), let digest = store.committedDigest else {
                    throw LatestCloudFile.conflict
                }
                committedBase = (generation, digest)
                try? FileManager.default.removeItem(at: pendingRecordsURL)
                return .success(digest)
            } catch { return .failure(error) }
        }
    }

    private var localRoot: URL {
        let urls = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let dir = urls[0].appendingPathComponent(appFolderName)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    enum SubFolder: String {
        case records = "记录", settings = "设置"
    }

    func cleanLegacyStateFile() {
        let cloudLegacy = getCloudDir(.records).appendingPathComponent(legacyStateFileName)
        let localLegacy = getLocalMirrorDir(.records).appendingPathComponent(legacyStateFileName)
        try? FileManager.default.removeItem(at: cloudLegacy); try? FileManager.default.removeItem(at: localLegacy)
    }

    func getSanitizedFileName(_ rawName: String) -> String {
        let invalidCharacters = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return rawName.components(separatedBy: invalidCharacters).joined(separator: "_")
    }

    func getCloudDir(_ folder: SubFolder) -> URL {
        let root = iCloudRoot ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(appFolderName)
        let dir = root.appendingPathComponent(folder.rawValue)
        if !FileManager.default.fileExists(atPath: dir.path) { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }

    func getLocalMirrorDir(_ folder: SubFolder) -> URL {
        let dir = localRoot.appendingPathComponent(folder.rawValue)
        if !FileManager.default.fileExists(atPath: dir.path) { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }

    private func getTombstoneDir() -> URL {
        let root = iCloudRoot ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(appFolderName)
        let dir = root.appendingPathComponent(tombstoneDirName)
        if !FileManager.default.fileExists(atPath: dir.path) { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }

    private func getTombstoneURL(folder: SubFolder, fileName: String) -> URL {
        let safeName = fileName.replacingOccurrences(of: "/", with: "_")
        let mappedName = "\(folder.rawValue)_\(safeName)\(tombstoneSuffix)"
        return getTombstoneDir().appendingPathComponent(mappedName)
    }

    private func migrateLegacyName(folder: SubFolder, fileName: String) throws {
        let names = ["efficiency_data.json": "efficiency_data_final_v20.json", "efficiency_settings.json": "efficiency_settings_v20.json"]
        guard let oldName = names[fileName] else { return }
        let destination = getCloudDir(folder).appendingPathComponent(fileName)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            try retireMirror(oldName, as: fileName)
            return
        }
        let source = getCloudDir(folder).appendingPathComponent(oldName)
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let old = try LatestCloudFile.read(source)
        let backup = getBackupsDir().appendingPathComponent("RecordMigration", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        try old.data.write(to: backup.appendingPathComponent("\(fileName)-\(Self.hash(old.data)).backup"), options: .atomic)
        _ = try LatestCloudFile.write(old.data, to: destination, editedAt: old.modifiedAt)
        try FileManager.default.removeItem(at: source)
        try retireMirror(oldName, as: fileName)
    }

    func smartLoad(folder: SubFolder, fileName: String) -> Data? {
        do { try migrateLegacyName(folder: folder, fileName: fileName) }
        catch { DebugLogCenter.appendCloud("文件改名等待重试：\(error.localizedDescription)"); return nil }
        let diagnosticEvent = "CloudFileManager.smartLoad \(folder.rawValue)/\(fileName)"
        let diagnosticStart = StartupDiagnostics.shared.begin(diagnosticEvent)
        defer { StartupDiagnostics.shared.end(diagnosticEvent, since: diagnosticStart) }
        let localURL = getLocalMirrorDir(folder).appendingPathComponent(fileName)
        let cloudURL = getCloudDir(folder).appendingPathComponent(fileName)
        let tombstoneURL = getTombstoneURL(folder: folder, fileName: fileName)
        if FileManager.default.fileExists(atPath: tombstoneURL.path) {
            if FileManager.default.fileExists(atPath: localURL.path) { try? FileManager.default.removeItem(at: localURL) }
            return nil
        }
        let cloudExists = FileManager.default.fileExists(atPath: cloudURL.path)
        if cloudExists {
            try? FileManager.default.startDownloadingUbiquitousItem(at: cloudURL)
            if let data = coordinatedRead(from: cloudURL) {
                try? data.write(to: localURL, options: .atomic)
                return data
            } else { return nil }
        }
        if FileManager.default.fileExists(atPath: localURL.path) { return try? Data(contentsOf: localURL) }
        return nil
    }

    func saveDual(data: Data, folder: SubFolder, fileName: String) {
        let cloudURL = getCloudDir(folder).appendingPathComponent(fileName)
        let localURL = getLocalMirrorDir(folder).appendingPathComponent(fileName)
        let tombstoneURL = getTombstoneURL(folder: folder, fileName: fileName)

        let editedAt = Date()
        // Preserve the originating save time when background I/O is delayed.
        Task.detached(priority: .background) {
            let fm = FileManager.default
            if fm.fileExists(atPath: tombstoneURL.path) {
                await self.coordinatedDelete(at: tombstoneURL)
            }
            try? data.write(to: localURL, options: .atomic)
            do {
                let winner = try LatestCloudFile.write(data, to: cloudURL, editedAt: editedAt)
                try winner.data.write(to: localURL, options: .atomic)
            } catch { DebugLogCenter.appendCloud("最新版本保存暂缓：\(fileName)：\(error.localizedDescription)") }
        }
    }

    private func coordinatedRead(from url: URL) -> Data? {
        do { return try LatestCloudFile.read(url).data }
        catch { DebugLogCenter.appendCloud("最新版本读取暂缓：\(url.lastPathComponent)：\(error.localizedDescription)"); return nil }
    }

    // 【核心修复】：标记为 nonisolated 并使用 async 以支持后台 Task 物理写入
    nonisolated private func coordinatedDelete(at url: URL) async {
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forDeleting, error: nil) { try? FileManager.default.removeItem(at: $0) }
    }

    func saveDualAsync(data: Data, folder: SubFolder, fileName: String) async { saveDual(data: data, folder: folder, fileName: fileName) }
    func smartLoadAsync(folder: SubFolder, fileName: String) async -> Data? { return smartLoad(folder: folder, fileName: fileName) }
    func getBackupsDir() -> URL { let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LocalBackups")
        if !FileManager.default.fileExists(atPath: dir.path) { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }

}

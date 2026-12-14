"""Run the production save queue against isolated cloud, backup and mirror folders."""
from pathlib import Path
import os
import subprocess
import tempfile

source = Path(__file__).resolve().parents[1] / "TimeTracker"
manager = (source / "CloudFileManager.swift").read_text()
start = manager.index("    private var iCloudRoot: URL?")
end = manager.index("    private func retireMirror", start)
manager = manager[:start] + """
    private var iCloudRoot: URL? { sandbox.appendingPathComponent("cloud") }
""" + manager[end:]
manager = manager.replace("private init() {}", "init() {}")
manager = manager.replace("FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)", "[sandbox]")
assert "FileManager.default.url(forUbiquityContainerIdentifier:" not in manager and ".applicationSupportDirectory" not in manager

fixture = """
let sandbox = URL(fileURLWithPath: CommandLine.arguments[1])
extension Notification.Name { static let CloudFileDidChange = Notification.Name("test") }
struct CloudSyncManager {
    static let shared = Self()
    func noteLocalRecordsSave() {}
}
@main struct Check {
    static func main() throws {
        let writer = CloudFileManager()
        try writer.createArchiveIfMissing()
        let initial = try writer.loadMonthlyRecords(months: nil)
        let original = CloudFileManagerHash(initial.headData)
        let session = UUID()
        let now = Date()
        let start = now.addingTimeInterval(-3600)
        let months = Set([MonthlyRecordArchive.month(start)])
        func write(_ manager: CloudFileManager, _ name: String, _ revision: Int,
                   _ base: String, _ generation: UUID) throws -> String? {
            let row = TimeRecord(category: name, startTime: start, endTime: .distantFuture)
            return try manager.saveRecordsSafely(data: JSONEncoder().encode([row]), expectedHash: base,
                generation: generation, revision: revision, editedAt: now.addingTimeInterval(Double(revision)),
                loadedMonths: months, replaceAll: false).get()
        }
        _ = try write(writer, "A", 1, original, session)
        let second = try write(writer, "B", 2, original, session)!
        let obsolete = try write(writer, "obsolete", 1, original, session)
        precondition(obsolete == nil && !writer.hasPendingRecordsFile)
        let remote = CloudFileManager()
        _ = try write(remote, "remote", 3, second, UUID())
        do {
            _ = try write(writer, "local", 4, original, session)
            fatalError("Replaced competing device")
        } catch { precondition((error as NSError).code == 409) }
        let restart = CloudFileManager()
        let pending = restart.pendingRecordsSnapshot!
        let rows = try JSONDecoder().decode([TimeRecord].self, from: pending.data)
        precondition(rows.first?.category == "local" && pending.expectedCloudHash == second)
        do {
            _ = try write(restart, "local", 5, pending.expectedCloudHash!, UUID())
            fatalError("Retry silently advanced baseline")
        } catch { precondition((error as NSError).code == 409) }
        let loaded = try restart.loadMonthlyRecords(months: nil)
        precondition(loaded.records.first?.category == "remote" && restart.hasPendingRecordsFile)
        try restart.discardPendingRecords()
        let backups = try FileManager.default.contentsOfDirectory(atPath: restart.getBackupsDir().path)
        precondition(!restart.hasPendingRecordsFile && backups.contains { $0.hasPrefix("discarded-") })
        print("PASS: chained local writes, obsolete revision, competing save, pending restart, retry, discard backup")
    }
}
"""
with tempfile.TemporaryDirectory(prefix="cloud-transaction-") as folder:
    test = Path(folder) / "Fixture.swift"
    test.write_text(manager + fixture)
    binary = Path(folder) / "verify"
    files = ["TimeRecord", "RecordIntegrity", "RecordTimeDiagnostics", "LatestCloudFile",
             "MonthlyRecordArchive", "YearlyTargetArchive", "DebugLogCenter"]
    subprocess.run(["swiftc", *[source / (name + ".swift") for name in files], test, "-o", binary], check=True)
    subprocess.run([binary, folder], check=True, env={**os.environ, "TIME_TRACKER_DIAGNOSTICS_DIR": folder})

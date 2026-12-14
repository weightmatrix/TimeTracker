import Foundation

nonisolated enum DebugLogCenter {
    private static let queue = DispatchQueue(label: "TimeTracker.cloud.log", qos: .utility)
    static func appendCloud(_ message: String) {
        queue.async {
            let root = CloudFileManager.shared.getBackupsDir().deletingLastPathComponent()
            let url = root.appendingPathComponent("日志.md")
            let entry = Data("[日志] \(Date().ISO8601Format()) \(message.prefix(2048))\n".utf8)
            do {
                var data = Data()
                if FileManager.default.fileExists(atPath: url.path) {
                    let file = try FileHandle(forReadingFrom: url)
                    defer { try? file.close() }
                    let size = try file.seekToEnd()
                    let trim = size + UInt64(entry.count) > 65536
                    try file.seek(toOffset: trim ? size - UInt64(32768 - entry.count) : 0)
                    data = try file.readToEnd() ?? Data()
                    if trim, let newline = data.firstIndex(of: 10) { data.removeSubrange(...newline) }
                }
                data.append(entry)
                try data.write(to: url, options: .atomic)
            } catch { NSLog("Cloud log: %@", error.localizedDescription) }
        }
    }
}

/// Writes startup timing on a background queue so a blocked main thread cannot hide the last event.
nonisolated final class StartupDiagnostics: @unchecked Sendable {
    static let shared = StartupDiagnostics()

    private let startedAt = ProcessInfo.processInfo.systemUptime
    private let queue = DispatchQueue(label: "Han.TimeTracker.startup-diagnostics", qos: .utility)
    private var logHandle: FileHandle?
    private var heartbeat: DispatchSourceTimer?
    private var lastMainResponse = ProcessInfo.processInfo.systemUptime
    private var reportedMainStall = false

    private init() {}

    @discardableResult
    func begin(_ event: String) -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        mark("BEGIN \(event)", at: now)
        return now
    }

    func end(_ event: String, since start: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        mark(String(format: "END %@ duration=%.3fs", event, now - start), at: now)
    }

    func mark(_ event: String) {
        mark(event, at: ProcessInfo.processInfo.systemUptime)
    }

    private func mark(_ event: String, at now: TimeInterval) {
        guard now - startedAt < 600 else { return }
        queue.async { [self] in
            if logHandle == nil { openLog() }
            let line = String(format: "+%.3fs %@\n", now - startedAt, event)
            logHandle?.write(Data(line.utf8))
        }
    }

    func watchMainThread() {
        queue.async { [self] in
            guard heartbeat == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [self] in
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastMainResponse > 5, !reportedMainStall {
                    reportedMainStall = true
                    mark(String(format: "MAIN_THREAD_STALL over %.1fs", now - lastMainResponse), at: now)
                }
                DispatchQueue.main.async { [self] in
                    let recoveredAt = ProcessInfo.processInfo.systemUptime
                    queue.async { [self] in
                        if reportedMainStall { mark("MAIN_THREAD_RECOVERED", at: recoveredAt) }
                        lastMainResponse = recoveredAt
                        reportedMainStall = false
                    }
                }
                if now - startedAt >= 600 {
                    timer.cancel()
                    heartbeat = nil
                }
            }
            heartbeat = timer
            timer.resume()
        }
    }

    private func openLog() {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = root.appendingPathComponent("李知本时间管理/Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("startup-\(ProcessInfo.processInfo.processIdentifier).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        logHandle = try? FileHandle(forWritingTo: url)
        print("[StartupDiagnostics] \(url.path)")
    }
}

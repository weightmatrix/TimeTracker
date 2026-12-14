"""Exercise production clock transitions without notifications or user data."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1] / "TimeTracker"
pomo = (root / "Pomodoro.swift").read_text()
store = (root / "TimeStore.swift").read_text()
mail = (root / "TimerActionMailbox.swift").read_text()
mail = mail[:mail.index("    static var directory")] + """
    static var directory: URL? { URL(fileURLWithPath: CommandLine.arguments[1]) }
""" + mail[mail.index("    static func enqueue"):]
assert "containerURL(" not in mail
actions = store[store.index("    @objc func checkForExternalUpdates"):store.index("    func syncToAppGroup")]
code = mail + """
let appGroupIdentifier = UUID().uuidString
struct SoundManager {
    static func playSplit() {}
    static func play(_ id: Int) {}
}
struct Configuration {
    let enableSplitSound = true, enableFocusEndSound = false, enableBreakEndSound = false
    let focusEndSoundID = 1, breakEndSoundID = 2
}
final class Store {
    var end: Date?
    func addRecord(category: String, startTime: Date, endTime: Date) { end = endTime }
    var isSyncingFromCloud = false, isInitialLoading = false, isUndoGrouping = false
    var hasSuccessfullyLoaded = true, createdHere = false, hasUnsyncedRecords = false
    var externalCommandEditAt: Date?, latestRecordEditAt = Date.distantPast
    var mailboxRetryAfter = Date.distantPast
    var currentRecord: TimeRecord?, records = [TimeRecord]()
    var pendingCommandAcknowledgements = Set<URL>()
    var savingRevision: Int?
    var accept = false
    func start(category: String, subCategory: String?, at: Date) -> Bool {
        precondition(category == "工作" && subCategory == "物理")
        if accept { savingRevision = 1 }
        return accept
    }
""" + actions + """
}
final class Clock {
    enum Phase { case focus, idle, paused, breakTime }
    var state = Phase.focus, remainingSeconds = 10, totalDuration = 60, currentCycle = 1
    var targetEndTime: Date?, segmentStartTime: Date?, timer: Timer?
    var timeStore: Store? = Store()
    let focusDuration = 1, shortBreak = 1, longBreak = 2, splitDuration = 0, cyclesBeforeLong = 0
    let autoStart = false, config = Configuration()
    var notification: TimeInterval?
    func scheduleNotification(seconds: TimeInterval, title: String, body: String) { notification = seconds }
    func cancelPendingNotifications() { notification = nil }
""" + pomo[pomo.index("    func togglePause"):pomo.index("    // MARK: - 系统通知核心逻辑")] + """
    func check() {
        togglePause()
        togglePause()
        precondition(notification == 10)
        checkSplitSound()
        let target = Date().addingTimeInterval(-0.1)
        targetEndTime = target
        segmentStartTime = target.addingTimeInterval(-60)
        tick()
        precondition(state == .breakTime && timeStore?.end == target)
        stopTimer()
    }
}
@main struct Verify {
    static func main() throws {
        let clock = Clock()
        clock.check()
        let store = Store()
        try TimerActionMailbox.enqueue(category: "工作", at: Date(), subCategory: "物理")
        store.checkForExternalUpdates()
        precondition(store.pendingCommandAcknowledgements.isEmpty && TimerActionMailbox.pending().count == 1)
        store.accept = true
        store.checkForExternalUpdates()
        precondition(store.pendingCommandAcknowledgements.count == 1 && TimerActionMailbox.pending().count == 1)
        print("PASS: resume reminder, deadline clipping, zero settings, failed command retained, accepted command waits for save")
    }
}
"""
with tempfile.TemporaryDirectory(prefix="timer-behavior-") as folder:
    fixture = Path(folder) / "Fixture.swift"
    fixture.write_text(code)
    binary = Path(folder) / "test"
    subprocess.run(["swiftc", fixture, root/"TimeRecord.swift", root/"RecordIntegrity.swift",
                    root/"RecordTimeDiagnostics.swift", "-o", binary], check=True)
    subprocess.run([binary, folder], check=True, env={**os.environ, "TIME_TRACKER_DIAGNOSTICS_DIR": folder})

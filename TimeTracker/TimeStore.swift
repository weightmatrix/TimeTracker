import SwiftUI
import Combine
import WidgetKit
#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif

// MARK: - 计时状态

class TimeStore: ObservableObject {
    @Published var records: [TimeRecord] = []

    let lock = NSRecursiveLock()
    weak var efficiencyStore: EfficiencyStore?
    var scoreTimer: Timer?
    private var pendingCommandAcknowledgements: Set<URL> = []
    private var externalActionTimer: Timer?
    private var externalActionObserver: NSObjectProtocol?
    private var liveActivityUpdateTask: Task<Void, Never>?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private var activityTokenTasks: [String: Task<Void, Never>] = [:]
    #endif
    private var lastPushRelayRetry = Date.distantPast

    struct UndoSnapshot { let records: [TimeRecord] }
    var undoStack: [UndoSnapshot] = []
    var redoStack: [UndoSnapshot] = []
    var isUndoGrouping = false
    private var recordMutationFailure: String?

    var isSyncingFromCloud = false
    var isInitialLoading = true
    private var hasSuccessfullyLoaded = false

    var lastSuccessfulCloudLoadDate = Date.distantPast
    let recordsFileName = "current.json"
    @Published var recordEditErrorMessage = ""
    private var requestedMonths = MonthlyRecordArchive.homeMonths()
    private var loadedMonths: Set<String> = []
    private var allowEmptyUndo = false
    private var replaceAllOnNextSave = false
    let sharedKey = "sharedCurrentState"

    var reloadWorkItem: DispatchWorkItem?
    var pendingReload = false
    private var isLoadInProgress = false
    private var recordsRevision = 0
    private var latestRecordEditAt = Date.distantPast
    private var externalCommandEditAt: Date?
    private var conflictPaused = false
    private var pendingRetryInProgress = false
    private var lastPendingRetry = Date.distantPast
    private var lastCloudPulse = Date.distantPast
    private var cloudPulseInProgress = false
    private var scanningMailbox = false
    private var mailboxRetryAfter = Date.distantPast
    @Published private(set) var canCreateArchive = false
    private var createdHere = false
    private var reportedLoadFailure = false
    private var generation = UUID()
    private var savingRevision: Int?
    private var loadedCloudHash: String?
    @Published private(set) var hasUnsyncedRecords = false
    var loadRetryCount = 0
    let maxLoadRetries = 3

    var currentRecord: TimeRecord? { records.last(where: { $0.isOngoing && $0.startTime <= Date() }) }

    init() {
        StartupDiagnostics.shared.mark("TimeStore.init")
        load()
        scoreTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.efficiencyStore?.refreshCache(with: self.records, forceYesterday: false)
        }
        Task { @MainActor [weak self] in
            TimerActionMailbox.consumer = { [weak self] in
                guard let self else { return false }
                for _ in 0..<80 {
                    if !self.isInitialLoading && !self.isSyncingFromCloud && self.hasSuccessfullyLoaded {
                        self.checkForExternalUpdates()
                        await self.liveActivityUpdateTask?.value
                        return true
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                return false
            }
        }
        externalActionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.pollMailbox()
            self?.retryLatestRecordsIfNeeded(automatic: true)
            self?.pollLatestCloudRecords()
            CloudFileManager.shared.retryPendingTargets()
            if let self, Date().timeIntervalSince(self.lastPushRelayRetry) >= 15 {
                self.lastPushRelayRetry = Date()
                Task { await PushRelayClient.shared.flush(); await PushRelayClient.shared.sendPendingActivityToken() }
            }
        }
        externalActionObserver = NotificationCenter.default.addObserver(forName: TimerActionMailbox.changed, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { self?.checkForExternalUpdates() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(handleCloudFileChange), name: .CloudFileDidChange, object: nil)
        #if os(iOS)
        NotificationCenter.default.addObserver(self, selector: #selector(checkForExternalUpdates), name: UIApplication.willEnterForegroundNotification, object: nil)
        #endif
    }
}

// MARK: - TimeStore Part 2 - v178 - 物理异步保存逻辑，消除主线程 I/O 阻塞

extension TimeStore {

    @objc func handleCloudFileChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let path = userInfo["path"] as? String,
              (path == "记录/\(recordsFileName)" || path.hasPrefix("记录/records/") || path == "记录/timeRecords_v20.json" || path == "记录/timeRecords.json") else { return }

        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.handleCloudFileChange(notification) }
            return
        }

        pendingReload = true
        reloadWorkItem?.cancel()

        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.pendingReload {
                self.pendingReload = false
                print("[TimeStore] 🕒 检测到云端变更，触发异步加载...")
                self.loadRetryCount = 0
                self.load()
            }
        }
        reloadWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    func load() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.load() }
            return
        }
        if isLoadInProgress || savingRevision != nil || (hasUnsyncedRecords && hasSuccessfullyLoaded) {
            pendingReload = true
            return
        }
        isLoadInProgress = true
        let diagnosticStart = StartupDiagnostics.shared.begin("TimeStore.load")
        pendingReload = false
        let startingRevision = recordsRevision
        self.lock.lock()
        self.isSyncingFromCloud = true
        self.lock.unlock()

        let fileName = recordsFileName
        let monthsToLoad = requestedMonths
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let pendingSnapshot = CloudFileManager.shared.pendingRecordsSnapshot
            let monthly: MonthlyRecordArchive.Loaded?
            let missing: Bool
            do {
                monthly = try CloudFileManager.shared.loadMonthlyRecords(months: monthsToLoad)
                missing = false
            } catch {
                monthly = nil
                let failure = error as NSError
                missing = failure.domain == "MonthlyRecords" && failure.code == 1
            }
            let pendingData = pendingSnapshot?.data
            let decoded = pendingData.flatMap { try? JSONDecoder().decode([TimeRecord].self, from: $0) }
            let pendingUnreadable = CloudFileManager.shared.hasPendingRecordsFile &&
                (decoded == nil || decoded?.contains(where: { $0.isGap }) == true ||
                 !RecordIntegrity.issues(decoded ?? [], now: Date()).isEmpty)
            let loadedRecords = pendingUnreadable ? nil : (decoded.map { MonthlyRecordArchive.normalize($0, now: Date()).valid } ?? monthly?.records)
            let selectedMonths = pendingSnapshot?.loadedMonths.map(Set.init) ?? monthly?.months ?? monthsToLoad
            let replaceAll = pendingSnapshot?.replaceAll ?? (pendingData != nil && pendingSnapshot?.loadedMonths == nil)
            let headDigest = monthly.map { CloudFileManager.hash($0.headData) }
            let selectedEditAt = pendingSnapshot?.editedAt ?? monthly?.editedAt ?? Date.distantPast
            let cloudURL = CloudFileManager.shared.getCloudDir(.records).appendingPathComponent(fileName)
            let cloudModDate = (try? cloudURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            DispatchQueue.main.async {
                if startingRevision != self.recordsRevision {
                    self.isLoadInProgress = false
                    self.isSyncingFromCloud = false
                    if self.pendingReload { self.load() }
                    StartupDiagnostics.shared.end("TimeStore.load.stale", since: diagnosticStart)
                    return
                }
                self.canCreateArchive = missing && !pendingUnreadable && pendingData == nil && !self.hasSuccessfullyLoaded
                if let loadedRecords {
                    self.lock.lock()
                    let next = loadedRecords
                    if self.loadedCloudHash != headDigest || pendingData != nil {
                        self.undoStack.removeAll()
                        self.redoStack.removeAll()
                    } else {
                        self.extendUndoHistory(with: next, excluding: self.loadedMonths)
                    }
                    self.records = next
                    self.allowEmptyUndo = false
                    self.generation = UUID()
                    self.loadedMonths = selectedMonths
                    self.replaceAllOnNextSave = replaceAll
                    self.latestRecordEditAt = selectedEditAt
                    self.hasSuccessfullyLoaded = true
                    self.isInitialLoading = false
                    self.hasUnsyncedRecords = pendingData != nil
                    self.loadedCloudHash = pendingData != nil ? pendingSnapshot?.expectedCloudHash :
                        headDigest
                    if pendingData != nil {
                        CloudSyncManager.shared.noteRecordsWriteResult("本机有待同步记录，正在核对云端版本")
                        DispatchQueue.main.async { self.retryLatestRecordsIfNeeded() }
                    } else if let cloudModDate {
                        self.lastSuccessfulCloudLoadDate = cloudModDate
                    }
                    self.lock.unlock()

                    self.efficiencyStore?.refreshCache(with: self.records, forceYesterday: true)
                    self.syncToAppGroup()
                    self.objectWillChange.send()

                    self.isSyncingFromCloud = false
                    self.loadRetryCount = 0
                } else {
                    self.isSyncingFromCloud = false
                    if pendingUnreadable {
                        self.hasUnsyncedRecords = true
                        CloudSyncManager.shared.noteRecordsWriteResult("待同步快照无法读取；已停止载入云端旧记录")
                    } else if !self.pendingReload && self.loadRetryCount < self.maxLoadRetries {
                        self.loadRetryCount += 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(self.loadRetryCount) * 0.5) { self.load() }
                    }
                }
                self.isLoadInProgress = false
                if loadedRecords != nil { self.checkForExternalUpdates(); self.createdHere = false }
                else if !self.reportedLoadFailure && !pendingUnreadable && self.loadRetryCount >= self.maxLoadRetries && !self.hasSuccessfullyLoaded {
                    self.reportedLoadFailure = true
                    self.recordEditErrorMessage = "尚未取得计时记录，已暂停写入。请检查 iCloud 和记录文件，暂存的操作将在加载成功后处理。"
                }
                if self.pendingReload { self.load() }
                StartupDiagnostics.shared.end("TimeStore.load", since: diagnosticStart)
            }
        }
    }

    func save(isRetry: Bool = false) {
        if isSyncingFromCloud || isInitialLoading || isUndoGrouping { return }
        let issues = RecordIntegrity.issues(records, now: Date())
        guard issues.isEmpty else { rejectRecordMutation("检测到异常记录，未写入文件。", phase: "save.rejected", context: records, issues: issues); return }
        if !isRetry { latestRecordEditAt = externalCommandEditAt ?? Date() }
        let editedAt = latestRecordEditAt
        recordsRevision += 1
        let saveRevision = recordsRevision

        guard hasSuccessfullyLoaded else {
            print("[Sync] 尚未完成安全加载，跳过保存以保护数据。")
            return
        }

        // 【266号核心修改】：将保存快照和磁盘 I/O 移出主线程
        let recordsToSave = self.records
        let monthsToSave = self.loadedMonths
        let replacingAll = self.replaceAllOnNextSave
        let lastLoadDateSnapshot = self.lastSuccessfulCloudLoadDate
        let expectedHash = loadedCloudHash
        let saveGeneration = generation

        if recordsToSave.isEmpty && lastLoadDateSnapshot != .distantPast && !replacingAll && !allowEmptyUndo && !isRetry {
            recordEditErrorMessage = "已拦截意外清空记录，请使用清空全部功能。"
            return
        }
        if !recordsToSave.isEmpty { allowEmptyUndo = false }
        savingRevision = saveRevision
        Task {
            let result = await Task.detached(priority: .utility) { () -> Result<String?, Error> in
                do {
                    let d = try JSONEncoder().encode(recordsToSave)
                    return CloudFileManager.shared.saveRecordsSafely(data: d, expectedHash: expectedHash, generation: saveGeneration, revision: saveRevision, editedAt: editedAt, loadedMonths: monthsToSave, replaceAll: replacingAll)
                } catch { return .failure(error) }
            }.value
            if case .failure = result, !isRetry,
                   let pending = CloudFileManager.shared.pendingRecordsSnapshot,
                   let snapshot = try? JSONEncoder().encode(pending) { BackupManager.shared.savePendingRecords(snapshot) }
            await MainActor.run {
                self.pendingRetryInProgress = false
                guard self.savingRevision == saveRevision else { return }
                self.savingRevision = nil
                self.efficiencyStore?.refreshCache(with: recordsToSave, forceYesterday: true)
                switch result {
                case .success(nil):
                    self.hasUnsyncedRecords = false
                    self.load()
                case .success(let digest?):
                    for url in self.pendingCommandAcknowledgements {
                        do { try FileManager.default.removeItem(at: url) }
                        catch { print("[TimerSync] Cannot acknowledge action: \(error)") }
                    }
                    self.pendingCommandAcknowledgements.removeAll()
                    self.hasUnsyncedRecords = false
                    self.conflictPaused = false
                    self.loadedCloudHash = digest
                    self.replaceAllOnNextSave = false
                    self.lastSuccessfulCloudLoadDate = Date()
                    CloudSyncManager.shared.ignoreNextUpdate(relativePath: "记录/\(self.recordsFileName)")
                    CloudSyncManager.shared.noteRecordsWriteResult("本机已写入 iCloud 文件，等待上传确认")
                case .failure(let error):
                    self.hasUnsyncedRecords = true
                    self.conflictPaused = (error as NSError).code == 409
                    if self.conflictPaused { self.recordEditErrorMessage = error.localizedDescription }
                    CloudSyncManager.shared.noteRecordsWriteResult("同步失败：\(error.localizedDescription)")
                }
                if self.pendingReload && !self.hasUnsyncedRecords { self.load() }
            }
        }
    }
}

extension TimeStore {
    func createArchiveIfMissing() {
        guard canCreateArchive, !isLoadInProgress, !hasSuccessfullyLoaded else { return }
        canCreateArchive = false
        isLoadInProgress = true
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try CloudFileManager.shared.createArchiveIfMissing() }
            DispatchQueue.main.async {
                self.isLoadInProgress = false
                if case .failure(let error) = result { self.recordEditErrorMessage = error.localizedDescription }
                else { self.createdHere = true }
                self.load()
            }
        }
    }

    func discardPendingRecordsAndReload() {
        guard savingRevision == nil, !isLoadInProgress else { return }
        isSyncingFromCloud = true
        DispatchQueue.global(qos: .utility).async {
            do { try CloudFileManager.shared.discardPendingRecords() }
            catch {
                DispatchQueue.main.async {
                    self.isSyncingFromCloud = false
                    self.recordEditErrorMessage = "未能安全备份待同步记录，已取消放弃。"
                }
                return
            }
            DispatchQueue.main.async {
                self.hasUnsyncedRecords = false
                for url in self.pendingCommandAcknowledgements {
                    do { try FileManager.default.removeItem(at: url) }
                    catch { DebugLogCenter.appendCloud("无法清理已放弃的计时操作：\(error.localizedDescription)") }
                }
                self.pendingCommandAcknowledgements.removeAll()
                self.isInitialLoading = true
                self.hasSuccessfullyLoaded = false
                self.load()
            }
        }
    }
}

// MARK: - TimeStore Part 3 - v183 - 实现新旧记录物理交接与双重算法清洗

extension TimeStore {

    /// One minute junction closes the old action and opens the new action atomically.
    @discardableResult
    func start(category: String, subCategory: String? = nil, at clickTime: Date = Date()) -> Bool {
        let now = Date()
        guard clickTime.timeIntervalSinceReferenceDate.isFinite, clickTime <= now else {
            rejectRecordMutation("点击时间超过当前时间，未开始任务。", phase: "switch.request",
                context: [TimeRecord(category: category, subCategory: subCategory, startTime: clickTime, endTime: .distantFuture)])
            return false
        }
        lock.lock(); defer { lock.unlock() }
        if isSyncingFromCloud || isInitialLoading {
            do { try TimerActionMailbox.enqueue(category: category, at: clickTime, subCategory: subCategory) }
            catch { recordEditErrorMessage = "记录加载中，无法暂存本次操作，请稍后重试。" }
            return false
        }
        if currentRecord?.category == category { return true }
        guard prepareForRecordEdit(from: currentRecord?.startTime ?? clickTime, through: clickTime) else { return false }
        do {
            let before = records
            let result = try RecordMutationEngine.switchAction(records: before, category: category,
                subCategory: subCategory, at: clickTime, now: Date())
            let committed = performBatchUpdate { self.records = result.records }
            if committed && UserDefaults.standard.bool(forKey: "record_transition_trace_enabled"), result.started != nil || result.ended != nil {
                RecordTimeDiagnostics.shared.capture([result.ended, result.started].compactMap { $0 }, phase: "switch.applied",
                    note: "旧任务终点与新任务起点使用同一个点击时间；只切割旧任务本身。", allowNormal: true)
            }
            return committed
        } catch { rejectRecordMutation(error.localizedDescription, phase: "switch.rejected", context: records); return false }
    }

    private func rejectRecordMutation(_ message: String, phase: String, context: [TimeRecord], issues: [RecordIntegrity.Issue]? = nil) {
        let actual = issues ?? RecordIntegrity.issues(context, now: Date())
        let reported = actual.isEmpty ? [RecordIntegrity.Issue(code: "mutation_rejected", recordIDs: context.map(\.id))] : actual
        let saved = RecordTimeDiagnostics.shared.capture(context, phase: phase, issues: reported, note: message)
        recordEditErrorMessage = message + (saved ? "诊断已记录。" : "诊断写入也失败，请检查可用存储空间。")
        if isUndoGrouping { recordMutationFailure = recordEditErrorMessage }
    }

    func editRecord(original: TimeRecord, newCategory: String, newStart: Date, newEnd: Date) {
        let start = Calendar.current.dateInterval(of: .minute, for: newStart)?.start ?? newStart
        let end = Calendar.current.dateInterval(of: .minute, for: newEnd)?.start ?? newEnd
        let draft = TimeRecord(id: original.id, category: newCategory,
            subCategory: newCategory == original.category ? original.subCategory : nil,
            startTime: start, endTime: end)
        let issues = RecordIntegrity.timeIssues(draft, now: Date())
        guard issues.isEmpty else { rejectRecordMutation("记录时间异常，未修改。", phase: "edit.request", context: [draft], issues: issues); return }
        guard prepareForRecordEdit(from: min(original.startTime, start), through: max(original.isOngoing ? Date() : original.endTime, draft.isOngoing ? Date() : end)) else { return }
        lock.lock(); defer { lock.unlock() }
        performBatchUpdate {
            do { self.records = try RecordMutationEngine.replace(records: records, id: original.id, with: draft, now: Date()) }
            catch { rejectRecordMutation(error.localizedDescription, phase: "edit.rejected", context: [draft]) }
        }
    }

    func editOngoing(newStart: Date, newCategory: String) {
        let start = Calendar.current.dateInterval(of: .minute, for: newStart)?.start ?? newStart
        let proposed = TimeRecord(id: currentRecord?.id ?? UUID(), category: newCategory, startTime: start, endTime: .distantFuture)
        let issues = RecordIntegrity.timeIssues(proposed, now: Date())
        guard issues.isEmpty else { rejectRecordMutation("开始时间超过当前时间，未修改。", phase: "edit-current.request", context: [proposed], issues: issues); return }
        guard prepareForRecordEdit(from: min(currentRecord?.startTime ?? start, start), through: Date()) else { return }
        lock.lock(); defer { lock.unlock() }
        performBatchUpdate {
            guard let current = currentRecord else { rejectRecordMutation("没有可修改的当前任务。", phase: "edit-current.missing", context: []); return }
            let draft = TimeRecord(id: current.id, category: newCategory,
                subCategory: newCategory == current.category ? current.subCategory : nil,
                startTime: start, endTime: .distantFuture)
            do { self.records = try RecordMutationEngine.replace(records: records, id: current.id, with: draft, now: Date()) }
            catch { rejectRecordMutation(error.localizedDescription, phase: "edit-current.rejected", context: [draft]) }
        }
    }
}

// MARK: - TimeStore Part 4 - v181 - 状态管理与核心持久化收口

extension TimeStore {

    /// 【修复点】：物理补全 sortAndSave 方法
    func sortAndSave() {
        self.lock.lock()
        defer { self.lock.unlock() }

        guard !isUndoGrouping else { return }
        let issues = RecordIntegrity.issues(records, now: Date())
        guard issues.isEmpty else { rejectRecordMutation("检测到异常记录，未保存。", phase: "sort-save.rejected", context: records, issues: issues); return }
        records = MonthlyRecordArchive.normalize(records, now: Date()).valid
        // 4. 执行物理磁盘写入与云端同步
        self.save()

        // 5. 同步数据至 AppGroup 供小组件使用
        self.syncToAppGroup()
    }

    @discardableResult
    func performBatchUpdate(_ block: () -> Void) -> Bool {
        guard !isSyncingFromCloud, !isInitialLoading else {
            recordEditErrorMessage = "记录加载中，请稍后重试。"
            return false
        }
        if isUndoGrouping { block(); return recordMutationFailure == nil }
        let now = Date(), original = records
        let baselineIssues = RecordIntegrity.issues(original, now: now)
        guard RecordTimeDiagnostics.shared.capture(original, phase: "batch.before", now: now, issues: baselineIssues) else {
            recordEditErrorMessage = "无法保存异常诊断，本次未修改。"
            return false
        }
        let before = RecordIntegrity.sanitize(original, now: now).valid
        let undoBefore = undoStack, redoBefore = redoStack, monthsBefore = loadedMonths, editBefore = latestRecordEditAt
        records = before
        recordMutationFailure = nil
        isUndoGrouping = true
        undoStack.append(UndoSnapshot(records: before))
        if undoStack.count > 30 { undoStack.removeFirst() }
        redoStack.removeAll()
        block()
        isUndoGrouping = false
        let issues = RecordIntegrity.regressions(before: undoStack.last?.records ?? before, after: records, now: Date())
        if records.isEmpty && !before.isEmpty {
            recordEditErrorMessage = "本次修改会清空所有已加载记录，请使用清空全部功能。"
            recordMutationFailure = recordEditErrorMessage
        }
        if recordMutationFailure != nil || !issues.isEmpty {
            if !issues.isEmpty { rejectRecordMutation("本次修改产生异常时间或记录结构错误，未保存。", phase: "batch.rejected", context: records, issues: issues) }
            records = before; undoStack = undoBefore; redoStack = redoBefore
            loadedMonths = monthsBefore; latestRecordEditAt = editBefore
            syncToAppGroup()
            return false
        }
        if records != original {
            sortAndSave()
            let oldCurrent = original.last(where: \.isOngoing)
            let newCurrent = records.last(where: \.isOngoing)
            if let newCurrent,
               oldCurrent?.id != newCurrent.id || oldCurrent?.category != newCurrent.category || oldCurrent?.startTime != newCurrent.startTime {
                do {
                    guard let outbox = TransitionOutbox.shared else { throw TransitionOutbox.OutboxError.invalidTransition }
                    try outbox.enqueue(previousRecordID: oldCurrent?.id,
                        newRecordID: newCurrent.id, category: newCurrent.category,
                        startedAt: newCurrent.startTime, committedAt: Date(),
                        yesterdayScore: efficiencyStore?.yesterdayScoreCache)
                    Task { await PushRelayClient.shared.flush() }
                } catch {
                    recordEditErrorMessage = "记录已保存，但实时通知事件未能排队：\(error.localizedDescription)"
                }
            }
        }
        else { _ = undoStack.popLast(); syncToAppGroup() }
        return true
    }

    func undo() {
        lock.lock(); defer { lock.unlock() }
        guard !isSyncingFromCloud, !isInitialLoading, let p = undoStack.popLast() else { return }
        allowEmptyUndo = p.records.isEmpty
        redoStack.append(UndoSnapshot(records: records))
        records = p.records
        sortAndSave()
    }

    func redo() {
        lock.lock(); defer { lock.unlock() }
        guard !isSyncingFromCloud, !isInitialLoading, let n = redoStack.popLast() else { return }
        undoStack.append(UndoSnapshot(records: records))
        records = n.records
        sortAndSave()
    }

    func pollLatestCloudRecords() {
        guard !cloudPulseInProgress, !hasUnsyncedRecords, !isSyncingFromCloud, savingRevision == nil,
              Date().timeIntervalSince(lastCloudPulse) >= 3 else { return }
        cloudPulseInProgress = true
        lastCloudPulse = Date()
        DispatchQueue.global(qos: .utility).async {
            let snapshot = CloudFileManager.shared.iCloudRecordsURL.flatMap { try? LatestCloudFile.read($0) }
            let digest = snapshot.map { CloudFileManager.hash($0.data) }
            let legacyExists = CloudFileManager.shared.iCloudRecordsURL.map { head in
                ["timeRecords.json", "timeRecords_v20.json"].contains {
                    FileManager.default.fileExists(atPath: head.deletingLastPathComponent().appendingPathComponent($0).path)
                }
            } ?? false
            DispatchQueue.main.async {
                self.cloudPulseInProgress = false
                if let digest, digest != self.loadedCloudHash || self.requestedMonths != self.loadedMonths || legacyExists { self.load() }
                else if digest == nil && !self.hasSuccessfullyLoaded { self.load() }
            }
        }
    }

    func retryLatestRecordsIfNeeded(automatic: Bool = false) {
        if automatic && conflictPaused { return }
        guard hasUnsyncedRecords, savingRevision == nil, !pendingRetryInProgress, !isSyncingFromCloud, !isInitialLoading,
              !automatic || Date().timeIntervalSince(lastPendingRetry) >= 3 else { return }
        pendingRetryInProgress = true
        lastPendingRetry = Date()
        save(isRetry: true)
        if savingRevision == nil { pendingRetryInProgress = false }
    }


    private func pollMailbox() {
        guard !scanningMailbox, Date() >= mailboxRetryAfter, !isInitialLoading, !isSyncingFromCloud else { return }
        scanningMailbox = true
        let group = appGroupIdentifier
        Task {
            let waiting = await Task.detached(priority: .utility) {
                let legacy = UserDefaults(suiteName: group)?.data(forKey: TimerActionMailbox.legacyKey)
                return legacy != nil || !TimerActionMailbox.pending().isEmpty
            }.value
            scanningMailbox = false
            if waiting { checkForExternalUpdates() }
        }
    }

    @objc func checkForExternalUpdates() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.checkForExternalUpdates() }
            return
        }
        guard !isSyncingFromCloud, !isInitialLoading, hasSuccessfullyLoaded, !isUndoGrouping else { return }
        // Only explicit commands are input. Shared display state is output, never a command.
        if let shared = UserDefaults(suiteName: appGroupIdentifier),
           let data = shared.data(forKey: TimerActionMailbox.legacyKey),
           let legacy = try? JSONDecoder().decode(TimerActionCommand.self, from: data) {
            do {
                try TimerActionMailbox.enqueue(category: legacy.category, at: legacy.startTime)
                shared.removeObject(forKey: TimerActionMailbox.legacyKey)
            } catch { print("[TimerSync] Cannot migrate pending action: \(error)") }
        }
        let firstUse = records.isEmpty && createdHere
        for (url, command) in TimerActionMailbox.pending() {
            guard !pendingCommandAcknowledgements.contains(url) else { continue }
            if (command.startTime >= latestRecordEditAt || firstUse) && currentRecord?.category != command.category {
                externalCommandEditAt = firstUse ? Date() : command.startTime
                let accepted = start(category: command.category, subCategory: command.subCategory, at: command.startTime)
                externalCommandEditAt = nil
                guard accepted else { mailboxRetryAfter = Date().addingTimeInterval(15); break }
            }
            // The main actor completes the save after this synchronous batch returns.
            if savingRevision != nil || hasUnsyncedRecords {
                pendingCommandAcknowledgements.insert(url)
            } else {
                do { try FileManager.default.removeItem(at: url) }
                catch { print("[TimerSync] Cannot acknowledge action: \(error)") }
            }
        }
    }

    func syncToAppGroup() {
        guard !isUndoGrouping else { return }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let previousUpdate = liveActivityUpdateTask
        previousUpdate?.cancel()
        liveActivityUpdateTask = Task { @MainActor [weak self] in
            await previousUpdate?.value
            guard !Task.isCancelled else { return }
            await self?.startLiveActivity()
        }
        #endif
        guard let shared = UserDefaults(suiteName: appGroupIdentifier) else { return }
        if let c = currentRecord {
            if let d = try? JSONEncoder().encode(CurrentState(category: c.category, startTime: c.startTime)) {
                shared.set(d, forKey: sharedKey)
            }
        } else {
            shared.removeObject(forKey: sharedKey)
        }
        shared.synchronize()
        WidgetCenter.shared.reloadAllTimelines()
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private func startLiveActivity() async {
        guard let current = currentRecord else {
            for a in Activity<TimeTrackerAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
            return
        }
        let s = UserDefaults(suiteName: appGroupIdentifier)?.double(forKey: "sharedYesterdayScore") ?? 0.0
        let content = ActivityContent(state: TimeTrackerAttributes.ContentState(category: current.category, startTime: current.startTime, yesterdayScore: s), staleDate: nil)
        guard !Task.isCancelled else { return }
        var activities = Activity<TimeTrackerAttributes>.activities
        if !UserDefaults.standard.bool(forKey: "tt_live_push_migrated_v1") {
            for activity in activities { await activity.end(nil, dismissalPolicy: .immediate) }
            activities = []
            UserDefaults.standard.set(true, forKey: "tt_live_push_migrated_v1")
        }
        if activities.isEmpty {
            do {
                let activity = try Activity.request(attributes: TimeTrackerAttributes(), content: content, pushType: .token)
                observePushToken(for: activity)
            }
            catch { print("[TimerSync] Live Activity request failed: \(error)") }
        } else {
            for activity in activities {
                guard !Task.isCancelled else { return }
                // ActivityKit drops an update older than the last APNs payload. A
                // record's start time can be hours old when the app reloads it.
                await activity.update(content, timestamp: Date())
                observePushToken(for: activity)
            }
        }
    }

    private func observePushToken(for activity: Activity<TimeTrackerAttributes>) {
        guard activityTokenTasks[activity.id] == nil else { return }
        #if DEBUG
        let environment = "development"
        #else
        let environment = "production"
        #endif
        if let token = activity.pushToken {
            Task { await PushRelayClient.shared.registerActivityToken(token, activityID: activity.id, environment: environment) }
        }
        activityTokenTasks[activity.id] = Task {
            for await token in activity.pushTokenUpdates {
                await PushRelayClient.shared.registerActivityToken(token, activityID: activity.id, environment: environment)
            }
        }
    }
    #endif
}

// MARK: - 全量时间算法核心 - v195 - 增加微小记录物理吞噬逻辑，消除 0min 垃圾

extension TimeStore {

    private func extendUndoHistory(with incoming: [TimeRecord], excluding prior: Set<String>) {
        let extra = incoming.filter { !$0.isOngoing && !prior.contains(MonthlyRecordArchive.month($0.startTime)) }
        guard !extra.isEmpty else { return }
        func extend(_ snapshot: UndoSnapshot) -> UndoSnapshot {
            UndoSnapshot(records: MonthlyRecordArchive.mergingHistory(extra, with: snapshot.records))
        }
        undoStack = undoStack.map(extend)
        redoStack = redoStack.map(extend)
    }

    private func prepareForRecordEdit(from start: Date, through end: Date) -> Bool {
        let cal = Calendar.current
        let lower = cal.date(byAdding: .day, value: -1, to: min(start, end))!
        let upper = min(Date(), cal.date(byAdding: .day, value: 2, to: max(start, end))!)
        var needed = loadedMonths
        var cursor = cal.dateInterval(of: .month, for: lower)!.start
        while cursor <= upper {
            needed.insert(MonthlyRecordArchive.month(cursor))
            cursor = cal.date(byAdding: .month, value: 1, to: cursor)!
        }
        guard !isSyncingFromCloud, !isInitialLoading else {
            recordEditErrorMessage = "记录尚未加载完成，本次未修改，请稍后重试。"
            if isUndoGrouping { recordMutationFailure = recordEditErrorMessage }
            return false
        }
        if needed.isSubset(of: loadedMonths) { return true }
        do {
            let loaded = try CloudFileManager.shared.loadMonthlyRecords(months: needed)
            guard loadedCloudHash == CloudFileManager.hash(loaded.headData) else { throw LatestCloudFile.conflict }
            let priorMonths = loadedMonths
            let additions = loaded.records.filter { !$0.isOngoing && !priorMonths.contains(MonthlyRecordArchive.month($0.startTime)) }
            if isUndoGrouping || latestRecordEditAt > loaded.editedAt {
                records = MonthlyRecordArchive.mergingHistory(additions, with: records)
            } else {
                records = loaded.records
                latestRecordEditAt = loaded.editedAt
            }
            extendUndoHistory(with: additions, excluding: priorMonths)
            loadedMonths = needed; requestedMonths.formUnion(needed)
            return true
        } catch {
            requestedMonths.formUnion(needed)
            DispatchQueue.main.async { [weak self] in self?.load() }
            recordEditErrorMessage = "相关历史记录尚未下载完成，本次未修改，请稍后重试。"
            if isUndoGrouping { recordMutationFailure = recordEditErrorMessage }
            return false
        }
    }

    private func requestMonth(_ date: Date) {
        let key = MonthlyRecordArchive.month(date)
        guard requestedMonths.insert(key).inserted else { return }
        DispatchQueue.main.async { [weak self] in self?.load() }
    }

    func completeRecordsForExport() throws -> [TimeRecord] {
        let all = try CloudFileManager.shared.loadMonthlyRecords(months: nil).records
        let untouched = all.filter { !$0.isOngoing && !loadedMonths.contains(MonthlyRecordArchive.month($0.startTime)) }
        return MonthlyRecordArchive.mergingHistory(untouched, with: records)
    }

    @MainActor
    func completeRecordsForExportAsync() async throws -> [TimeRecord] {
        let local = records, months = loadedMonths
        let all = try await Task.detached(priority: .utility) {
            try CloudFileManager.shared.loadMonthlyRecords(months: nil).records
        }.value
        let untouched = all.filter { !$0.isOngoing && !months.contains(MonthlyRecordArchive.month($0.startTime)) }
        return MonthlyRecordArchive.mergingHistory(untouched, with: local)
    }

    func getRecordsForDisplay(for date: Date) -> [TimeRecord] {
        requestMonth(date)
        let cal = Calendar.current
        let sDay = cal.startOfDay(for: date)
        let eDay = cal.date(byAdding: .day, value: 1, to: sDay)!
        let now = Date()
        return records.filter { r in
            let effectiveEnd = r.isOngoing ? now : r.endTime
            return r.startTime < eDay && effectiveEnd > sDay
        }.sorted { $0.startTime < $1.startTime }
    }

    func getTodayDuration(category: String, subCategory: String? = nil) -> TimeInterval {
        let now = Date(), today = Calendar.current.startOfDay(for: now)
        requestMonth(now)
        return records.reduce(0) { total, record in
            guard record.category == category, subCategory == nil || record.subCategory == subCategory, record.endTime > today else { return total }
            return total + max(0, min(record.endTime, now).timeIntervalSince(max(today, record.startTime)))
        }
    }

}

// MARK: - TimeStore Part 6 - v171 - 物理补全记录增删工具方法

extension TimeStore {

    /// 【修复点】：物理补全 addRecord，适配补录页面调用
    func addRecord(category: String, startTime: Date, endTime: Date) {
        let start = Calendar.current.dateInterval(of: .minute, for: startTime)?.start ?? startTime
        let end = Calendar.current.dateInterval(of: .minute, for: endTime)?.start ?? endTime
        let draft = TimeRecord(category: category, startTime: start, endTime: end)
        let issues = RecordIntegrity.timeIssues(draft, now: Date())
        guard issues.isEmpty, !draft.isOngoing else { rejectRecordMutation("记录时间异常，未新增。", phase: "add.request", context: [draft], issues: issues); return }
        if category == "空" { return }
        guard prepareForRecordEdit(from: start, through: end) else { return }
        lock.lock(); defer { lock.unlock() }
        performBatchUpdate {
            do { self.records = try RecordMutationEngine.add(records: records, draft: draft, now: Date()) }
            catch { rejectRecordMutation(error.localizedDescription, phase: "add.rejected", context: [draft]) }
        }
    }

    /// 【修复点】：物理补全 deleteRecord
    func deleteRecord(_ r: TimeRecord) {
        lock.lock(); defer { lock.unlock() }
        performBatchUpdate {
            if let i = records.firstIndex(where: {$0.id == r.id}) {
                records.remove(at: i)
            }
            sortAndSave()
        }
    }

    func restore(from b: BackupFile) {
        guard let data = try? Data(contentsOf: b.url) else { return }
        var restored = try? JSONDecoder().decode([TimeRecord].self, from: data)
        if let pending = try? JSONDecoder().decode(CloudFileManager.PendingRecordsSnapshot.self, from: data),
           let active = try? JSONDecoder().decode([TimeRecord].self, from: pending.data) {
            if let months = pending.loadedMonths, let all = try? completeRecordsForExport() {
                restored = all.filter { !$0.isOngoing && !months.contains(MonthlyRecordArchive.month($0.startTime)) } + active
            } else if pending.loadedMonths == nil { restored = active }
        }
        guard let restored else {
            recordEditErrorMessage = "备份无法读取或关联月份未下载，未恢复。"
            return
        }
        _ = replaceFromBackup(restored)
    }

    func replaceFromBackup(_ input: [TimeRecord]) -> Bool {
        guard hasSuccessfullyLoaded, !isInitialLoading, !isSyncingFromCloud,
              savingRevision == nil, !hasUnsyncedRecords else {
            recordEditErrorMessage = "请等待记录加载和同步完成后再恢复或清空。"
            return false
        }
        let checked = MonthlyRecordArchive.normalize(input, now: Date())
        guard checked.rejected.isEmpty else {
            recordEditErrorMessage = "备份中存在异常记录，已取消整体替换。"
            return false
        }
        undoStack.removeAll()
        redoStack.removeAll()
        records = checked.valid
        loadedMonths.formUnion(records.map { MonthlyRecordArchive.month($0.startTime) })
        requestedMonths.formUnion(loadedMonths)
        replaceAllOnNextSave = true
        save()
        syncToAppGroup()
        return true
    }

    func clearAllData() {
        _ = replaceFromBackup([])
    }

    func canUndo() -> Bool { !undoStack.isEmpty }
    func canRedo() -> Bool { !redoStack.isEmpty }

    func findLastEndTime() -> Date? {
        records.filter{ !$0.isOngoing }.sorted { $0.endTime < $1.endTime }.last?.endTime
    }

    func findPreviousEndTime(before d: Date, excludeId: UUID? = nil) -> Date? {
        let s = records.filter { $0.id != excludeId && !$0.isOngoing }.sorted { $0.endTime < $1.endTime }
        for r in s.reversed() {
            if r.endTime <= d.addingTimeInterval(2.0) { return r.endTime }
        }
        return nil
    }

    func findNextStartTime(after d: Date, excludeId: UUID? = nil) -> Date? {
        let s = records.filter { $0.id != excludeId }.sorted { $0.startTime < $1.startTime }
        for r in s {
            if r.startTime >= d.addingTimeInterval(-2.0) { return r.startTime }
        }
        return nil
    }

    func findAddRecordDefaultStartTime(for d: Date) -> Date? {
        let ds = Calendar.current.startOfDay(for: d)
        let de = Calendar.current.date(byAdding: .day, value: 1, to: ds)!
        let c = records.filter { !$0.isOngoing && $0.endTime > ds && $0.endTime <= de }.sorted { $0.endTime < $1.endTime }
        if let l = c.last { return abs(l.endTime.timeIntervalSince(de)) < 2.0 ? ds : l.endTime }
        return ds
    }

    func findAddRecordDefaultEndTime(for d: Date, after sT: Date) -> Date? {
        let de = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: d))!
        let next = records.filter { $0.startTime >= sT }.sorted { $0.startTime < $1.startTime }.first
        return next != nil ? next!.startTime : min(sT.addingTimeInterval(3600), de)
    }

    // --- 快捷上下文动作 ---

    private func mergeExplicitly(_ record: TimeRecord, direction: Int, useNeighbourCategory: Bool) {
        guard prepareForRecordEdit(from: record.startTime, through: record.isOngoing ? Date() : record.endTime) else { return }
        lock.lock(); defer { lock.unlock() }
        guard let index = records.firstIndex(where: { $0.id == record.id }), records.indices.contains(index + direction) else { return }
        let target = records[index]
        let neighbour = records[index + direction]
        let category = useNeighbourCategory ? neighbour.category : target.category
        performBatchUpdate {
            do {
                self.records = try RecordMutationEngine.merge(records: records, targetID: record.id,
                    neighbourID: neighbour.id, category: category, now: Date())
            } catch { rejectRecordMutation(error.localizedDescription, phase: "manual-merge.rejected", context: [record, neighbour]) }
        }
    }

    func eatNext(_ r: TimeRecord) { mergeExplicitly(r, direction: 1, useNeighbourCategory: false) }
    func eatPrevious(_ r: TimeRecord) { mergeExplicitly(r, direction: -1, useNeighbourCategory: false) }
    func mergeIntoPrevious(_ r: TimeRecord) { mergeExplicitly(r, direction: -1, useNeighbourCategory: true) }
    func mergeIntoNext(_ r: TimeRecord) { mergeExplicitly(r, direction: 1, useNeighbourCategory: true) }

    func extendOneHour(_ r: TimeRecord) {
        lock.lock(); defer { lock.unlock() }
        if !r.isOngoing {
            editRecord(original: r, newCategory: r.category, newStart: r.startTime, newEnd: r.endTime.addingTimeInterval(3600))
        }
    }

    func updateStartTime(for r: TimeRecord, newStartTime: Date) {
        lock.lock(); defer { lock.unlock() }
        if r.isOngoing { editOngoing(newStart: newStartTime, newCategory: r.category) }
        else { editRecord(original: r, newCategory: r.category, newStart: newStartTime, newEnd: r.endTime) }
    }

    func updateCategory(for r: TimeRecord, to nC: String) {
        lock.lock(); defer { lock.unlock() }
        if r.isOngoing { editOngoing(newStart: r.startTime, newCategory: nC) }
        else { editRecord(original: r, newCategory: nC, newStart: r.startTime, newEnd: r.endTime) }
    }

    func mergePreviousIntoOngoing() {
        guard let current = currentRecord else { return }
        mergeExplicitly(current, direction: -1, useNeighbourCategory: false)
    }

}

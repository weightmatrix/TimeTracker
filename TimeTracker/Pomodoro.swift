import SwiftUI
import Combine
import UserNotifications
import AudioToolbox

// MARK: - 番茄时间管理器 - v6 - 后台运行与通知修复
//
// PomodoroManager
// (逻辑修复：
//  1. [FIX] 引入 UNUserNotificationCenter，在开始计时时向系统注册本地通知，确保锁屏/后台也能响铃。
//  2. [FIX] 计时逻辑从“递减计数”改为“目标时间差计算”。记录 endTime，tick 时计算 (endTime - Now)，解决锁屏后计时器暂停的问题。
//  3. [ADD] 增加 App 回到前台时的状态校准 restoreState()。
//  4. [FIX] 停止或完成时，自动撤销未发送的系统通知。)

class PomodoroManager: ObservableObject {
    static let shared = PomodoroManager()

    enum PomoState { case idle, focus, paused, breakTime }

    @Published var state: PomoState = .idle
    @Published var remainingSeconds: Int = 0
    @Published var totalDuration: Int = 0
    @Published var currentCycle: Int = 1

    // 【核心新增】记录绝对结束时间点，解决后台计时暂停问题
    private var targetEndTime: Date?

    private var timer: Timer?
    private var timeStore: TimeStore?

    // 持有 SettingsStore 的引用
    private var settingsStore: GlobalSettingsStore?

    private var segmentStartTime: Date?

    private init() {
        // 监听 App 回到前台，立即校准时间
        #if os(iOS)
        NotificationCenter.default.addObserver(self, selector: #selector(handleAppDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        #elseif os(macOS)
        NotificationCenter.default.addObserver(self, selector: #selector(handleAppDidBecomeActive), name: NSApplication.didBecomeActiveNotification, object: nil)
        #endif
    }

    // Setup 必须传入 settingsStore
    func setup(timeStore: TimeStore, settingsStore: GlobalSettingsStore) {
        self.timeStore = timeStore
        self.settingsStore = settingsStore
        requestNotificationPermission()
    }

    // MARK: - 属性代理
    var config: AppSettings { settingsStore?.config ?? AppSettings() }

    var focusDuration: Int { config.pomoFocusDuration }
    var splitDuration: Int { config.pomoSplitDuration }
    var shortBreak: Int { config.pomoShortBreak }
    var longBreak: Int { config.pomoLongBreak }
    var cyclesBeforeLong: Int { config.pomoCyclesBeforeLong }
    var autoStart: Bool { config.pomoAutoStart }

    // MARK: - 系统通知权限
    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error = error { print("Notification Error: \(error)") }
        }
    }

    // MARK: - Actions
    func startSession() {
        stopTimer()
        currentCycle = 1
        startFocus()
    }

    func togglePause() {
        if state == .focus {
            // 暂停：取消系统通知，保存当前进度
            cancelPendingNotifications()
            saveCurrentSegment(category: "工作")
            state = .paused
            stopTimer()
            targetEndTime = nil // 暂停时不记录结束时间
        } else if state == .paused {
            // 恢复：重新计算结束时间，注册新通知
            segmentStartTime = Date()
            state = .focus
            // 恢复时，remainingSeconds 保持不变，基于当前时间推算新的 endTime
            startTimer(seconds: remainingSeconds)
            scheduleNotification(seconds: Double(remainingSeconds), title: "专注完成", body: "休息一下吧！")
        }
    }

    func skipBreak() {
        cancelPendingNotifications()
        saveCurrentSegment(category: "生活")
        stopTimer()
        currentCycle += 1
        startFocus()
    }

    func stop() {
        cancelPendingNotifications() // 极其重要：用户手动停止，必须撤销通知，否则一会还会响
        if state == .focus { saveCurrentSegment(category: "工作") }
        else if state == .breakTime { saveCurrentSegment(category: "生活") }
        stopTimer()
        state = .idle
        remainingSeconds = 0
        totalDuration = 0
        segmentStartTime = nil
        targetEndTime = nil
    }

    // MARK: - Logic

    private var lastSplit = 0
    private func startFocus() {
        lastSplit = 0
        state = .focus
        let seconds = focusDuration * 60
        totalDuration = seconds
        segmentStartTime = Date()
        startTimer(seconds: seconds)

        // 注册专注结束通知
        scheduleNotification(seconds: Double(seconds), title: "专注完成", body: "休息一下吧！")
    }

    private func startBreak(isLong: Bool) {
        state = .breakTime
        let mins = isLong ? longBreak : shortBreak
        let seconds = mins * 60
        totalDuration = seconds
        segmentStartTime = Date()
        startTimer(seconds: seconds)

        // 注册休息结束通知
        scheduleNotification(seconds: Double(seconds), title: "休息结束", body: "准备开始新的专注。")
    }

    // 【核心修改】启动计时器，接收具体的秒数
    private func startTimer(seconds: Int) {
        remainingSeconds = seconds
        // 计算绝对结束时间点 = 当前 + 剩余秒数
        targetEndTime = Date().addingTimeInterval(TimeInterval(seconds))

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func stopTimer() {
        timer?.invalidate(); timer = nil
    }

    // 【核心修改】基于时间戳的 Tick，而非简单的减 1
    private func tick() {
        guard let endTime = targetEndTime else { return }
        let now = Date()

        // 计算剩余时间
        let diff = endTime.timeIntervalSince(now)

        // 更新 UI
        if diff > 0 {
            remainingSeconds = Int(ceil(diff))
            checkSplitSound()
        } else {
            // 时间到
            remainingSeconds = 0
            handleComplete()
        }
    }

    @objc private func handleAppDidBecomeActive() {
        // App 回到前台时，强制刷新一次时间
        if state == .focus || state == .breakTime {
            tick()
        }
    }

    private func checkSplitSound() {
        // 只有在前台运行时才播放切分音（后台无法播放短暂音效，除非申请后台音频权限，暂不处理）
        guard state == .focus, config.enableSplitSound else { return }
        let elapsed = totalDuration - remainingSeconds
        let splitSec = splitDuration * 60
        if splitSec > 0 && elapsed > 0 && elapsed % splitSec == 0 && lastSplit != elapsed {
            lastSplit = elapsed
            SoundManager.playSplit()
        }
    }

    private func handleComplete() {
        stopTimer()

        // 注意：这里的 SoundManager.play 只在前台有效。
        // 后台响铃完全依赖 scheduleNotification 中的 sound 设置。

        if state == .focus {
            if config.enableFocusEndSound { SoundManager.play(config.focusEndSoundID) }
            saveCurrentSegment(category: "工作")

            let isLong = (currentCycle % max(1, cyclesBeforeLong) == 0)
            startBreak(isLong: isLong)

        } else if state == .breakTime {
            if config.enableBreakEndSound { SoundManager.play(config.breakEndSoundID) }
            saveCurrentSegment(category: "生活")

            if state == .breakTime && totalDuration >= (longBreak * 60) {
                currentCycle = 0
            }
            currentCycle += 1

            if autoStart {
                startFocus()
            } else {
                targetEndTime = nil
                state = .idle // 如果不自动开始，就回到空闲
            }
        }
    }

    private func saveCurrentSegment(category: String) {
        guard let start = segmentStartTime else { return }
        let now = min(Date(), targetEndTime ?? .distantFuture)
        if now > start {
            timeStore?.addRecord(category: category, startTime: start, endTime: now)
        }
        segmentStartTime = nil
    }

    // MARK: - 系统通知核心逻辑

    private func scheduleNotification(seconds: TimeInterval, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // 使用系统默认声音，确保一定能响
        content.sound = .default

        // 如果想支持打断静音模式，需要配置 Critical Alerts（需要苹果特殊审批），暂用 default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        let request = UNNotificationRequest(identifier: "PomodoroTimer", content: content, trigger: trigger)

        UNUserNotificationCenter.current().add(request)
    }

    private func cancelPendingNotifications() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["PomodoroTimer"])
    }
}

// MARK: - 番茄专注页 - v5 - 适配原生 macOS 编译
//
// PomodoroView
// (修改：
//  1. 将 UIDevice 的使用包裹在 #if !os(macOS) 中，适配 Mac 平台判定为非手机大屏。
//  2. 将 UIImpactFeedbackGenerator 的使用包裹在 #if !os(macOS) 中，解决 Mac 上无法编译震动反馈的问题。)

struct PomodoroView: View {
    @ObservedObject var manager = PomodoroManager.shared
    @EnvironmentObject var settingsStore: GlobalSettingsStore

    // 进度比例
    var progress: CGFloat {
        if manager.totalDuration == 0 { return 0 }
        return CGFloat(manager.totalDuration - manager.remainingSeconds) / CGFloat(manager.totalDuration)
    }

    var ringColor: Color {
        switch manager.state {
        case .idle: return .gray
        case .focus, .paused: return .yellow
        case .breakTime: return .blue
        }
    }

    var stateText: String {
        switch manager.state {
        case .idle: return "点击开始"
        case .focus: return "专注中"
        case .paused: return "已暂停"
        case .breakTime: return "休息中"
        }
    }

    var timerString: String {
        let m = manager.remainingSeconds / 60
        let s = manager.remainingSeconds % 60
        return String(format: "%02d:%02d", m, s)
    }

    // 判断设备类型
    var isPad: Bool {
        #if os(macOS)
        return true
        #else
        return UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let isPhoneLandscape = isLandscape && !isPad

            ZStack {
                if isPhoneLandscape {
                    // === iPhone 横屏布局 (左圈右文) ===
                    HStack(spacing: 40) {
                        // 左侧：缩小的圆环交互区
                        renderRing(size: 180, lineWidth: 15, showTextInside: false)
                            .onTapGesture { handleTap() }
                            .onLongPressGesture(minimumDuration: 1.0) { handleLongPress() }

                        // 右侧：信息与数据区
                        VStack(alignment: .leading, spacing: 8) {
                            // 1. 大时间
                            Text(timerString)
                                .font(.system(size: 60, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .opacity(manager.state == .paused ? 0.6 : 1.0)
                                .minimumScaleFactor(0.5)
                                .lineLimit(1)

                            // 2. 状态文本
                            Text(stateText)
                                .font(.title3.bold())
                                .foregroundColor(ringColor)

                            Divider().background(Color.white.opacity(0.2)).padding(.vertical, 4)

                            // 3. 原底部数据 (移到此处)
                            HStack(spacing: 24) {
                                VStack(alignment: .leading) {
                                    Text("循环").font(.caption).foregroundColor(.gray)
                                    Text("#\(manager.currentCycle)").font(.headline).bold().foregroundColor(.white)
                                }
                                VStack(alignment: .leading) {
                                    Text("时长").font(.caption).foregroundColor(.gray)
                                    Text("\(manager.focusDuration) min").font(.headline).bold().foregroundColor(.yellow)
                                }
                            }
                        }
                        .frame(maxWidth: 200) // 限制文字区域宽度
                        .contentShape(Rectangle())
                        .onTapGesture { handleTap() } // 文字区域也能点击
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 50) // 【核心】避让底部导航栏

                } else {
                    // === 竖屏/iPad 原始布局 ===
                    VStack {
                        Spacer()

                        // 中间大交互圈
                        renderRing(size: 280, lineWidth: 20, showTextInside: true)
                            .onTapGesture { handleTap() }
                            .onLongPressGesture(minimumDuration: 1.0) { handleLongPress() }

                        Spacer()

                        // 底部统计信息
                        HStack(spacing: 40) {
                            VStack {
                                Text("当前循环").font(.caption).foregroundColor(.gray)
                                Text("#\(manager.currentCycle)").font(.title2).bold().foregroundColor(.white)
                            }
                            VStack {
                                Text("预设时长").font(.caption).foregroundColor(.gray)
                                Text("\(manager.focusDuration) min").font(.title2).bold().foregroundColor(.yellow)
                            }
                        }
                        .padding(.bottom, 50)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 80)
                }
            }
        }
    }

    // 抽离圆环渲染逻辑
    @ViewBuilder
    func renderRing(size: CGFloat, lineWidth: CGFloat, showTextInside: Bool) -> some View {
        ZStack {
            // 背景光晕
            Circle()
                .fill(ringColor.opacity(0.15))
                .frame(width: size + 40, height: size + 40)
                .blur(radius: 30)
                .animation(.easeInOut(duration: 1.0), value: manager.state)

            // 进度底环
            Circle()
                .stroke(Color(white: 0.15), lineWidth: lineWidth)
                .frame(width: size, height: size)

            // 进度条
            Circle()
                .trim(from: 0, to: manager.state == .idle ? 1 : (1 - progress))
                .stroke(
                    AngularGradient(colors:[ringColor, ringColor.opacity(0.5)], center: .center),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .frame(width: size, height: size)
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 1), value: progress)

            // 点击热区 & 内部内容
            ZStack {
                Circle().fill(Color.black.opacity(0.01))

                if showTextInside {
                    // 竖屏模式：文字在圈内
                    VStack(spacing: 8) {
                        if manager.state == .idle {
                            Image(systemName: "play.fill").font(.system(size: size * 0.2)).foregroundColor(ringColor)
                        } else {
                            Text(timerString)
                                .font(.system(size: size * 0.2, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .opacity(manager.state == .paused ? 0.6 : 1.0)

                            Text(stateText)
                                .font(.title3).fontWeight(.bold).foregroundColor(ringColor)

                            if manager.state != .idle {
                                Text(manager.state == .breakTime ? "点击直接开始" : (manager.state == .paused ? "点击继续" : "暂停 / 长按重置"))
                                    .font(.caption2).foregroundColor(.gray).padding(.top, 4)
                            }
                        }
                    }
                } else {
                    // 横屏模式：圈内只显示播放图标(空闲时)或简易状态
                    if manager.state == .idle {
                        Image(systemName: "play.fill").font(.system(size: size * 0.25)).foregroundColor(ringColor)
                    } else if manager.state == .paused {
                        Image(systemName: "pause.fill").font(.system(size: size * 0.25)).foregroundColor(ringColor.opacity(0.5))
                    }
                }
            }
            .frame(width: size - lineWidth, height: size - lineWidth)
        }
        .contentShape(Circle()) // 确保点击区域为圆形
        .focusable(false)
    }

    func handleTap() {
        #if !os(macOS)
        let gen = UIImpactFeedbackGenerator(style: .medium); gen.impactOccurred()
        #endif

        switch manager.state {
        case .idle: manager.startSession()
        case .focus, .paused: manager.togglePause()
        case .breakTime: manager.skipBreak()
        }
    }

    func handleLongPress() {
        if manager.state == .focus || manager.state == .paused {
            #if !os(macOS)
            let gen = UIImpactFeedbackGenerator(style: .heavy); gen.impactOccurred()
            #endif

            manager.stop()
        }
    }
}

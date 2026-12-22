//
//  AppModel.swift
//  ITXTranslate
//
//  UI 状态机：麦克风权限 / 模型加载 / ASR 事件配对 / 串行翻译队列。
//
//  设计要点：
//  * 所有可变状态只在主线程（@MainActor）改，ASR 事件、推理结果一律回主线程再写；
//  * 推理放 Task.detached，主线程只负责状态迁移，避免卡界面；
//  * 自动模式默认只跑中文识别器（中英混说时英文词也能被中文识别器捕捉，实测更稳）；
//    只有打开实验开关 dualRecognizer 才同时跑 zh / en 两路。两路时 final 先攒着，
//    尽量等两路到齐（或距第一条 final 1200ms）再配对：只挑一条翻译，另一条整条丢弃，
//    避免英文识别器对中文音频的幻觉被翻译；
//  * 翻译队列丢最旧保最新，最多 3 条。
//

import AVFoundation
import Combine
import Foundation
import Speech
import UIKit

/// 排队中的一条翻译任务（只在主线程使用）。
private struct TranslationJob {
    let text: String
    let source: SpeechLanguage
    let target: OutputLanguage
}

/// 推理结果跨线程传回来的载体（全部是 Sendable 值）。
private struct TranslationOutput: Sendable {
    let text: String
    let metrics: String
    let latencyMS: Int
    let generation: Int
    /// 这条译文对应的原文（用于「上一句」搬移与诊断）
    let sourceText: String
    /// 清理后是否还有实际内容（纯标点/符号/空白 → false，结果整条丢弃）
    let isMeaningful: Bool
}

/// 是否包含有意义文本：去掉首尾空白，再移除标点与符号后仍非空。
/// 纯标点（「。」「、」「…」）、纯符号、纯空白都算无意义。
private func itxHasMeaningfulText(_ text: String) -> Bool {
    let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        return false
    }
    let stripped: String = trimmed
        .components(separatedBy: CharacterSet.punctuationCharacters.union(CharacterSet.symbols))
        .joined()
    return !stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

/// 模型加载结果（全部是 Sendable 值）。
private struct LoadedModelInfo: Sendable {
    let description: String
    let isLoaded: Bool
}

@MainActor
final class AppModel: ObservableObject {

    // MARK: - 对外界面状态

    @Published var inputMode: InputMode = .chinese
    @Published var target: OutputLanguage = .english
    @Published var statusText: String = "启动中…"
    @Published var isModelReady: Bool = false
    @Published var isListening: Bool = false
    @Published var transcript: String = ""
    @Published var translation: String = ""
    @Published var errorMessage: String = ""
    @Published var metrics: String = ""
    @Published var level: Double = 0
    @Published var modelName: String = ""
    @Published var supportedLocalesText: String = ""
    /// 当前系统为语音识别分配（占用）的 locale 列表（规范化标识符排序，如 ar-SA, en-US, zh-CN）
    @Published var reservedLocales: [String] = []
    /// 系统允许同时占用的语音识别语言上限（iPadOS 26 一般为 5）
    @Published var maximumReservedLocales: Int = 0
    /// 识别启动因占用语言达到上限失败时，在错误横幅右侧显示一键清除按钮
    @Published var showReleaseLocalesAction: Bool = false
    /// 正在执行释放非中/英识别语言
    @Published var isReleasingLocales: Bool = false
    /// 释放识别语言后的简短结果反馈（供 ⓘ 面板就地显示）
    @Published var localeReleaseFeedback: String = ""
    @Published private(set) var isImportingServerModel = false
    @Published var isDownloading: Bool = false
    @Published var downloadProgress: Double = 0
    /// 已下载 / 总字节数（服务器没给 Content-Length 时 total 为 0）
    @Published var downloadReceivedBytes: Int64 = 0
    @Published var downloadTotalBytes: Int64 = 0
    @Published var lastLatencyMS: Int = 0

    /// 实验开关：自动模式同时跑中英双识别器（默认关；单中文识别器实测更好）
    @Published var dualRecognizer: Bool = false
    /// 当前识别引擎名（SpeechAnalyzer / SFSpeechRecognizer（降级）），来自 ASRFactory
    @Published var asrEngineName: String = ""

    /// Documents 里可用的 .gguf 模型列表（ⓘ 面板里切换）
    @Published var models: [ModelEntry] = []
    /// 当前选中/正在使用的模型文件名
    @Published var currentModelName: String = ""

    /// 当前这句译文的原文（上一句搬移时用到）
    @Published var sourceText: String = ""
    /// 当前这句（正在说 / 刚翻译）的原文：原文行只显示这一段，不累积整场
    @Published var currentSource: String = ""
    /// 正在说话（未定稿）的实时文本：显示在 metrics 行下面，不占「当前句原文」的位置
    @Published var livePartial: String = ""
    /// 上一句译文（连续字幕：上方同字号灰色）
    @Published var previousTranslation: String = ""
    /// 上一句原文（连续字幕：上方更小一号灰色）
    @Published var previousSource: String = ""

    // MARK: 翻译需求（ⓘ → 翻译需求）

    /// 用户在「翻译需求」二级页面里选/写的内容原文（可能含换行；空 = 不额外要求）。
    /// 只影响下一次进队列的翻译：进 prompt 的约束 = 每行渲染成 `【注意】…`（见 PromptBuilder）。
    @Published var translationInstruction: String = ""
    /// 「保存这次的需求，下次默认使用」是否勾选；只有勾选才写 UserDefaults。
    /// 不勾选时退出 App 即丢弃（下次启动回到默认）——对应 issue #4 的要求。
    @Published var saveInstruction: Bool = false

    // 过程状态（界面用于隐藏/显示加载卡片与“翻译中”指示）
    @Published var isLoadingModel: Bool = true
    @Published var isTranslating: Bool = false

    // MARK: 实验功能：局域网 llama.cpp 服务 / 防烧屏 / 设备状态

    let lanServer: LANServerManager = LANServerManager()
    lazy var longRunDiagnostics: LongRunDiagnostics = LongRunDiagnostics()

    /// OLED 防烧屏纯黑遮罩是否激活
    @Published var isBurnInGuardActive: Bool = false
    /// 进入防烧屏模式时是否自动将屏幕亮度调至最低（退出自动恢复）
    @Published var burnInDimBrightness: Bool = true

    // MARK: - 私有状态

    private let translator: LlamaTranslator = LlamaTranslator()
    private var asr: (any ASREngine)?

    /// 已经定稿的转写文本；实时 partial 拼在它后面显示
    private var finalizedTranscript: String = ""

    /// 电平自适应归一化用的慢衰减峰值（安静后慢慢回落，约 2 秒半衰）
    private var levelPeak: Double = 0.45

    /// 自动模式配对：localeID -> 该识别器给出的 final（每路保留一条）
    private var pendingFinals: [String: String] = [:]
    /// 本批第一条 final 的到达时间；flushDeadline 由此 +1.2s 得出，不随新 final 重置
    private var pendingFirstArrival: Date?
    /// 本批配对的截止时间（两路没到齐时到点强制 flush）
    private var flushDeadline: Date?
    private var flushScheduled: Bool = false
    private var flushTask: Task<Void, Never>?
    private var flushToken: Int = 0
    /// 本次聆听实际启动的识别器 locale（只有 1 路时不需要等另一路）
    private var activeLocaleIDs: Set<String> = []
    /// 状态栏临时提示（丢弃幻觉等）的 token，防止旧提示的清空任务串台
    private var statusNoticeToken: Int = 0
    /// 临时提示预计消失的时间；翻译完成时不要用「就绪」提前盖掉提示
    private var statusNoticeUntil: Date?

    /// 翻译任务。数组只放“排队中”的任务，正在跑的那条在 pump 里被取走。
    private static let maxQueuedJobs: Int = 3
    private var jobs: [TranslationJob] = []
    private var isPumping: Bool = false

    /// 清空时自增，让在途的模型加载/翻译结果作废
    private var generation: Int = 0
    private var isLoadingTask: Bool = false
    @Published private(set) var isStartingListening: Bool = false
    private var isSwitchingModel: Bool = false
    /// 当前加载的模型文件名（用于 refreshModels 判断选中项）
    private var loadedModelFileName: String = ""
    /// 每次开始聆听自增，用来丢弃上一次会话迟到的 ASR 事件
    private var sessionToken: Int = 0
    /// 电平 UI 节流时间戳（长程运行时降低 SwiftUI 重绘开销与发热）
    private var lastLevelUpdateAt: TimeInterval = 0
    /// 音频会话中断监听 token
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var isStoppingListening = false
    private var displayActive = false
    private var idleDeadline = ContinuousClock.now
    private var idleTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    /// 长程对话转写缓存上限（字符数），防止数小时会议导致内存与重排开销无限增长
    private static let maxTranscriptChars: Int = 4000

    init() {
        lanServer.onPauseMainTranslator = { [weak self] in
            guard let self = self else { return }
            if self.isListening {
                await self.stopListening()
            }
            self.generation += 1
            self.jobs.removeAll()
            self.isModelReady = false
            self.statusText = "局域网服务占用模型中"
            let translatorRef = self.translator
            await Task.detached {
                translatorRef.unload()
            }.value
        }
        lanServer.onResumeMainTranslator = { [weak self] in
            guard let self = self else { return }
            self.updateIdleTimer()
            self.loadModelIfNeeded()
        }
        lanServer.onAutoEnterBurnIn = { [weak self] in
            self?.enterBurnInGuard()
        }
        lanServer.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        // @Published 在属性写入前通知订阅者，使用新值，避免读到上一次运行状态。
        lanServer.$isRunning.combineLatest(lanServer.$isStarting)
            .sink { [weak self] running, starting in
                self?.updateIdleTimer(serverActive: running || starting)
            }
            .store(in: &cancellables)
        registerAudioSessionObservers()
    }

    deinit {
        idleTask?.cancel()
        for token in audioSessionObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - 防烧屏与常亮管理

    func enterBurnInGuard() {
        isBurnInGuardActive = true
        updateIdleTimer()
    }

    func exitBurnInGuard() {
        isBurnInGuardActive = false
        noteInput()
        updateIdleTimer()
    }

    func setDisplayActive(_ active: Bool) {
        displayActive = active
        itx_pause_translation(active ? 0 : 1)
        if active {
            noteInput()
            pump()
        } else {
            idleTask?.cancel()
            idleTask = nil
            updateIdleTimer()
        }
    }

    func pauseListeningInBackground() {
        guard isListening else { return }
        Task { @MainActor [weak self] in
            await self?.stopListening()
        }
    }

    // 每次有效输入只延后截止时间。静音电平、遥测和页面微移都不续期。
    func noteInput() {
        guard displayActive else { return }
        idleDeadline = .now + .seconds(300)
        guard idleTask == nil else { return }
        updateIdleTimer()
        idleTask = Task { @MainActor [weak self] in
            while let deadline = self?.idleDeadline, deadline > .now {
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            }
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.idleTask = nil
            self.updateIdleTimer()
            if self.isListening { await self.stopListening() }
        }
    }

    private func updateIdleTimer(serverActive: Bool? = nil) {
        let hosting = serverActive ?? (lanServer.isRunning || lanServer.isStarting)
        UIApplication.shared.isIdleTimerDisabled = displayActive &&
            (isBurnInGuardActive || hosting || idleDeadline > .now)
    }

    var burnInStatusLine: String {
        if lanServer.isRunning {
            return "局域网服务运行中 · \(lanServer.baseURLString)"
        }
        if isListening {
            return "语音翻译聆听中（\(asrEngineName.isEmpty ? "本地" : asrEngineName)）"
        }
        return "OLED 防烧屏待机中"
    }

    var burnInDetailLine: String {
        if lanServer.isRunning {
            let req = "请求 \(lanServer.totalRequests)（进行中 \(lanServer.activeRequests)）"
            return "\(lanServer.activeModelName) · Metal · \(lanServer.activeContextLength / 1024)K · \(req)"
        }
        if !translation.isEmpty {
            return String(translation.prefix(48))
        }
        return "热状态：\(longRunDiagnostics.thermalStateText) · 内存 \(longRunDiagnostics.availableMemoryText)"
    }

    private func registerAudioSessionObservers() {
        let nc = NotificationCenter.default
        audioSessionObservers.append(
            nc.addObserver(forName: AVAudioSession.interruptionNotification,
                           object: AVAudioSession.sharedInstance(),
                           queue: .main) { [weak self] notification in
                guard let userInfo = notification.userInfo,
                      let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self = self, self.isListening else { return }
                    if type == .began {
                        await self.stopListening()
                        self.showStatusNotice("录音被系统音频打断，已安全暂停聆听", duration: 5.0)
                    }
                }
            }
        )
        audioSessionObservers.append(
            nc.addObserver(forName: AVAudioSession.routeChangeNotification,
                           object: AVAudioSession.sharedInstance(),
                           queue: .main) { [weak self] notification in
                guard let userInfo = notification.userInfo,
                      let rawReason = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else {
                    return
                }
                if reason == .oldDeviceUnavailable {
                    Task { @MainActor [weak self] in
                        guard let self = self, self.isListening else { return }
                        await self.stopListening()
                        self.showStatusNotice("音频输入设备已断开，已停止聆听", duration: 4.0)
                    }
                }
            }
        )
    }

    // MARK: - 启动

    /// 请求麦克风权限 → 找模型并加载 → 读取系统语音识别支持的语言。
    func bootstrap() async {
        // 恢复「翻译需求」：只有上次勾了保存才有；否则默认空（issue #4 的「每次退出清空」）
        loadSavedInstruction()

        // 启动时先弹一次系统麦克风授权；真正点“开始聆听”时还会再校验一次
        _ = await AppModel.requestMicPermission()

        refreshModels()
        loadModelIfNeeded()
        supportedLocalesText = await AppModel.loadSupportedLocalesText()
        await refreshReservedSpeechLocales()
    }

    /// 找模型并异步加载。找不到就把状态留在“未找到模型，请下载或导入”。
    func loadModelIfNeeded() {
        guard !isModelReady, !isLoadingTask else { return }

        guard let modelURL = ModelStore.locateModel() else {
            isLoadingModel = false
            isModelReady = false
            loadedModelFileName = ""
            statusText = "未找到模型，请下载或导入"
            refreshModels()
            return
        }

        isLoadingTask = true
        isLoadingModel = true
        statusText = "正在加载模型…"

        let path: String = modelURL.path
        let fileName: String = modelURL.lastPathComponent
        let translator: LlamaTranslator = self.translator
        let currentGeneration: Int = generation

        let task: Task<LoadedModelInfo, Error> = Task.detached {
            try translator.load(modelPath: path)
            return LoadedModelInfo(description: translator.modelDescription,
                                   isLoaded: translator.isLoaded)
        }

        Task { @MainActor in
            do {
                let info: LoadedModelInfo = try await task.value
                guard currentGeneration == self.generation else {
                    self.isLoadingTask = false
                    self.isLoadingModel = false
                    return
                }
                self.modelName = info.description
                self.isModelReady = info.isLoaded
                self.isLoadingTask = false
                self.isLoadingModel = false
                if info.isLoaded {
                    self.loadedModelFileName = fileName
                    // 优先用户选中的模型名（下载/切换都会写 UserDefaults），否则用刚找到的文件名
                    self.currentModelName = ModelStore.selectedModelName() ?? fileName
                    self.refreshModels()
                    self.clearError()
                    self.statusText = "就绪"
                } else {
                    self.statusText = "模型加载失败"
                    self.setError("模型加载失败：未能建立推理上下文。")
                }
            } catch {
                guard currentGeneration == self.generation else {
                    self.isLoadingTask = false
                    self.isLoadingModel = false
                    return
                }
                self.isModelReady = false
                self.isLoadingTask = false
                self.isLoadingModel = false
                self.statusText = "模型加载失败"
                self.setError("模型加载失败：" + error.localizedDescription)
            }
        }
    }

    /// 重新扫描 Documents 里的 .gguf 列表，并同步「当前选中的模型名」。
    func refreshModels() {
        models = ModelStore.listModels()
        let names: Set<String> = Set(models.map { $0.name })
        if let selected = ModelStore.selectedModelName(), names.contains(selected) {
            currentModelName = selected
        } else if !loadedModelFileName.isEmpty, names.contains(loadedModelFileName) {
            currentModelName = loadedModelFileName
        } else if let first = models.first {
            currentModelName = first.name
        } else {
            currentModelName = ""
        }
    }

    /// 切换当前模型：卸载旧模型 → 选中新文件 → 重新加载。
    /// 切换期间 statusText 显示「正在加载模型…」，加载完成由 loadModelIfNeeded 更新。
    func switchModel(to name: String, forceReload: Bool = false) {
        guard !lanServer.isBusy, !isImportingServerModel else {
            showStatusNotice("请先停止局域网服务或等待模型导入完成", duration: 4)
            return
        }
        guard !name.isEmpty, !isSwitchingModel, !isLoadingTask, !isDownloading, !isListening else { return }
        if !forceReload, name == currentModelName, isModelReady {
            return
        }
        isSwitchingModel = true
        isModelReady = false
        isLoadingModel = true
        clearError()
        statusText = "正在加载模型…"
        currentModelName = name
        generation += 1
        jobs.removeAll()
        ModelStore.selectModel(name: name)

        let translator: LlamaTranslator = self.translator
        Task { @MainActor in
            let unloadTask: Task<Void, Never> = Task.detached {
                translator.unload()
            }
            await unloadTask.value
            self.isSwitchingModel = false
            self.loadModelIfNeeded()
        }
    }

    /// 用户把 .gguf 放进 Documents 之后手动重新扫描。
    func rescanModel() {
        guard !lanServer.isBusy, !isImportingServerModel else {
            showStatusNotice("请先停止局域网服务或等待模型导入完成", duration: 4)
            return
        }
        guard !isModelReady, !isLoadingTask else { return }
        refreshModels()
        isLoadingModel = true
        loadModelIfNeeded()
    }

    /// 请求麦克风权限（AVAudioSession 包一层 async）。
    static func requestMicPermission() async -> Bool {
        let session: AVAudioSession = AVAudioSession.sharedInstance()
        let granted: Bool = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            session.requestRecordPermission { (allowed: Bool) in
                continuation.resume(returning: allowed)
            }
        }
        return granted
    }

    /// 读取系统语音识别支持的语言列表，用“、”拼起来给界面用。
    private static func loadSupportedLocalesText() async -> String {
        if #available(iOS 26.0, *) {
            let locales: [Locale] = await SpeechTranscriber.supportedLocales
            if locales.isEmpty {
                return "本机不支持系统语音识别（或尚未安装语音资源）"
            }
            var identifiers: [String] = []
            identifiers.reserveCapacity(locales.count)
            for locale in locales {
                identifiers.append(locale.identifier.replacingOccurrences(of: "_", with: "-"))
            }
            identifiers.sort()
            return identifiers.joined(separator: "、")
        }
        return "需要 iPadOS 26 及以上才支持系统语音识别"
    }

    // MARK: - 麦克风开始 / 停止

    func toggleListening() {
        if isListening {
            Task { @MainActor in
                await self.stopListening()
            }
            return
        }
        if isDownloading {
            setError("模型正在下载，请稍候再试。")
            return
        }
        guard isModelReady else {
            setError("模型未就绪：请先下载或导入模型。")
            return
        }
        Task { @MainActor in
            await self.startListening()
        }
    }

    private func startListening() async {
        guard !isListening, !isStartingListening else { return }
        isStartingListening = true
        defer { isStartingListening = false }

        let granted: Bool = await AppModel.requestMicPermission()
        guard granted else {
            setError("麦克风权限未开启：请到 设置 → 隐私与安全性 → 麦克风 中允许本 App。")
            return
        }
        guard isModelReady else {
            setError("模型未就绪：请先下载或导入模型。")
            return
        }

        // 新的一轮聆听：清掉上一轮的实时转写，保留上一条译文方便对照
        finalizedTranscript = ""
        transcript = ""
        pendingFinals.removeAll()
        pendingFirstArrival = nil
        flushDeadline = nil
        flushTask?.cancel()
        flushTask = nil
        flushScheduled = false
        flushToken += 1
        statusNoticeToken += 1
        statusNoticeUntil = nil
        clearError()

        // 优先 iOS 26 的 SpeechAnalyzer；硬件/资源不支持时自动降级到 SFSpeechRecognizer（设备端）
        let factoryResult: (engine: any ASREngine, name: String) = ASRFactory.make()
        asr = factoryResult.engine
        asrEngineName = factoryResult.name

        guard let engine = asr else {
            setError("语音识别组件初始化失败。")
            return
        }

        // 自动模式：默认只跑中文识别器（中英混说时英文词也能被它捕捉，实测比双路更稳）；
        // 只有打开 dualRecognizer 实验开关后才同时跑 zh + en 两路。
        var localeIDs: [String] = inputMode.localeIDs
        if inputMode == .auto && !dualRecognizer {
            localeIDs = [SpeechLanguage.chinese.localeID]
        }
        if factoryResult.name.contains("降级") && localeIDs.count > 1 {
            // 降级后端只有一路识别，自动模式退化为默认中文（英文词仍能被中文识别器捕捉）
            localeIDs = [localeIDs[0]]
        }
        activeLocaleIDs = Set(localeIDs)

        sessionToken += 1
        let token: Int = sessionToken
        statusText = "正在启动语音识别…"
        do {
            try await engine.start(localeIDs: localeIDs) { [weak self] (event: ASREvent) in
                Task { @MainActor in
                    guard let self = self else { return }
                    guard token == self.sessionToken else { return }
                    self.handle(event)
                }
            }
            isListening = true
            noteInput()
            if UIApplication.shared.applicationState == .background {
                await stopListening()
                return
            }
            level = 0
            statusText = "聆听中…（" + asrEngineName + "）"
            updateIdleTimer()
            Task { @MainActor [weak self] in
                await self?.refreshReservedSpeechLocales()
            }
        } catch {
            asr = nil
            isListening = false
            updateIdleTimer()
            await handleSpeechStartError(error)
            statusText = isModelReady ? "就绪" : statusText
        }
    }

    func stopListening() async {
        guard !isStoppingListening, isListening || asr != nil else { return }
        isStoppingListening = true
        defer { isStoppingListening = false }

        if let engine = asr {
            await engine.stop()
        }
        asr = nil
        isListening = false
        level = 0
        levelPeak = 0.45
        livePartial = ""
        updateIdleTimer()
        statusNoticeToken += 1
        statusNoticeUntil = nil

        if isTranslating {
            statusText = "翻译中…"
        } else {
            statusText = isModelReady ? "就绪" : statusText
        }

        // 自动模式下把还没配对的 final 补翻译掉（可能在这里再显示“已丢弃…”提示）
        if inputMode == .auto {
            flushFinals()
        }
    }

    // MARK: - ASR 事件

    @MainActor
    private func handle(_ event: ASREvent) {
        switch event {
        case let .partial(_, text):
            var combined: String = finalizedTranscript
            let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                // 实时 partial 只进「正在听」区，不占「当前句原文」的位置；纯标点不显示
                livePartial = itxHasMeaningfulText(trimmed) ? trimmed : ""
                if !combined.isEmpty {
                    combined += " "
                }
                combined += trimmed
            }
            if isListening && !isStoppingListening && combined != transcript && itxHasMeaningfulText(trimmed) { noteInput() }
            transcript = combined

        case let .final(localeID, text):
            if isListening && !isStoppingListening && itxHasMeaningfulText(text) { noteInput() }
            handleFinal(localeID: localeID, text: text)

        case let .level(value):
            // 防烧屏黑屏模式下跳过高频电平 UI 刷新；正常模式下节流至 ~10 Hz 降低长程发热
            if isBurnInGuardActive { return }
            let nowTS: TimeInterval = ProcessInfo.processInfo.systemUptime
            if nowTS - lastLevelUpdateAt < 0.09 { return }
            lastLevelUpdateAt = nowTS
            // 自适应归一化：宽范围 dB 原始值 + 慢衰减峰值，正常说话大半格、喊叫接近满格
            let rms: Double = Double(max(value, 0.000001))
            let db: Double = 20.0 * log10(rms)
            let raw: Double = min(1.0, max(0.0, (db + 55.0) / 50.0))
            levelPeak = max(raw, levelPeak * 0.995)
            let normalized: Double = min(1.0, raw / max(levelPeak, 0.45))
            level = max(normalized, level * 0.80)

        case let .error(message):
            handleSpeechErrorMessage(message)
        }
    }

    private func handleFinal(localeID: String, text: String) {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if inputMode == .auto {
            // 同一路识别器在上一批还没配对完又来了一条：先把上一批 flush 掉，
            // 避免待配对那句被新的一句覆盖丢失。
            if pendingFinals[localeID] != nil {
                flushFinals()
            }

            // 自动模式：先攒起来配对，不要立刻进原文区 / 翻译队列
            if pendingFinals.isEmpty || flushDeadline == nil {
                let now: Date = Date()
                if pendingFirstArrival == nil {
                    pendingFirstArrival = now
                }
                if flushDeadline == nil {
                    let firstArrival: Date = pendingFirstArrival ?? now
                    flushDeadline = firstArrival.addingTimeInterval(AppModel.pairingWindowSeconds)
                }
            }
            pendingFinals[localeID] = trimmed

            let pendingLocales: Set<String> = Set(pendingFinals.keys)
            if activeLocaleIDs.count <= 1 || activeLocaleIDs.isSubset(of: pendingLocales) {
                // 只有一路识别器（默认）或两路都到齐 → 不需要再等
                flushFinals()
            } else {
                scheduleFlushAtDeadline()
            }
        } else {
            // 手动模式：不配对，直接追加原文并翻译；纯标点/符号句直接丢弃
            guard itxHasMeaningfulText(trimmed) else {
                livePartial = ""
                return
            }
            // 手动模式：源语言就是用户选的那个（日/韩/法/德/西 也走这里）
            let source: SpeechLanguage = inputMode.speechLanguage ?? SpeechLanguage.detect(from: trimmed)
            currentSource = trimmed
            livePartial = ""
            appendFinalToTranscript(trimmed, source: source)
            enqueue(text: trimmed, source: source)
        }
    }

    /// 两路识别器时等待另一路 final 的窗口；到点还没到齐就强制 flush。
    /// 0.7s：再等下去用户会觉得"说完了怎么还不收句"（issue #2）。
    private static let pairingWindowSeconds: TimeInterval = 0.7

    /// 两路还没到齐时，按本批 flushDeadline 排一次定时 flush。
    /// flushDeadline 由本批第一条 final 决定，后续 final 不会重置它。
    private func scheduleFlushAtDeadline() {
        guard !flushScheduled else { return }
        flushScheduled = true
        flushToken += 1
        let token: Int = flushToken
        let deadline: Date = flushDeadline ?? Date().addingTimeInterval(AppModel.pairingWindowSeconds)
        let interval: TimeInterval = max(0.0, deadline.timeIntervalSinceNow)
        let nanos: UInt64 = UInt64(interval * 1_000_000_000.0)
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard let self = self else { return }
            guard !Task.isCancelled else { return }
            guard token == self.flushToken else { return }
            self.flushFinals()
        }
    }

    /// 自动模式配对：从 pendingFinals 里挑一条，其余整条丢弃（不进原文区、也不翻译）。
    private func flushFinals() {
        flushScheduled = false
        flushToken += 1
        flushTask?.cancel()
        flushTask = nil
        pendingFirstArrival = nil
        flushDeadline = nil

        let entries: [String: String] = pendingFinals
        pendingFinals.removeAll()
        guard !entries.isEmpty else { return }

        // 选中前先过滤：纯标点/符号/空白句整句丢弃（不翻译、不更新原文）
        let meaningfulEntries: [String: String] = entries.filter { itxHasMeaningfulText($0.value) }
        guard !meaningfulEntries.isEmpty else {
            livePartial = ""
            return
        }

        var chosenLocaleID: String?
        var chosenText: String?

        // 1) 中文识别器且文本里确实有汉字 → 选它
        for (localeID, text) in meaningfulEntries {
            if SpeechLanguage.from(localeID: localeID) == .chinese,
               AppModel.containsHan(text) {
                chosenLocaleID = localeID
                chosenText = text
                break
            }
        }

        // 2) 英文识别器、含拉丁字母且没有汉字 → 选它
        if chosenText == nil {
            for (localeID, text) in meaningfulEntries {
                if SpeechLanguage.from(localeID: localeID) == .english,
                   AppModel.containsLatinLetter(text),
                   !AppModel.containsHan(text) {
                    chosenLocaleID = localeID
                    chosenText = text
                    break
                }
            }
        }

        // 3) 都不满足 → 取最长的一条
        if chosenText == nil {
            var longest: (localeID: String, text: String)?
            for (localeID, text) in meaningfulEntries {
                if longest == nil || text.count > (longest?.text.count ?? 0) {
                    longest = (localeID: localeID, text: text)
                }
            }
            if let best = longest {
                chosenLocaleID = best.localeID
                chosenText = best.text
            }
        }

        // 未选中的识别器结果整条丢弃，并在状态栏留一句可诊断的痕迹
        var discardNotice: String?
        for (localeID, text) in meaningfulEntries {
            if let chosen = chosenLocaleID, localeID == chosen { continue }
            let isChinesePath: Bool = SpeechLanguage.from(localeID: localeID) == .chinese
            let kind: String = isChinesePath ? "中文识别结果" : "英文幻觉"
            let preview: String = String(text.prefix(20)).replacingOccurrences(of: "\n", with: " ")
            if discardNotice == nil {
                discardNotice = "已丢弃" + kind + "：" + preview
            }
        }

        guard let text = chosenText, !text.isEmpty else { return }

        // 自动模式：源语言以选中文本本身判定（中文识别器路径里也可能是一整句英文）；
        // 手动模式不会走到这里（见 handleFinal 的 else 分支）。
        let source: SpeechLanguage = SpeechLanguage.detect(from: text)
        // 选中这一条：它既是原文行当前显示，也是这条翻译 job 的原文
        currentSource = text
        livePartial = ""
        appendFinalToTranscript(text, source: source)
        enqueue(text: text, source: source)

        if let notice = discardNotice {
            showStatusNotice(notice)
        }
    }

    /// 把定稿文本追加到原文区。英文片段之间 / 中英边界补空格，避免粘连。
    private func appendFinalToTranscript(_ text: String, source: SpeechLanguage) {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if finalizedTranscript.isEmpty {
            finalizedTranscript = trimmed
        } else {
            var needsSpace: Bool = false
            if source != .chinese && source != .japanese {
                needsSpace = true
            } else if let lastScalar = finalizedTranscript.unicodeScalars.last,
                      AppModel.isLatinLetter(lastScalar) {
                needsSpace = true
            }
            finalizedTranscript += (needsSpace ? " " : "") + trimmed
        }
        // 审计修复：限制长程会话的累计转写长度，防止数小时会议导致内存与 SwiftUI 布局退化
        if finalizedTranscript.count > AppModel.maxTranscriptChars {
            finalizedTranscript = String(finalizedTranscript.suffix(AppModel.maxTranscriptChars))
        }
        transcript = finalizedTranscript
    }

    /// 状态栏临时提示（如“已丢弃英文幻觉：…”），duration 秒后恢复常规状态文字。
    private func showStatusNotice(_ text: String, duration: TimeInterval = 3.0) {
        statusNoticeToken += 1
        let token: Int = statusNoticeToken
        statusNoticeUntil = Date().addingTimeInterval(duration)
        statusText = text
        let nanos: UInt64 = UInt64(duration * 1_000_000_000.0)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard let self = self else { return }
            guard !Task.isCancelled else { return }
            guard token == self.statusNoticeToken else { return }
            self.statusNoticeUntil = nil
            self.statusText = self.restingStatusText()
        }
    }

    /// 提示消失、或从「已自动切换为…」这类临时文案回落后，应恢复的状态文字。
    private func restingStatusText() -> String {
        if isListening {
            if asrEngineName.isEmpty {
                return "聆听中…"
            }
            return "聆听中…（" + asrEngineName + "）"
        }
        if isTranslating {
            return "翻译中…"
        }
        if isModelReady {
            return "就绪"
        }
        return statusText
    }

    private static func isLatinLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A:
            return true
        default:
            return false
        }
    }

    private static func containsHan(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where SpeechLanguage.isHan(scalar) {
            return true
        }
        return false
    }

    private static func containsLatinLetter(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where AppModel.isLatinLetter(scalar) {
            return true
        }
        return false
    }

    // MARK: - 翻译队列

    private func enqueue(text: String, source: SpeechLanguage) {
        let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard isModelReady else {
            setError("模型未就绪，无法翻译。")
            return
        }

        // 目标语言和源语言撞了 → 换成默认的另一种（中文 ⇄ 英文；其它源语言默认翻中文）
        var actualTarget: OutputLanguage = target
        if let targetSpeechLanguage = target.speechLanguage,
           targetSpeechLanguage == source {
            let corrected: OutputLanguage = source.counterpart.outputLanguage
            actualTarget = corrected
            target = corrected
            statusText = "已自动切换为 " + corrected.displayName
        }

        // 丢最旧、保最新，队列最多 3 条
        if jobs.count >= AppModel.maxQueuedJobs {
            jobs.removeFirst()
        }
        jobs.append(TranslationJob(text: trimmed, source: source, target: actualTarget))
        pump()
    }

    /// 串行消费队列：一次只跑一条推理，跑完再 pump 下一条。
    private func pump() {
        guard displayActive, !isPumping, !jobs.isEmpty, isModelReady else { return }

        let job: TranslationJob = jobs.removeFirst()
        isPumping = true
        isTranslating = true
        let currentGeneration: Int = generation

        let translator: LlamaTranslator = self.translator
        // 翻译需求在「取任务」这一刻快照下来：之后用户改了需求，不影响已在跑的这句。
        let prompt: String = PromptBuilder.full(text: job.text, source: job.source, target: job.target,
                                                instruction: self.activeInstruction)
        let jobSourceText: String = job.text
        let maxTokens: Int32 = 192

        let task: Task<TranslationOutput, Error> = Task.detached {
            let output: (text: String, timing: LlamaTiming) = try translator.translate(prompt: prompt,
                                                                                     maxTokens: maxTokens)
            let cleaned: String = PromptBuilder.clean(output.text)
            let summary: String = output.timing.summary
            let latency: Int = Int(output.timing.promptMS) + Int(output.timing.genMS)
            return TranslationOutput(text: cleaned,
                                     metrics: summary,
                                     latencyMS: latency,
                                     generation: currentGeneration,
                                     sourceText: jobSourceText,
                                     isMeaningful: itxHasMeaningfulText(cleaned))
        }

        Task { @MainActor in
            do {
                let result: TranslationOutput = try await task.value
                if result.generation == self.generation, result.isMeaningful {
                    // 连续字幕：先把当前这句搬到「上一句」，再落新的
                    if !self.translation.isEmpty {
                        self.previousTranslation = self.translation
                        // sourceText 只在上一次译文落地时写过，正好是上一句译文对应的原文
                        self.previousSource = self.sourceText
                    }
                    self.translation = result.text
                    self.sourceText = result.sourceText
                    // 原句显示与这条译文配对；用户若已在说下一句，后续 partial 会再刷新它
                    self.currentSource = result.sourceText
                    self.metrics = result.metrics
                    self.lastLatencyMS = result.latencyMS
                }
            } catch is CancellationError {
                // 保留被打断的这句，若队列已满则沿用丢最旧的规则。
                if currentGeneration == self.generation, self.jobs.count < AppModel.maxQueuedJobs {
                    self.jobs.insert(job, at: 0)
                }
            } catch {
                if currentGeneration == self.generation {
                    self.setError("翻译失败：" + error.localizedDescription)
                }
            }
            self.isPumping = false
            self.isTranslating = false
            if !self.isListening, self.isModelReady {
                if self.statusNoticeUntil == nil {
                    self.statusText = "就绪"
                }
            }
            self.pump()
        }
    }

    // MARK: - 模型下载 / 导入

    /// 下载指定模型（urlString 由界面传入，一般用 candidates 版本以获得多源回退）。
    func downloadModel(from urlString: String) {
        downloadModel(candidates: [urlString])
    }

    /// 多源下载：按顺序尝试 ModelScope → hf-mirror → HuggingFace，任一成功即可。
    func downloadModel(candidates: [String]) {
        guard !lanServer.isBusy, !isImportingServerModel else {
            showStatusNotice("请先停止局域网服务或等待模型导入完成", duration: 4)
            return
        }
        guard !isDownloading, !isListening else { return }
        guard !candidates.isEmpty else { return }
        isDownloading = true
        downloadProgress = 0
        downloadReceivedBytes = 0
        downloadTotalBytes = 0
        clearError()
        statusText = "正在下载模型…"

        Task { @MainActor in
            do {
                let savedURL: URL = try await ModelStore.downloadModel(
                    candidates: candidates,
                    progress: { [weak self] (fraction: Double) in
                        Task { @MainActor in
                            self?.downloadProgress = min(max(fraction, 0.0), 1.0)
                        }
                    },
                    bytes: { [weak self] (received: Int64, total: Int64) in
                        Task { @MainActor in
                            self?.downloadReceivedBytes = received
                            self?.downloadTotalBytes = total
                            if total > 0 {
                                self?.downloadProgress = min(max(Double(received) / Double(total), 0.0), 1.0)
                            }
                        }
                    }
                )
                let savedName: String = savedURL.lastPathComponent
                self.downloadProgress = 1.0
                self.isDownloading = false
                self.statusText = "模型下载完成，正在加载…"
                ModelStore.selectModel(name: savedName)
                self.currentModelName = savedName
                self.refreshModels()
                if self.isModelReady {
                    self.switchModel(to: savedName, forceReload: true)
                } else {
                    self.isLoadingModel = true
                    self.loadModelIfNeeded()
                }
            } catch {
                self.isDownloading = false
                self.statusText = "模型下载失败"
                self.setError("模型下载失败：" + error.localizedDescription)
            }
        }
    }

    /// 兼容旧调用：默认下载 Q4_K_M（多源回退）。
    func downloadModel() {
        downloadModel(candidates: ModelStore.q4DownloadCandidates)
    }

    /// 文件选择器拿到的 URL 直接交给 ModelStore（安全作用域访问由它处理）。
    func importModel(url: URL) {
        guard !lanServer.isBusy, !isImportingServerModel else {
            showStatusNotice("请先停止局域网服务或等待模型导入完成", duration: 4)
            return
        }
        guard !isDownloading, !isLoadingTask, !isListening else { return }
        clearError()
        statusText = "正在导入模型…"
        isLoadingModel = true
        let sourceURL: URL = url

        Task { @MainActor in
            do {
                let task: Task<URL, Error> = Task.detached {
                    return try ModelStore.importModel(from: sourceURL)
                }
                let importedURL: URL = try await task.value
                let importedName: String = importedURL.lastPathComponent
                ModelStore.selectModel(name: importedName)
                self.currentModelName = importedName
                self.refreshModels()
                if self.isModelReady {
                    self.switchModel(to: importedName, forceReload: true)
                } else {
                    self.isLoadingModel = true
                    self.loadModelIfNeeded()
                }
            } catch {
                self.isLoadingModel = false
                self.statusText = "模型导入失败"
                self.setError("模型导入失败：" + error.localizedDescription)
            }
        }
    }

    /// 供「实验功能 → 局域网服务」导入任意 GGUF（如 4B/8B）：拷贝到独立子目录并选中给 server，不覆盖翻译模型。
    func importModelForServer(url: URL) {
        guard !isDownloading, !isLoadingModel, !lanServer.isBusy, !isImportingServerModel else { return }
        isImportingServerModel = true
        let sourceURL: URL = url
        lanServer.errorMessage = ""
        lanServer.statusText = "正在导入 GGUF…"
        Task { @MainActor in
            defer { self.isImportingServerModel = false }
            do {
                let importedName = try await Task.detached {
                    try ModelStore.importServerModel(from: sourceURL)
                }.value
                self.lanServer.availableModels = ModelStore.listServerModels()
                self.lanServer.selectedModelName = importedName
                self.lanServer.savePreferences()
                self.lanServer.statusText = "已导入：\(importedName)"
            } catch {
                self.lanServer.errorMessage = "导入 GGUF 失败：" + error.localizedDescription
                self.lanServer.statusText = "导入失败"
            }
        }
    }

    // MARK: - 语言选择

    func selectInputMode(_ mode: InputMode) {
        guard !isListening else { return }
        inputMode = mode
        if mode != .auto {
            pendingFinals.removeAll()
            pendingFirstArrival = nil
            flushDeadline = nil
            flushTask?.cancel()
            flushTask = nil
            flushScheduled = false
            flushToken += 1
        }
    }

    func selectTarget(_ language: OutputLanguage) {
        target = language
    }

    // MARK: - 翻译需求（ⓘ → 翻译需求）

    /// 真正会进 prompt 的需求（去掉首尾空白后；空字符串 = 不加约束）
    var activeInstruction: String {
        return translationInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// ⓘ 一级菜单里这一行显示的文字：只显示已选/已输入的内容
    var instructionDisplayText: String {
        let active: String = activeInstruction
        if active.isEmpty {
            return "默认（不额外要求）"
        }
        if let preset: TranslationInstructionPreset = TranslationInstructionPreset.matching(active) {
            return preset.title
        }
        let preview: String = active.replacingOccurrences(of: "\n", with: " ")
        if preview.count <= 18 {
            return "自定义：" + preview
        }
        return "自定义：" + String(preview.prefix(18)) + "…"
    }

    /// 当前文本命中的内置场景（二级页面打勾用）
    var selectedInstructionPreset: TranslationInstructionPreset? {
        return TranslationInstructionPreset.matching(activeInstruction)
    }

    /// 从 UserDefaults 恢复「已保存」的需求；没勾保存就保持空（每次启动默认清空）。
    private func loadSavedInstruction() {
        let defaults: UserDefaults = UserDefaults.standard
        let saved: Bool = defaults.bool(forKey: TranslationInstructionStore.saveKey)
        saveInstruction = saved
        if saved {
            translationInstruction = defaults.string(forKey: TranslationInstructionStore.textKey) ?? ""
        } else {
            translationInstruction = ""
        }
    }

    /// 文本编辑（自定义需求、选中场景都走这里）；「保存」开着时同步落盘。
    func updateTranslationInstruction(_ text: String) {
        translationInstruction = text
        persistInstructionIfNeeded()
    }

    /// 选中内置场景 = 把文本设成该场景的约束文本
    func selectInstructionPreset(_ preset: TranslationInstructionPreset) {
        updateTranslationInstruction(preset.instruction)
    }

    /// 清空需求（回到「默认」）
    func clearTranslationInstruction() {
        updateTranslationInstruction("")
    }

    /// 勾选 / 取消「保存这次的需求，下次默认使用」。
    /// 勾选 = 立刻写入 UserDefaults；取消 = 删掉，下次启动回到默认。
    func setSaveInstruction(_ on: Bool) {
        saveInstruction = on
        let defaults: UserDefaults = UserDefaults.standard
        if on {
            defaults.set(activeInstruction, forKey: TranslationInstructionStore.textKey)
            defaults.set(true, forKey: TranslationInstructionStore.saveKey)
        } else {
            defaults.removeObject(forKey: TranslationInstructionStore.textKey)
            defaults.removeObject(forKey: TranslationInstructionStore.saveKey)
        }
    }

    private func persistInstructionIfNeeded() {
        guard saveInstruction else { return }
        UserDefaults.standard.set(activeInstruction, forKey: TranslationInstructionStore.textKey)
    }

    // MARK: - 语音识别语言占用管理

    /// 将 Locale 规范化为连字符标识符（如 zh_CN -> zh-CN），便于展示与比对。
    private static func normalizedLocaleIdentifier(_ locale: Locale) -> String {
        return locale.identifier.replacingOccurrences(of: "_", with: "-")
    }

    /// 是否为核心识别语言（中文 zh* 或英文 en*）；释放非核心语言时保留这两类。
    private static func isCoreSpeechLocale(_ locale: Locale) -> Bool {
        let langCode: String = (locale.language.languageCode?.identifier ?? "").lowercased()
        let idLower: String = normalizedLocaleIdentifier(locale).lowercased()
        return langCode.hasPrefix("zh") || idLower.hasPrefix("zh")
            || langCode.hasPrefix("en") || idLower.hasPrefix("en")
    }

    /// 刷新当前系统为语音识别分配（占用）的 locale 列表与上限。
    func refreshReservedSpeechLocales() async {
        if #available(iOS 26.0, *) {
            let locales: [Locale] = await AssetInventory.reservedLocales
            let maxCount: Int = AssetInventory.maximumReservedLocales
            var identifiers: [String] = []
            identifiers.reserveCapacity(locales.count)
            for locale in locales {
                identifiers.append(AppModel.normalizedLocaleIdentifier(locale))
            }
            identifiers.sort()
            reservedLocales = identifiers
            maximumReservedLocales = maxCount
        } else {
            reservedLocales = []
            maximumReservedLocales = 0
        }
    }

    /// 释放除中文（zh*）和英文（en*）以外的所有已占用语音识别语言。
    func releaseNonCoreSpeechLocales() async {
        guard !isListening, !isStartingListening, !isReleasingLocales else { return }
        guard #available(iOS 26.0, *) else {
            let msg: String = "需要 iPadOS 26 及以上才支持管理识别语言占用。"
            localeReleaseFeedback = msg
            if isModelReady {
                showStatusNotice(msg, duration: 4.0)
            }
            return
        }

        isReleasingLocales = true
        defer { isReleasingLocales = false }

        let currentReserved: [Locale] = await AssetInventory.reservedLocales
        let targets: [Locale] = currentReserved.filter { !AppModel.isCoreSpeechLocale($0) }

        if targets.isEmpty {
            await refreshReservedSpeechLocales()
            clearError()
            let msg: String = "当前没有可释放的其他识别语言（仅保留中文/英文）。"
            localeReleaseFeedback = msg
            if isModelReady {
                showStatusNotice(msg, duration: 4.0)
            }
            return
        }

        var releasedIDs: [String] = []
        var failedIDs: [String] = []
        for locale in targets {
            let identifier: String = AppModel.normalizedLocaleIdentifier(locale)
            let released: Bool = await AssetInventory.release(reservedLocale: locale)
            if released {
                releasedIDs.append(identifier)
            } else {
                failedIDs.append(identifier)
            }
        }

        releasedIDs.sort()
        failedIDs.sort()

        if !releasedIDs.isEmpty {
            print("[SpeechAsset] 已释放识别语言：", releasedIDs.joined(separator: ", "))
        }
        if !failedIDs.isEmpty {
            print("[SpeechAsset] 释放失败的识别语言：", failedIDs.joined(separator: ", "))
        }

        await refreshReservedSpeechLocales()

        if failedIDs.isEmpty {
            clearError()
            let listText: String = releasedIDs.joined(separator: ", ")
            let msg: String = "已释放 \(releasedIDs.count) 个识别语言：\(listText)；现在可以重新开始聆听"
            localeReleaseFeedback = msg
            if isModelReady {
                showStatusNotice(msg, duration: 5.0)
            }
        } else if !releasedIDs.isEmpty {
            let msg: String = "已释放 \(releasedIDs.count) 个识别语言（\(releasedIDs.joined(separator: ", "))），以下释放失败：\(failedIDs.joined(separator: ", "))"
            setError(msg)
            localeReleaseFeedback = msg
            if isModelReady {
                showStatusNotice("部分识别语言释放失败", duration: 4.0)
            }
        } else {
            let msg: String = "未能释放识别语言（\(failedIDs.joined(separator: ", "))），请稍后再试或重启 App。"
            setError(msg)
            localeReleaseFeedback = msg
        }
    }

    /// 供 ⓘ 面板显示的当前占用概览（如：已占用 3/5：zh-CN, en-US, ar-SA）。
    var reservedLocalesSummary: String {
        if #available(iOS 26.0, *) {
            if maximumReservedLocales > 0 {
                let list: String = reservedLocales.isEmpty ? "无" : reservedLocales.joined(separator: ", ")
                return "已占用 \(reservedLocales.count)/\(maximumReservedLocales)：\(list)"
            }
            return "读取中…"
        }
        return "需要 iPadOS 26 及以上才支持系统语音识别"
    }

    /// 供「复制诊断」使用的当前占用文本。
    private var reservedLocalesDiagnosticText: String {
        if #available(iOS 26.0, *) {
            if maximumReservedLocales > 0 {
                let list: String = reservedLocales.isEmpty ? "无" : reservedLocales.joined(separator: ", ")
                return "\(reservedLocales.count)/\(maximumReservedLocales)（\(list)）"
            }
            return "尚未读取"
        }
        return "需要 iPadOS 26+"
    }

    private static func isTooManyAllocatedLocalesMessage(_ message: String) -> Bool {
        let lower: String = message.lowercased()
        return lower.contains("too many allocated locales")
            || lower.contains("allocated locales")
    }

    private static func isTooManyAllocatedLocalesError(_ error: Error) -> Bool {
        if #available(iOS 26.0, *) {
            let nsError: NSError = error as NSError
            if nsError.domain == SFSpeechError.errorDomain,
               nsError.code == SFSpeechError.Code.tooManyAssetLocalesAllocated.rawValue {
                return true
            }
            if let underlying: NSError = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                if underlying.domain == SFSpeechError.errorDomain,
                   underlying.code == SFSpeechError.Code.tooManyAssetLocalesAllocated.rawValue {
                    return true
                }
                if isTooManyAllocatedLocalesMessage(underlying.localizedDescription) {
                    return true
                }
            }
        }
        return isTooManyAllocatedLocalesMessage(error.localizedDescription)
    }

    private func tooManyLocalesErrorMessage() -> String {
        let maxText: String = maximumReservedLocales > 0 ? String(maximumReservedLocales) : "5"
        let listText: String = reservedLocales.isEmpty ? "暂无" : reservedLocales.joined(separator: ", ")
        return "系统语音识别语言占用已达上限（最多 \(maxText) 个，当前已占用：\(listText)）。请点右侧按钮清除中/英以外的识别语言后再试。"
    }

    private func handleSpeechStartError(_ error: Error) async {
        await refreshReservedSpeechLocales()
        if AppModel.isTooManyAllocatedLocalesError(error) {
            showReleaseLocalesAction = true
            errorMessage = tooManyLocalesErrorMessage()
        } else {
            setError("语音识别启动失败：" + error.localizedDescription)
        }
    }

    private func handleSpeechErrorMessage(_ message: String) {
        if AppModel.isTooManyAllocatedLocalesMessage(message) {
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                await self.refreshReservedSpeechLocales()
                self.showReleaseLocalesAction = true
                self.errorMessage = self.tooManyLocalesErrorMessage()
            }
        } else {
            setError(message)
        }
    }

    private func setError(_ message: String) {
        showReleaseLocalesAction = false
        errorMessage = message
    }

    // MARK: - 其它

    /// 「复制诊断」用的多行文本。
    var diagnosticReport: String {
        var lines: [String] = []
        lines.append("模型：" + (modelName.isEmpty ? "未加载" : modelName))
        lines.append("当前模型文件：" + (currentModelName.isEmpty ? "无" : currentModelName))
        lines.append("引擎：" + (asrEngineName.isEmpty ? "未启动" : asrEngineName))

        let inputText: String
        if inputMode == .auto {
            inputText = dualRecognizer ? "自动（双识别器）" : "自动（单中文识别器）"
        } else {
            inputText = inputMode.title
        }
        lines.append("输入：" + inputText)
        lines.append("输出：" + target.displayName)
        lines.append("翻译需求：" + (activeInstruction.isEmpty ? "未设置" : activeInstruction))
        lines.append("需求保存：" + (saveInstruction ? "已勾选（下次启动沿用）" : "未勾选（退出即清空）"))
        lines.append("metrics：" + (metrics.isEmpty ? "暂无" : metrics))
        lines.append("延迟：" + (lastLatencyMS > 0 ? String(lastLatencyMS) + " ms" : "暂无"))
        lines.append("错误：" + (errorMessage.isEmpty ? "无" : errorMessage))
        lines.append("支持语言：" + (supportedLocalesText.isEmpty ? "暂无" : supportedLocalesText))
        lines.append("已占用识别语言：" + reservedLocalesDiagnosticText)
        lines.append("热状态：" + longRunDiagnostics.thermalStateText)
        lines.append("剩余可用内存：" + longRunDiagnostics.availableMemoryText)
        lines.append("局域网服务：" + (lanServer.isRunning ? "运行中（" + lanServer.baseURLString + " · " + lanServer.activeModelName + " · Metal · " + String(lanServer.activeContextLength / 1024) + "K）" : "未启动"))
        lines.append("状态：" + statusText)
        return lines.joined(separator: "\n")
    }

    func clearAll() {
        generation += 1
        translation = ""
        transcript = ""
        finalizedTranscript = ""
        sourceText = ""
        currentSource = ""
        livePartial = ""
        previousTranslation = ""
        previousSource = ""
        metrics = ""
        lastLatencyMS = 0
        level = 0
        levelPeak = 0.45
        clearError()
        localeReleaseFeedback = ""
        isTranslating = false
        pendingFinals.removeAll()
        pendingFirstArrival = nil
        flushDeadline = nil
        flushTask?.cancel()
        flushTask = nil
        flushScheduled = false
        flushToken += 1
        statusNoticeToken += 1
        statusNoticeUntil = nil
        jobs.removeAll()
    }

    func clearError() {
        errorMessage = ""
        showReleaseLocalesAction = false
    }

    func reportError(_ message: String) {
        handleSpeechErrorMessage(message)
    }
}

//
//  LANServerManager.swift
//  ITXTranslate
//
//  局域网 llama.cpp HTTP 服务（实验功能）：
//  - 基于 Apple 原生 Network.framework（NWListener / NWConnection），零第三方依赖；
//  - 全程使用 Metal GPU（满血 M5 加速），配合前台 OLED 防烧屏纯黑滚动挂机使用；
//  - 支持 OpenAI Responses API（POST /v1/responses，流式 SSE 与非流式）、
//    OpenAI Chat Completions API（POST /v1/chat/completions）、
//    模型列表（GET /v1/models）与健康检查（GET /health）；
//  - 支持加载 Documents 里的任意 .gguf 模型（如 4B / 8B 思考模型）、
//    自定义上下文长度（推荐 8K–16K，最大 128K = 131072）与 Low Think token 预算控制。
//

import Combine
import Darwin
import Foundation
import Network
import UIKit

// MARK: - 思考模式

enum ServerThinkMode: String, CaseIterable, Identifiable {
    case off    = "none"
    case low    = "low"
    case medium = "medium"
    case high   = "high"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:    return "关闭思考（直出）"
        case .low:    return "Low Think（≤256 tok）"
        case .medium: return "Medium Think（≤1024 tok）"
        case .high:   return "High Think（不限）"
        }
    }

    var shortTitle: String {
        switch self {
        case .off:    return "Off"
        case .low:    return "Low (256)"
        case .medium: return "Medium (1024)"
        case .high:   return "High"
        }
    }

    var budgetTokens: Int32 {
        switch self {
        case .off:    return 0
        case .low:    return 256
        case .medium: return 1024
        case .high:   return 0
        }
    }

    func forOutputLimit(_ limit: Int32) -> ServerThinkMode {
        // 极短请求没有足够空间容纳思考与闭合标记，直接生成正文。High 仍尊重显式选择。
        if limit <= 32 && (self == .low || self == .medium) { return .off }
        return self
    }

    var enablesThinking: Bool {
        return self != .off
    }

    static func parse(_ raw: String?) -> ServerThinkMode? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return nil
        }
        switch raw {
        case "none", "off", "false", "0": return .off
        case "low", "minimal":            return .low
        case "medium", "mid":             return .medium
        case "high", "max", "on", "true": return .high
        default:                          return nil
        }
    }
}

// MARK: - 跨线程共享状态盒（避免 @MainActor 隔离冲突）

private struct ServerConfigSnapshot: Sendable {
    let sessionID: UUID
    let q8KV: Bool
    let beforeLoadMiB: Int

    var outputLimit: Int32 { min(LANServerManager.maxOutputLength, contextLength - 64) }
    let modelPath: String
    let modelName: String
    let contextLength: Int32
    let defaultMaxOutputTokens: Int32
    let thinkMode: ServerThinkMode
    let apiKey: String
}

private final class ServerSharedState: @unchecked Sendable {
    private let lock = NSLock()
    private var config: ServerConfigSnapshot?
    private var inBackground: Bool = false

    func setConfig(_ newConfig: ServerConfigSnapshot?) {
        lock.lock()
        config = newConfig
        lock.unlock()
    }

    func updateLive(defaultMaxOutputTokens: Int32, thinkMode: ServerThinkMode, apiKey: String) {
        lock.lock()
        if let old = config {
            config = ServerConfigSnapshot(
                sessionID: old.sessionID,
                q8KV: old.q8KV,
                beforeLoadMiB: old.beforeLoadMiB,
                modelPath: old.modelPath,
                modelName: old.modelName,
                contextLength: old.contextLength,
                defaultMaxOutputTokens: defaultMaxOutputTokens,
                thinkMode: thinkMode,
                apiKey: apiKey
            )
        }
        lock.unlock()
    }

    func setInBackground(_ value: Bool) {
        lock.lock()
        inBackground = value
        lock.unlock()
    }

    func snapshot() -> (config: ServerConfigSnapshot?, inBackground: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (config, inBackground)
    }
}

// MARK: - 局域网服务管理器

@MainActor
final class LANServerManager: ObservableObject {

    /// 上下文长度范围：最小 2K，推荐 8K，上限 128K（131072）
    static let minContextLength: Int32 = 2048
    static let recommendedContextLength: Int32 = 8192
    static let maxContextLength: Int32 = 131072
    nonisolated static let maxOutputLength: Int32 = 32768
    static let contextPresets: [(label: String, value: Int32)] = [
        ("4K", 4096),
        ("8K", 8192),
        ("16K", 16384),
        ("32K", 32768),
        ("64K", 65536),
        ("96K", 98304),
        ("128K", maxContextLength),
    ]

    // MARK: - 可配置项（UserDefaults 持久化）

    @Published var portText: String = "8080"
    @Published var selectedModelName: String = ""
    @Published var contextLength: Int32 = LANServerManager.recommendedContextLength
    @Published var customContextText: String = "8192"
    @Published var defaultMaxOutputTokens: Int32 = 4096
    @Published var thinkMode: ServerThinkMode = .low
    @Published var apiKey: String = ""
    @Published var useQ8KV = true
    @Published private(set) var beforeLoadMiB = 0
    @Published var autoEnterBurnInOnStart: Bool = false
    @Published var unloadTranslatorWhenSeparateModel: Bool = true

    // MARK: - 运行状态

    @Published var availableModels: [ModelEntry] = []
    @Published var isRunning: Bool = false
    @Published private(set) var isStopping = false
    @Published var isStarting: Bool = false
    @Published var statusText: String = "未启动"
    @Published var errorMessage: String = ""
    @Published var lanIPAddress: String = ""
    @Published var activeModelName: String = ""
    @Published var activeModelDescription: String = ""
    @Published var activeContextLength: Int32 = 0
    @Published var totalRequests: Int = 0
    @Published var activeRequests: Int = 0
    @Published var lastRequestSummary: String = ""
    @Published var recentLogs: [String] = []

    /// 协调主翻译器释放/恢复，以及自动进入防烧屏黑屏
    var onPauseMainTranslator: (() async -> Void)?
    var onResumeMainTranslator: (() -> Void)?
    var onAutoEnterBurnIn: (() -> Void)?

    // MARK: - 内部成员

    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "com.baizhiangelica.itx.lanserver", qos: .userInitiated)
    private let inferenceQueue = DispatchQueue(label: "com.baizhiangelica.itx.lanserver.infer", qos: .userInitiated)
    private let engine = LlamaTranslator(configureLogFile: false)
    private let sharedState = ServerSharedState()
    private var didPauseMainTranslator: Bool = false
    private var lifecycleObservers: [NSObjectProtocol] = []

    private enum DefaultsKey {
        static let port         = "itx.lanserver.port"
        static let model        = "itx.lanserver.model"
        static let ctx          = "itx.lanserver.ctx"
        static let maxOut       = "itx.lanserver.maxOut"
        static let thinkMode    = "itx.lanserver.thinkMode"
        static let apiKey       = "itx.lanserver.apiKey"
        static let q8KV         = "itx.lanserver.q8KV"
        static let autoBurnIn   = "itx.lanserver.autoBurnIn"
        static let unloadMain   = "itx.lanserver.unloadMain"
    }

    init() {
        loadPreferences()
        refreshLANIP()
        registerLifecycleObservers()
    }

    deinit {
        listener?.cancel()
        for token in lifecycleObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var isBusy: Bool { isStarting || isRunning || isStopping }

    var effectivePort: UInt16 {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let val = UInt16(trimmed), val >= 1024 {
            return val
        }
        return 8080
    }

    var baseURLString: String {
        let ip = lanIPAddress.isEmpty ? "<iPad局域网IP>" : lanIPAddress
        return "http://\(ip):\(effectivePort)/v1"
    }

    var curlResponsesExample: String {
        let authHeader = apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : " \\\n  -H \"Authorization: Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))\""
        let modelID = activeModelName.isEmpty ? (selectedModelName.isEmpty ? "local-gguf" : selectedModelName) : activeModelName
        return """
        curl \(baseURLString)/responses \\
          -H "Content-Type: application/json"\(authHeader) \\
          -d '{
            "model": "\(modelID)",
            "input": "用三句话介绍一下 iPad 本地运行大模型的优势。",
            "reasoning": {"effort": "\(thinkMode.rawValue)"},
            "max_output_tokens": 512,
            "stream": true
          }'
        """
    }

    func selectContextLength(_ value: Int32) {
        let clamped = max(Self.minContextLength, min(Self.maxContextLength, value))
        contextLength = clamped
        customContextText = String(clamped)
        savePreferences()
    }

    func applyCustomContextText() {
        let trimmed = customContextText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parsed: Int32?
        if trimmed.hasSuffix("k"), let num = Int32(trimmed.dropLast()) {
            parsed = max(0, min(num, Self.maxContextLength / 1024)) * 1024
        } else {
            parsed = Int32(trimmed)
        }
        if let value = parsed {
            selectContextLength(value)
        } else {
            customContextText = String(contextLength)
        }
    }

    // MARK: - 偏好读写

    func savePreferences() {
        let d = UserDefaults.standard
        d.set(portText, forKey: DefaultsKey.port)
        d.set(selectedModelName, forKey: DefaultsKey.model)
        d.set(Int(contextLength), forKey: DefaultsKey.ctx)
        d.set(Int(defaultMaxOutputTokens), forKey: DefaultsKey.maxOut)
        d.set(thinkMode.rawValue, forKey: DefaultsKey.thinkMode)
        d.set(apiKey, forKey: DefaultsKey.apiKey)
        d.set(useQ8KV, forKey: DefaultsKey.q8KV)
        d.set(autoEnterBurnInOnStart, forKey: DefaultsKey.autoBurnIn)
        d.set(unloadTranslatorWhenSeparateModel, forKey: DefaultsKey.unloadMain)
    }

    private func loadPreferences() {
        let d = UserDefaults.standard
        if let p = d.string(forKey: DefaultsKey.port), !p.isEmpty { portText = p }
        if let m = d.string(forKey: DefaultsKey.model) { selectedModelName = m }
        let ctx = d.integer(forKey: DefaultsKey.ctx)
        if ctx >= Int(Self.minContextLength) {
            let clamped = Int32(min(ctx, Int(Self.maxContextLength)))
            contextLength = clamped
            customContextText = String(clamped)
        } else {
            contextLength = Self.recommendedContextLength
            customContextText = String(Self.recommendedContextLength)
        }
        let maxOut = d.integer(forKey: DefaultsKey.maxOut)
        if maxOut >= 64 { defaultMaxOutputTokens = Int32(min(maxOut, Int(Self.maxOutputLength))) }
        if let rawThink = d.string(forKey: DefaultsKey.thinkMode), let t = ServerThinkMode(rawValue: rawThink) {
            thinkMode = t
        }
        if let k = d.string(forKey: DefaultsKey.apiKey) { apiKey = k }
        if let q8 = d.object(forKey: DefaultsKey.q8KV) as? Bool { useQ8KV = q8 }
        if d.object(forKey: DefaultsKey.autoBurnIn) != nil {
            autoEnterBurnInOnStart = d.bool(forKey: DefaultsKey.autoBurnIn)
        }
        if d.object(forKey: DefaultsKey.unloadMain) != nil {
            unloadTranslatorWhenSeparateModel = d.bool(forKey: DefaultsKey.unloadMain)
        }
    }

    func syncDefaultModelIfNeeded(availableModels: [ModelEntry], currentTranslatorModel: String) {
        let names = Set(availableModels.map { $0.name })
        if !selectedModelName.isEmpty && names.contains(selectedModelName) {
            return
        }
        if !currentTranslatorModel.isEmpty && names.contains(currentTranslatorModel) {
            selectedModelName = currentTranslatorModel
        } else if let first = availableModels.first {
            selectedModelName = first.name
        }
    }

    // MARK: - 启停

    func startServer() async {
        guard !isBusy else { return }
        applyCustomContextText()
        savePreferences()
        refreshLANIP()
        errorMessage = ""

        let models = ModelStore.listServerModels()
        availableModels = models
        guard let targetEntry = models.first(where: { $0.name == selectedModelName }) else {
            errorMessage = "未找到所选模型，请重新选择或导入 .gguf 文件。"
            statusText = "未找到模型"
            return
        }

        selectedModelName = targetEntry.name
        isStarting = true
        statusText = "正在加载模型（Metal GPU）并启动局域网服务…"

        if unloadTranslatorWhenSeparateModel {
            didPauseMainTranslator = true
            await onPauseMainTranslator?()
        } else {
            didPauseMainTranslator = false
        }

        let modelPath = targetEntry.url.path
        let nCtx = contextLength
        let q8KV = useQ8KV
        beforeLoadMiB = Int(LlamaTranslator.availableMemoryBytes / 1_048_576)
        let engineRef = self.engine

        do {
            try await Task.detached(priority: .userInitiated) {
                try engineRef.load(modelPath: modelPath, nCtx: nCtx, q8KV: q8KV)
            }.value
        } catch {
            isStarting = false
            beforeLoadMiB = 0
            statusText = "模型加载失败"
            errorMessage = "局域网服务加载模型失败：\(error.localizedDescription)（如长上下文导致内存不足，请调低 n_ctx 后重试）"
            if q8KV { errorMessage += " 如模型不支持量化缓存，请关闭 Q8_0 KV 后重试。" }
            if didPauseMainTranslator {
                didPauseMainTranslator = false
                onResumeMainTranslator?()
            }
            return
        }

        let snapshot = ServerConfigSnapshot(
            sessionID: UUID(),
            q8KV: q8KV,
            beforeLoadMiB: beforeLoadMiB,
            modelPath: modelPath,
            modelName: targetEntry.name,
            contextLength: nCtx,
            defaultMaxOutputTokens: defaultMaxOutputTokens,
            thinkMode: thinkMode,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        sharedState.setConfig(snapshot)

        guard let nwPort = NWEndpoint.Port(rawValue: effectivePort) else {
            stopServer()
            errorMessage = "端口无效（请填写 1024–65535）"
            statusText = "端口无效"
            return
        }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwListener = try NWListener(using: params, on: nwPort)

            nwListener.stateUpdateHandler = { [weak self, weak nwListener] newState in
                Task { @MainActor [weak self, weak nwListener] in
                    guard let self, let nwListener, self.listener === nwListener else { return }
                    switch newState {
                    case .ready:
                        self.isStarting = false
                        self.isRunning = true
                        self.activeModelName = targetEntry.name
                        self.activeModelDescription = self.engine.modelDescription
                        self.activeContextLength = nCtx
                        self.refreshLANIP()
                        self.statusText = "运行中 · \(self.baseURLString)"
                        self.appendLog("服务已启动：\(self.baseURLString) | 模型 \(targetEntry.name) | Metal GPU | n_ctx=\(nCtx)")
                        if self.autoEnterBurnInOnStart {
                            self.onAutoEnterBurnIn?()
                        }
                    case .failed(let err):
                        self.errorMessage = "局域网监听失败：\(err.localizedDescription)"
                        self.appendLog("监听失败：\(err.localizedDescription)")
                        self.stopServer()
                    case .cancelled:
                        break
                    default:
                        break
                    }
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingConnection(connection)
            }

            self.listener = nwListener
            nwListener.start(queue: serverQueue)
        } catch {
            stopServer()
            errorMessage = "无法创建 TCP 监听：\(error.localizedDescription)"
            statusText = "启动失败"
        }
    }

    func stopServer() {
        guard !isStopping else { return }
        isStopping = true
        listener?.cancel()
        listener = nil
        sharedState.setConfig(nil)

        isRunning = false
        isStarting = false
        activeRequests = 0
        activeModelName = ""
        activeModelDescription = ""
        activeContextLength = 0
        beforeLoadMiB = 0
        statusText = "正在释放模型…"

        let engineRef = self.engine
        let shouldResumeMain = didPauseMainTranslator
        didPauseMainTranslator = false
        // 等旧请求退出并完成卸载后才允许重启，避免旧任务释放新模型。
        inferenceQueue.async { [weak self] in
            engineRef.unload()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isStopping = false
                self.statusText = "已停止"
                self.appendLog("局域网服务已停止并释放模型内存")
                if shouldResumeMain { self.onResumeMainTranslator?() }
            }
        }
    }

    func updateLiveSettingsIfRunning() {
        savePreferences()
        sharedState.updateLive(
            defaultMaxOutputTokens: defaultMaxOutputTokens,
            thinkMode: thinkMode,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    // MARK: - 网络与 IP 工具

    func refreshLANIP() {
        lanIPAddress = Self.discoverWiFiIPv4() ?? ""
    }

    nonisolated private static func discoverWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallbackIP: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let res = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST)
            guard res == 0 else { continue }
            let ip = String(cString: hostBuf)
            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" {
                return ip
            }
            if name.hasPrefix("en") && fallbackIP == nil {
                fallbackIP = ip
            }
        }
        return fallbackIP
    }

    private func appendLog(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        recentLogs.append("[\(formatter.string(from: Date()))] \(line)")
        if recentLogs.count > 40 {
            recentLogs.removeFirst(recentLogs.count - 40)
        }
    }

    private func registerLifecycleObservers() {
        let nc = NotificationCenter.default
        lifecycleObservers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sharedState.setInBackground(true)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.isRunning {
                    self.appendLog("App 暂时失去焦点，暂停接受 Metal 请求")
                }
            }
        })
        lifecycleObservers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sharedState.setInBackground(false)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.refreshLANIP()
                if self.isRunning {
                    self.appendLog("返回前台，Metal GPU 推理可用")
                }
            }
        })
    }

    // MARK: - HTTP 连接处理（非 MainActor）

    private struct HTTPRequestData {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    nonisolated private func handleIncomingConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    nonisolated private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = buffer
            if let data = data, !data.isEmpty {
                acc.append(data)
            }

            if acc.count > 8 * 1024 * 1024 {
                self.sendJSONResponse(on: connection, status: "413 Payload Too Large", object: ["error": ["message": "Request body exceeds 8 MB limit"]])
                return
            }

            let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
            if let range = acc.range(of: sep) {
                let headerData = acc[..<range.lowerBound]
                let bodyStart = range.upperBound
                guard let headerStr = String(data: headerData, encoding: .utf8) else {
                    self.sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Invalid HTTP headers"]])
                    return
                }
                let lines = headerStr.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    self.sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Empty request line"]])
                    return
                }
                let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else {
                    self.sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Malformed request line"]])
                    return
                }
                let method = String(parts[0]).uppercased()
                let rawPath = String(parts[1])
                let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let idx = line.firstIndex(of: ":") {
                        let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }

                guard let contentLength = Int(headers["content-length"] ?? "0"),
                      contentLength >= 0, contentLength <= 8 * 1024 * 1024 - bodyStart else {
                    self.sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Invalid Content-Length"]])
                    return
                }
                let currentBodyCount = acc.count - bodyStart
                if currentBodyCount < contentLength && !isComplete {
                    self.receiveHTTPRequest(on: connection, buffer: acc)
                    return
                }

                guard currentBodyCount >= contentLength else {
                    self.sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Incomplete request body"]])
                    return
                }
                let bodySlice = acc[bodyStart..<(bodyStart + contentLength)]
                let req = HTTPRequestData(method: method, path: path, headers: headers, body: Data(bodySlice))
                self.routeRequest(req, on: connection)
                return
            }

            if isComplete {
                connection.cancel()
            } else {
                self.receiveHTTPRequest(on: connection, buffer: acc)
            }
        }
    }

    nonisolated private func routeRequest(_ req: HTTPRequestData, on connection: NWConnection) {
        if req.method == "OPTIONS" {
            let resp = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendRawAndClose(on: connection, data: Data(resp.utf8))
            return
        }

        let snap = sharedState.snapshot()
        guard let config = snap.config else {
            sendJSONResponse(on: connection, status: "503 Service Unavailable", object: ["error": ["message": "Server is stopping"]])
            return
        }

        if req.path != "/health" && !config.apiKey.isEmpty {
            let auth = req.headers["authorization"] ?? ""
            if auth != "Bearer \(config.apiKey)" {
                sendJSONResponse(on: connection, status: "401 Unauthorized", object: ["error": ["message": "Invalid API key", "type": "authentication_error"]])
                return
            }
        }

        switch (req.method, req.path) {
        case ("GET", "/health"):
            let availMB = Int(LlamaTranslator.availableMemoryBytes / (1024 * 1024))
            let thermal = Self.thermalStringNonisolated(ProcessInfo.processInfo.thermalState)
            sendJSONResponse(on: connection, status: "200 OK", object: [
                "status": "ok",
                "model": config.modelName,
                "model_description": engine.modelDescription,
                "backend": "metal",
                "think_mode": config.thinkMode.rawValue,
                "context_length": config.contextLength,
                "max_output_tokens": config.outputLimit,
                "app_state": snap.inBackground ? "background" : "foreground",
                "thermal_state": thermal,
                "available_memory_mb": availMB,
                "available_memory_before_load_mb": config.beforeLoadMiB,
                "kv_cache_type": config.q8KV ? "q8_0" : "f16",
                "flash_attention_mode": config.q8KV ? "enabled" : "auto",
                "default_max_output_tokens": min(config.defaultMaxOutputTokens, config.outputLimit),
            ])

        case ("GET", "/v1/models"), ("GET", "/models"):
            let allModels = ModelStore.listServerModels()
            let nowTS = Int(Date().timeIntervalSince1970)
            let items: [[String: Any]] = allModels.map { entry in
                [
                    "id": entry.name,
                    "object": "model",
                    "created": nowTS,
                    "owned_by": "local-ipad",
                    "active": entry.name == config.modelName,
                    "size_bytes": entry.sizeBytes,
                ]
            }
            sendJSONResponse(on: connection, status: "200 OK", object: [
                "object": "list",
                "data": items,
            ])

        case ("POST", "/v1/responses"), ("POST", "/responses"):
            handleResponsesAPI(req: req, config: config, on: connection)

        case ("POST", "/v1/chat/completions"), ("POST", "/chat/completions"):
            handleChatCompletionsAPI(req: req, config: config, on: connection)

        default:
            sendJSONResponse(on: connection, status: "404 Not Found", object: [
                "error": [
                    "message": "Unknown endpoint \(req.method) \(req.path). Supported: GET /health, GET /v1/models, POST /v1/responses, POST /v1/chat/completions",
                    "type": "invalid_request_error",
                ]
            ])
        }
    }

    // MARK: - OpenAI Responses API (/v1/responses)

    nonisolated private func handleResponsesAPI(req: HTTPRequestData, config: ServerConfigSnapshot, on connection: NWConnection) {
        guard let json = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Invalid JSON body"]])
            return
        }

        var messages: [LlamaChatMessage] = []
        if let instructions = json["instructions"] as? String, !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(LlamaChatMessage(role: "system", content: instructions))
        }

        if let inputStr = json["input"] as? String {
            messages.append(LlamaChatMessage(role: "user", content: inputStr))
        } else if let inputArr = json["input"] as? [[String: Any]] {
            for item in inputArr {
                let role = (item["role"] as? String) ?? "user"
                let text = extractTextContent(item["content"])
                if !text.isEmpty {
                    messages.append(LlamaChatMessage(role: role, content: text))
                }
            }
        } else {
            sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Missing required field 'input' (string or message array)"]])
            return
        }

        guard !messages.isEmpty else {
            sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "'input' produced no text content"]])
            return
        }

        let stream = (json["stream"] as? Bool) ?? false
        guard let maxOut = Int32(exactly: (json["max_output_tokens"] as? Int) ?? Int(config.defaultMaxOutputTokens)), maxOut > 0 else {
            sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Invalid output token limit"]])
            return
        }
        let temperature = Float((json["temperature"] as? Double) ?? 0.6)
        let topP = Float((json["top_p"] as? Double) ?? 0.95)
        let reasoningObj = json["reasoning"] as? [String: Any]
        let effectiveThink = ServerThinkMode.parse(reasoningObj?["effort"] as? String) ?? config.thinkMode
        let requestedModel = (json["model"] as? String) ?? config.modelName

        inferenceQueue.async { [weak self, messages] in
            guard let self, self.sharedState.snapshot().config?.sessionID == config.sessionID else {
                connection.cancel()
                return
            }
            let clampedMaxOut = min(maxOut, config.outputLimit)
            self.runInferenceForResponses(messages: messages,
                                          requestedModel: requestedModel,
                                          maxOutputTokens: clampedMaxOut,
                                          temperature: temperature,
                                          topP: topP,
                                          thinkMode: effectiveThink.forOutputLimit(clampedMaxOut),
                                          stream: stream,
                                          on: connection)
        }
    }

    nonisolated private func runInferenceForResponses(messages: [LlamaChatMessage],
                                                      requestedModel: String,
                                                      maxOutputTokens: Int32,
                                                      temperature: Float,
                                                      topP: Float,
                                                      thinkMode: ServerThinkMode,
                                                      stream: Bool,
                                                      on connection: NWConnection) {
        if let blockMsg = checkForegroundMetalAvailable() {
            sendJSONResponse(on: connection, status: "503 Service Unavailable", object: ["error": ["message": blockMsg, "type": "server_error"]])
            return
        }

        Task { @MainActor [weak self] in
            self?.activeRequests += 1
            self?.totalRequests += 1
        }
        defer {
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.activeRequests = max(0, self.activeRequests - 1)
            }
        }

        let (prompt, initiallyThinking) = buildPrompt(messages: messages, thinkMode: thinkMode)
        let options = LlamaGenerationOptions(
            maxTokens: maxOutputTokens,
            temperature: temperature,
            topP: topP,
            topK: 40,
            seed: 0,
            thinkBudgetTokens: thinkMode.budgetTokens,
            initiallyThinking: initiallyThinking
        )

        let respID = "resp_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
        let msgID = "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
        let createdAt = Int(Date().timeIntervalSince1970)


        if stream {
            let sseHeader = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
            sendChunkSync(on: connection, data: Data(sseHeader.utf8))

            sendSSEEvent(on: connection, event: "response.created", payload: [
                "type": "response.created",
                "response": [
                    "id": respID,
                    "object": "response",
                    "created_at": createdAt,
                    "status": "in_progress",
                    "model": requestedModel,
                    "output": [],
                ],
            ])
            sendSSEEvent(on: connection, event: "response.in_progress", payload: [
                "type": "response.in_progress",
                "response": ["id": respID, "status": "in_progress"],
            ])
            sendSSEEvent(on: connection, event: "response.output_item.added", payload: [
                "type": "response.output_item.added",
                "output_index": 0,
                "item": [
                    "id": msgID,
                    "type": "message",
                    "status": "in_progress",
                    "role": "assistant",
                    "content": [],
                ],
            ])
            sendSSEEvent(on: connection, event: "response.content_part.added", payload: [
                "type": "response.content_part.added",
                "item_id": msgID,
                "output_index": 0,
                "content_index": 0,
                "part": ["type": "output_text", "text": "", "annotations": []],
            ])

            let parser = ThinkStreamSplitter(initiallyThinking: initiallyThinking)
            var fullOutputText = ""
            var fullReasoningText = ""

            do {
                let result = try engine.generateStream(prompt: prompt, options: options) { piece in
                    guard self.canContinue(connection) else { return false }
                    if piece.isEmpty { return true }
                    let events = parser.feed(piece)
                    for ev in events {
                        switch ev {
                        case .reasoning(let delta):
                            fullReasoningText += delta
                            self.sendSSEEvent(on: connection, event: "response.reasoning_summary_text.delta", payload: [
                                "type": "response.reasoning_summary_text.delta",
                                "item_id": msgID,
                                "output_index": 0,
                                "summary_index": 0,
                                "delta": delta,
                            ])
                        case .answer(let delta):
                            fullOutputText += delta
                            self.sendSSEEvent(on: connection, event: "response.output_text.delta", payload: [
                                "type": "response.output_text.delta",
                                "item_id": msgID,
                                "output_index": 0,
                                "content_index": 0,
                                "delta": delta,
                            ])
                        }
                    }
                    return self.canContinue(connection)
                }

                for ev in parser.finish() {
                    if case .answer(let delta) = ev {
                        fullOutputText += delta
                        sendSSEEvent(on: connection, event: "response.output_text.delta", payload: [
                            "type": "response.output_text.delta",
                            "item_id": msgID,
                            "output_index": 0,
                            "content_index": 0,
                            "delta": delta,
                        ])
                    } else if case .reasoning(let delta) = ev {
                        fullReasoningText += delta
                    }
                }

                let trimmedAnswer = fullOutputText.trimmingCharacters(in: .whitespacesAndNewlines)
                sendSSEEvent(on: connection, event: "response.output_text.done", payload: [
                    "type": "response.output_text.done",
                    "item_id": msgID,
                    "output_index": 0,
                    "content_index": 0,
                    "text": trimmedAnswer,
                ])
                sendSSEEvent(on: connection, event: "response.content_part.done", payload: [
                    "type": "response.content_part.done",
                    "item_id": msgID,
                    "output_index": 0,
                    "content_index": 0,
                    "part": ["type": "output_text", "text": trimmedAnswer, "annotations": []],
                ])
                let messageItem: [String: Any] = [
                    "id": msgID,
                    "type": "message",
                    "status": result.lengthLimited ? "incomplete" : "completed",
                    "role": "assistant",
                    "content": [["type": "output_text", "text": trimmedAnswer, "annotations": []]],
                ]
                sendSSEEvent(on: connection, event: "response.output_item.done", payload: [
                    "type": "response.output_item.done",
                    "output_index": 0,
                    "item": messageItem,
                ])
                let completedResponse = buildCompletedResponseObject(
                    respID: respID,
                    msgID: msgID,
                    createdAt: createdAt,
                    model: requestedModel,
                    reasoningText: fullReasoningText.trimmingCharacters(in: .whitespacesAndNewlines),
                    answerText: trimmedAnswer,
                    result: result
                )
                let event = result.lengthLimited ? "response.incomplete" : "response.completed"
                sendSSEEvent(on: connection, event: event, payload: [
                    "type": event,
                    "response": completedResponse,
                ])
                recordMetrics(endpoint: "/v1/responses (SSE)", result: result)
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } catch {
                sendSSEEvent(on: connection, event: "error", payload: [
                    "type": "error",
                    "error": ["message": error.localizedDescription],
                ])
                connection.cancel()
            }
        } else {
            let parser = ThinkStreamSplitter(initiallyThinking: initiallyThinking)
            var fullOutputText = ""
            var fullReasoningText = ""
            do {
                let result = try engine.generateStream(prompt: prompt, options: options) { piece in
                    guard self.canContinue(connection) else { return false }
                    if piece.isEmpty { return true }
                    for ev in parser.feed(piece) {
                        switch ev {
                        case .reasoning(let d): fullReasoningText += d
                        case .answer(let d):    fullOutputText += d
                        }
                    }
                    return self.canContinue(connection)
                }
                for ev in parser.finish() {
                    switch ev {
                    case .reasoning(let d): fullReasoningText += d
                    case .answer(let d):    fullOutputText += d
                    }
                }
                let obj = buildCompletedResponseObject(
                    respID: respID,
                    msgID: msgID,
                    createdAt: createdAt,
                    model: requestedModel,
                    reasoningText: fullReasoningText.trimmingCharacters(in: .whitespacesAndNewlines),
                    answerText: fullOutputText.trimmingCharacters(in: .whitespacesAndNewlines),
                    result: result
                )
                recordMetrics(endpoint: "/v1/responses", result: result)
                sendJSONResponse(on: connection, status: "200 OK", object: obj)
            } catch {
                sendJSONResponse(on: connection, status: "500 Internal Server Error", object: ["error": ["message": error.localizedDescription]])
            }
        }
    }

    nonisolated private func buildCompletedResponseObject(respID: String,
                                                          msgID: String,
                                                          createdAt: Int,
                                                          model: String,
                                                          reasoningText: String,
                                                          answerText: String,
                                                          result: LlamaStreamResult) -> [String: Any] {
        var outputItems: [[String: Any]] = []
        if !reasoningText.isEmpty {
            outputItems.append([
                "id": "rs_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20),
                "type": "reasoning",
                "summary": [["type": "summary_text", "text": reasoningText]],
            ])
        }
        outputItems.append([
            "id": msgID,
            "type": "message",
            "status": result.lengthLimited ? "incomplete" : "completed",
            "role": "assistant",
            "content": [["type": "output_text", "text": answerText, "annotations": []]],
        ])
        let totalTokens = Int(result.timing.promptTokens + result.timing.genTokens)
        var response: [String: Any] = [
            "id": respID,
            "object": "response",
            "created_at": createdAt,
            "status": result.lengthLimited ? "incomplete" : "completed",
            "model": model,
            "output": outputItems,
            "output_text": answerText,
            "usage": [
                "input_tokens": Int(result.timing.promptTokens),
                "output_tokens": Int(result.timing.genTokens),
                "total_tokens": totalTokens,
            ],
            "x_itx_metrics": [
                "summary": result.timing.summary,
                "think_budget_triggered": result.thinkBudgetTriggered,
                "backend": "metal",
            ],
        ]
        if result.lengthLimited {
            response["incomplete_details"] = ["reason": "max_output_tokens"]
        }
        return response
    }

    // MARK: - OpenAI Chat Completions API (/v1/chat/completions)

    nonisolated private func handleChatCompletionsAPI(req: HTTPRequestData, config: ServerConfigSnapshot, on connection: NWConnection) {
        guard let json = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Invalid JSON body"]])
            return
        }
        guard let rawMessages = json["messages"] as? [[String: Any]], !rawMessages.isEmpty else {
            sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Missing required field 'messages'"]])
            return
        }

        var messages: [LlamaChatMessage] = []
        for item in rawMessages {
            let role = (item["role"] as? String) ?? "user"
            let content = extractTextContent(item["content"])
            messages.append(LlamaChatMessage(role: role, content: content))
        }

        let stream = (json["stream"] as? Bool) ?? false
        guard let maxOut = Int32(exactly: (json["max_completion_tokens"] as? Int) ?? (json["max_tokens"] as? Int) ?? Int(config.defaultMaxOutputTokens)), maxOut > 0 else {
            sendJSONResponse(on: connection, status: "400 Bad Request", object: ["error": ["message": "Invalid output token limit"]])
            return
        }
        let temperature = Float((json["temperature"] as? Double) ?? 0.6)
        let topP = Float((json["top_p"] as? Double) ?? 0.95)
        let effectiveThink = ServerThinkMode.parse(json["reasoning_effort"] as? String) ?? config.thinkMode
        let requestedModel = (json["model"] as? String) ?? config.modelName

        inferenceQueue.async { [weak self, messages] in
            guard let self, self.sharedState.snapshot().config?.sessionID == config.sessionID else {
                connection.cancel()
                return
            }
            let clampedMaxOut = min(maxOut, config.outputLimit)
            self.runInferenceForChatCompletions(messages: messages,
                                                requestedModel: requestedModel,
                                                maxOutputTokens: clampedMaxOut,
                                                temperature: temperature,
                                                topP: topP,
                                                thinkMode: effectiveThink.forOutputLimit(clampedMaxOut),
                                                stream: stream,
                                                on: connection)
        }
    }

    nonisolated private func runInferenceForChatCompletions(messages: [LlamaChatMessage],
                                                            requestedModel: String,
                                                            maxOutputTokens: Int32,
                                                            temperature: Float,
                                                            topP: Float,
                                                            thinkMode: ServerThinkMode,
                                                            stream: Bool,
                                                            on connection: NWConnection) {
        if let blockMsg = checkForegroundMetalAvailable() {
            sendJSONResponse(on: connection, status: "503 Service Unavailable", object: ["error": ["message": blockMsg, "type": "server_error"]])
            return
        }

        Task { @MainActor [weak self] in
            self?.activeRequests += 1
            self?.totalRequests += 1
        }
        defer {
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.activeRequests = max(0, self.activeRequests - 1)
            }
        }

        let (prompt, initiallyThinking) = buildPrompt(messages: messages, thinkMode: thinkMode)
        let options = LlamaGenerationOptions(
            maxTokens: maxOutputTokens,
            temperature: temperature,
            topP: topP,
            topK: 40,
            seed: 0,
            thinkBudgetTokens: thinkMode.budgetTokens,
            initiallyThinking: initiallyThinking
        )

        let chatID = "chatcmpl-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
        let createdAt = Int(Date().timeIntervalSince1970)

        if stream {
            let sseHeader = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
            sendChunkSync(on: connection, data: Data(sseHeader.utf8))

            let parser = ThinkStreamSplitter(initiallyThinking: initiallyThinking)
            do {
                let result = try engine.generateStream(prompt: prompt, options: options) { piece in
                    guard self.canContinue(connection) else { return false }
                    if piece.isEmpty { return true }
                    for ev in parser.feed(piece) {
                        var delta: [String: Any] = [:]
                        switch ev {
                        case .reasoning(let d): delta["reasoning_content"] = d
                        case .answer(let d):    delta["content"] = d
                        }
                        self.sendSSEData(on: connection, payload: [
                            "id": chatID,
                            "object": "chat.completion.chunk",
                            "created": createdAt,
                            "model": requestedModel,
                            "choices": [["index": 0, "delta": delta, "finish_reason": NSNull()]],
                        ])
                    }
                    return self.canContinue(connection)
                }
                for ev in parser.finish() {
                    var delta: [String: Any] = [:]
                    switch ev {
                    case .reasoning(let d): delta["reasoning_content"] = d
                    case .answer(let d):    delta["content"] = d
                    }
                    sendSSEData(on: connection, payload: [
                        "id": chatID,
                        "object": "chat.completion.chunk",
                        "created": createdAt,
                        "model": requestedModel,
                        "choices": [["index": 0, "delta": delta, "finish_reason": NSNull()]],
                    ])
                }
                sendSSEData(on: connection, payload: [
                    "id": chatID,
                    "object": "chat.completion.chunk",
                    "created": createdAt,
                    "model": requestedModel,
                    "choices": [["index": 0, "delta": [:], "finish_reason": result.lengthLimited ? "length" : "stop"]],
                ])
                sendChunkSync(on: connection, data: Data("data: [DONE]\n\n".utf8))
                recordMetrics(endpoint: "/v1/chat/completions (SSE)", result: result)
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } catch {
                sendSSEData(on: connection, payload: ["error": ["message": error.localizedDescription]])
                connection.cancel()
            }
        } else {
            let parser = ThinkStreamSplitter(initiallyThinking: initiallyThinking)
            var answer = ""
            var reasoning = ""
            do {
                let result = try engine.generateStream(prompt: prompt, options: options) { piece in
                    guard self.canContinue(connection) else { return false }
                    if piece.isEmpty { return true }
                    for ev in parser.feed(piece) {
                        switch ev {
                        case .reasoning(let d): reasoning += d
                        case .answer(let d):    answer += d
                        }
                    }
                    return self.canContinue(connection)
                }
                for ev in parser.finish() {
                    switch ev {
                    case .reasoning(let d): reasoning += d
                    case .answer(let d):    answer += d
                    }
                }
                var messageObj: [String: Any] = [
                    "role": "assistant",
                    "content": answer.trimmingCharacters(in: .whitespacesAndNewlines),
                ]
                let trimmedReasoning = reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedReasoning.isEmpty {
                    messageObj["reasoning_content"] = trimmedReasoning
                }
                let body: [String: Any] = [
                    "id": chatID,
                    "object": "chat.completion",
                    "created": createdAt,
                    "model": requestedModel,
                    "choices": [["index": 0, "message": messageObj, "finish_reason": result.lengthLimited ? "length" : "stop"]],
                    "usage": [
                        "prompt_tokens": Int(result.timing.promptTokens),
                        "completion_tokens": Int(result.timing.genTokens),
                        "total_tokens": Int(result.timing.promptTokens + result.timing.genTokens),
                    ],
                ]
                recordMetrics(endpoint: "/v1/chat/completions", result: result)
                sendJSONResponse(on: connection, status: "200 OK", object: body)
            } catch {
                sendJSONResponse(on: connection, status: "500 Internal Server Error", object: ["error": ["message": error.localizedDescription]])
            }
        }
    }

    // MARK: - 前台 Metal 安全门控

    nonisolated private func canContinue(_ connection: NWConnection) -> Bool {
        let state = sharedState.snapshot()
        guard state.config != nil, !state.inBackground else { return false }
        switch connection.state {
        case .cancelled, .failed: return false
        default: return true
        }
    }

    /// iOS 禁止后台/锁屏状态提交 Metal GPU 指令。若 App 处于后台，直接返回 503 提示而非触发系统强杀。
    nonisolated private func checkForegroundMetalAvailable() -> String? {
        if sharedState.snapshot().inBackground {
            return "iPad 当前处于锁屏/后台，iOS 系统禁止后台提交 Metal GPU 推理。请保持 App 在前台并开启「实验功能 → 全黑防烧屏模式」挂机。"
        }
        return nil
    }

    // MARK: - Prompt 拼装（支持任意 GGUF + Low Think）

    nonisolated private func buildPrompt(messages: [LlamaChatMessage], thinkMode: ServerThinkMode) -> (prompt: String, initiallyThinking: Bool) {
        var base: String
        if let formatted = engine.formatChat(messages: messages, addAssistant: true), !formatted.isEmpty {
            base = formatted
        } else {
            var parts: [String] = []
            for msg in messages {
                parts.append("<|im_start|>\(msg.role)\n\(msg.content)<|im_end|>\n")
            }
            parts.append("<|im_start|>assistant\n")
            base = parts.joined()
        }

        if base.hasSuffix("<think>\n") || base.hasSuffix("<think>") {
            if !thinkMode.enablesThinking {
                return (base + "\n</think>\n\n", false)
            }
            return (base, true)
        }

        let isChatML = base.contains("<|im_start|>")
        if isChatML {
            if thinkMode.enablesThinking {
                return (base + "<think>\n", true)
            } else {
                return (base + "<think>\n\n</think>\n\n", false)
            }
        }

        return (base, false)
    }

    nonisolated private func extractTextContent(_ raw: Any?) -> String {
        if let str = raw as? String {
            return str
        }
        if let arr = raw as? [[String: Any]] {
            var pieces: [String] = []
            for part in arr {
                if let text = part["text"] as? String {
                    pieces.append(text)
                }
            }
            return pieces.joined(separator: "\n")
        }
        return ""
    }

    nonisolated private func recordMetrics(endpoint: String, result: LlamaStreamResult) {
        let budgetTag = result.thinkBudgetTriggered ? " · LowThink触发截断" : ""
        let summary = "\(endpoint) · \(result.timing.summary)\(budgetTag)"
        Task { @MainActor [weak self] in
            self?.lastRequestSummary = summary
            self?.appendLog(summary)
        }
    }

    // MARK: - HTTP 响应发送

    nonisolated private func sendJSONResponse(on connection: NWConnection, status: String, object: [String: Any]) {
        let bodyData = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(bodyData)
        sendRawAndClose(on: connection, data: payload)
    }

    nonisolated private func sendSSEEvent(on connection: NWConnection, event: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let jsonStr = String(data: data, encoding: .utf8) else { return }
        let frame = "event: \(event)\ndata: \(jsonStr)\n\n"
        sendChunkSync(on: connection, data: Data(frame.utf8))
    }

    nonisolated private func sendSSEData(on connection: NWConnection, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let jsonStr = String(data: data, encoding: .utf8) else { return }
        let frame = "data: \(jsonStr)\n\n"
        sendChunkSync(on: connection, data: Data(frame.utf8))
    }

    nonisolated private func sendChunkSync(on connection: NWConnection, data: Data) {
        let sem = DispatchSemaphore(value: 0)
        connection.send(content: data, completion: .contentProcessed { _ in
            sem.signal()
        })
        if sem.wait(timeout: .now() + 5.0) == .timedOut { connection.cancel() }
    }

    nonisolated private func sendRawAndClose(on connection: NWConnection, data: Data) {
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    nonisolated private static func thermalStringNonisolated(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal:  return "nominal"
        case .fair:     return "fair"
        case .serious:  return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - 流式 <think>...</think> 拆分器

private final class ThinkStreamSplitter {

    enum Chunk {
        case reasoning(String)
        case answer(String)
    }

    private var inThink: Bool
    private var buffer: String = ""

    init(initiallyThinking: Bool) {
        self.inThink = initiallyThinking
    }

    func feed(_ piece: String) -> [Chunk] {
        buffer += piece
        var out: [Chunk] = []

        while !buffer.isEmpty {
            if inThink {
                if let range = buffer.range(of: "</think>") {
                    let before = String(buffer[..<range.lowerBound])
                    if !before.isEmpty {
                        out.append(.reasoning(before))
                    }
                    buffer = String(buffer[range.upperBound...])
                    inThink = false
                    continue
                }
                let keep = min(buffer.count, 8)
                if buffer.count > keep {
                    let cutIdx = buffer.index(buffer.endIndex, offsetBy: -keep)
                    let emit = String(buffer[..<cutIdx])
                    if !emit.isEmpty {
                        out.append(.reasoning(emit))
                    }
                    buffer = String(buffer[cutIdx...])
                }
                break
            } else {
                if let range = buffer.range(of: "<think>") {
                    let before = String(buffer[..<range.lowerBound])
                    if !before.isEmpty {
                        out.append(.answer(before))
                    }
                    buffer = String(buffer[range.upperBound...])
                    inThink = true
                    continue
                }
                let keep = min(buffer.count, 7)
                if buffer.count > keep {
                    let cutIdx = buffer.index(buffer.endIndex, offsetBy: -keep)
                    let emit = String(buffer[..<cutIdx])
                    if !emit.isEmpty {
                        out.append(.answer(emit))
                    }
                    buffer = String(buffer[cutIdx...])
                }
                break
            }
        }
        return out
    }

    func finish() -> [Chunk] {
        guard !buffer.isEmpty else { return [] }
        let rest = buffer
        buffer = ""
        return [inThink ? .reasoning(rest) : .answer(rest)]
    }
}

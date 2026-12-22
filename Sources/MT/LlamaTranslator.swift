//
//  LlamaTranslator.swift
//  IndexTranslate
//
//  llama.cpp 推理封装。Swift 侧只负责"加载模型 / 喂完整 prompt / 收文本或流式 token"，
//  tokenize / decode / sampler / KV 清理 / low-think 预算全部留在 ITXLlama.c 里。
//

import Foundation

/// 用于 C 回调 bridging 的轻量载体。
private final class StreamCallbackBox {
    let onPiece: (String) -> Bool
    var pendingBytes: [UInt8] = []

    init(onPiece: @escaping (String) -> Bool) {
        self.onPiece = onPiece
    }

    /// 把到达的字节按 UTF-8 边界拆出完整字符再回调给 Swift，避免多字节中文/emoji 拆半产生乱码。
    func accept(bytes: UnsafePointer<CChar>, length: Int32) -> Int32 {
        guard length > 0 else { return onPiece("") ? 0 : 1 }
        let raw = UnsafeBufferPointer(start: bytes, count: Int(length))
        for byte in raw {
            pendingBytes.append(UInt8(bitPattern: byte))
        }

        // 检查末尾是否有未闭合的 UTF-8 多字节序列（最多保留 3 字节到下一次）
        let flushCount = validUTF8PrefixLength(pendingBytes)
        guard flushCount > 0 else { return 0 }

        let chunk = Array(pendingBytes[0..<flushCount])
        pendingBytes.removeFirst(flushCount)
        let piece = String(decoding: chunk, as: UTF8.self)
        return onPiece(piece) ? 0 : 1
    }

    func flushRemaining() {
        guard !pendingBytes.isEmpty else { return }
        let piece = String(decoding: pendingBytes, as: UTF8.self)
        pendingBytes.removeAll()
        _ = onPiece(piece)
    }

    private func validUTF8PrefixLength(_ bytes: [UInt8]) -> Int {
        let count = bytes.count
        if count == 0 { return 0 }
        // 从尾部最多往前看 3 个字节，判断最后一个字符是否完整
        var i = count - 1
        var trailingContinuations = 0
        while i >= 0 && trailingContinuations < 3 && (bytes[i] & 0xC0) == 0x80 {
            trailingContinuations += 1
            i -= 1
        }
        if i < 0 {
            return count
        }
        let lead = bytes[i]
        let expectedLen: Int
        if (lead & 0x80) == 0 {
            expectedLen = 1
        } else if (lead & 0xE0) == 0xC0 {
            expectedLen = 2
        } else if (lead & 0xF0) == 0xE0 {
            expectedLen = 3
        } else if (lead & 0xF8) == 0xF0 {
            expectedLen = 4
        } else {
            return count
        }
        let actualLen = count - i
        return actualLen >= expectedLen ? count : i
    }
}

/// 通用聊天消息结构（供局域网 server 拼装多模型模板）。
struct LlamaChatMessage: Sendable {
    let role: String
    let content: String
}

/// 流式生成参数（供局域网 server / 多模型 / low think 使用）。
struct LlamaGenerationOptions: Sendable {
    var maxTokens: Int32 = 1024
    var temperature: Float = 0.6
    var topP: Float = 0.95
    var topK: Int32 = 40
    var seed: UInt32 = 0
    var thinkBudgetTokens: Int32 = 0
    var initiallyThinking: Bool = false
}

/// 流式生成结果统计。
struct LlamaStreamResult: Sendable {
    let timing: LlamaTiming
    let lengthLimited: Bool
    let thinkBudgetTriggered: Bool
}

/// 翻译器 / 推理器：内部持有 C 侧的 itx_context。
/// 串行化由 workLock 保证。
final class LlamaTranslator: @unchecked Sendable {

    // MARK: - 错误

    enum LlamaError: LocalizedError {
        /// 还没加载模型就调用推理
        case notLoaded
        /// itx_load 返回 NULL
        case loadFailed
        /// itx_generate / itx_generate_stream 返回负数
        case generateFailed(code: Int32)

        var errorDescription: String? {
            switch self {
            case .notLoaded:
                return "模型尚未加载"
            case .loadFailed:
                return "模型加载失败"
            case .generateFailed(let code):
                switch code {
                case -2:
                    return "推理失败：tokenize 失败（错误码 -2）"
                case -3:
                    return "推理失败：输入超出上下文长度（错误码 -3）"
                case -4:
                    return "推理失败：decode 失败（错误码 -4，若在锁屏后台可能是 iOS 禁止了后台 Metal GPU）"
                default:
                    return "推理失败（错误码 \(code)）"
                }
            }
        }
    }

    // MARK: - 内部状态

    /// itx_context *：C 侧不透明结构体，Swift 里就是 OpaquePointer。
    private var handle: OpaquePointer?
    /// 保护 handle / modelDescription / loadedPath / loadedGPULayers 的短临界区。
    private let lock: NSLock = NSLock()
    /// 串行化 load / translate / generateStream / unload，保证推理期间 handle 不会被释放。
    private let workLock: NSLock = NSLock()
    /// modelDescription 的存储（读写在 lock 内）。
    private var descriptionStorage: String = "未加载模型"
    private var loadedPathStorage: String = ""
    private var loadedGPULayersStorage: Int32 = 0
    private var loadedNCtxStorage: Int32 = 0

    /// configureLogFile: 主翻译器为 true（初始化 Documents/llama.log）；独立 server 实例传 false 避免清空日志。
    init(configureLogFile: Bool = true) {
        if configureLogFile {
            let logURL: URL = ModelStore.documentsDirectory.appendingPathComponent("llama.log")
            try? "".write(to: logURL, atomically: true, encoding: .utf8)
            itx_clear_log()
            _ = logURL.path.withCString { (pointer: UnsafePointer<CChar>) -> Int32 in
                itx_set_log_path(pointer)
            }
        }
    }

    deinit {
        if let context: OpaquePointer = handle {
            itx_free(context)
        }
    }

    // MARK: - 对外状态

    var isLoaded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handle != nil
    }

    var modelDescription: String {
        lock.lock()
        defer { lock.unlock() }
        return descriptionStorage
    }

    var loadedModelPath: String {
        lock.lock()
        defer { lock.unlock() }
        return loadedPathStorage
    }

    var loadedGPULayers: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return loadedGPULayersStorage
    }

    var loadedNCtx: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return loadedNCtxStorage
    }

    var modelSizeBytes: UInt64 {
        lock.lock()
        let currentHandle: OpaquePointer? = handle
        lock.unlock()
        guard let ctx = currentHandle else { return 0 }
        return itx_model_size_bytes(ctx)
    }

    /// 当前进程剩余可用 Jetsam 内存（字节）。
    static var availableMemoryBytes: UInt64 {
        return itx_available_memory_bytes()
    }

    /// llama.cpp 最近的日志（另有一份写在 Documents/llama.log）
    var lastLog: String {
        guard let pointer: UnsafePointer<CChar> = itx_last_log() else {
            return ""
        }
        return String(cString: pointer)
    }

    // MARK: - 加载 / 卸载

    /// 加载 GGUF（翻译主路径默认参数：nCtx = 2048，真机全量 Metal offload）。
    func load(modelPath: String) throws {
        try load(modelPath: modelPath, nCtx: 2048, nGpuLayers: LlamaTranslator.recommendedGPULayers)
    }

    /// 加载 GGUF（可自定义上下文长度和 GPU offload 层数；nGpuLayers = 0 即纯 CPU，锁屏后台可用）。
    func load(modelPath: String, nCtx: Int32, nGpuLayers: Int32) throws {
        workLock.lock()
        defer { workLock.unlock() }

        let threads: Int32 = LlamaTranslator.recommendedThreadCount
        let effectiveGPU: Int32
        #if targetEnvironment(simulator)
        effectiveGPU = 0
        #else
        effectiveGPU = nGpuLayers
        #endif

        // 若已经加载旧模型，先释放旧模型再加载新模型，避免 4B/8B 切换时峰值内存翻倍导致 Jetsam OOM。
        lock.lock()
        let existingHandle: OpaquePointer? = handle
        handle = nil
        descriptionStorage = "正在加载模型…"
        loadedPathStorage = ""
        loadedGPULayersStorage = 0
        loadedNCtxStorage = 0
        lock.unlock()

        if let previous = existingHandle {
            itx_free(previous)
        }

        let loadedHandle: OpaquePointer? = modelPath.withCString {
            (pathPointer: UnsafePointer<CChar>) -> OpaquePointer? in
            return itx_load(pathPointer, threads, nCtx, effectiveGPU)
        }
        guard let newHandle: OpaquePointer = loadedHandle else {
            lock.lock()
            descriptionStorage = "未加载模型"
            lock.unlock()
            throw LlamaError.loadFailed
        }

        var buffer = [CChar](repeating: 0, count: 256)
        let written: Int32 = itx_model_desc(newHandle, &buffer, Int32(buffer.count))
        let newDescription: String
        if written > 0 {
            newDescription = String(cString: buffer)
        } else {
            newDescription = URL(fileURLWithPath: modelPath).lastPathComponent
        }

        lock.lock()
        handle = newHandle
        descriptionStorage = newDescription
        loadedPathStorage = modelPath
        loadedGPULayersStorage = effectiveGPU
        loadedNCtxStorage = nCtx
        lock.unlock()
    }

    /// 翻译一段已经套好 ChatML 的完整 prompt。输出缓冲 8192 字节。
    func translate(prompt: String, maxTokens: Int32 = 192) throws -> (text: String, timing: LlamaTiming) {
        workLock.lock()
        defer { workLock.unlock() }

        lock.lock()
        let currentHandle: OpaquePointer? = handle
        lock.unlock()

        guard let context: OpaquePointer = currentHandle else {
            throw LlamaError.notLoaded
        }

        var outputBuffer = [CChar](repeating: 0, count: 8192)
        var stats: itx_stats = itx_stats()

        let written: Int32 = prompt.withCString {
            (promptPointer: UnsafePointer<CChar>) -> Int32 in
            return itx_generate(context,
                                promptPointer,
                                maxTokens,
                                &outputBuffer,
                                Int32(outputBuffer.count),
                                &stats)
        }
        guard written >= 0 else {
            throw LlamaError.generateFailed(code: written)
        }

        let text: String = String(cString: outputBuffer)
        let timing = LlamaTiming(promptTokens: stats.prompt_tokens,
                                 genTokens: stats.gen_tokens,
                                 promptMS: stats.prompt_ms,
                                 genMS: stats.gen_ms)
        return (text: text, timing: timing)
    }

    /// 使用模型内置聊天模板格式化消息；模型无内置模板或模板不被 llama_chat_apply_template 识别时返回 nil。
    func formatChat(messages: [LlamaChatMessage], addAssistant: Bool = true) -> String? {
        workLock.lock()
        defer { workLock.unlock() }

        lock.lock()
        let currentHandle: OpaquePointer? = handle
        lock.unlock()

        guard let context = currentHandle, !messages.isEmpty else { return nil }

        let totalChars = messages.reduce(0) { $0 + $1.role.utf8.count + $1.content.utf8.count }
        let outCap = max(4096, totalChars * 3 + 2048)
        var outBuf = [CChar](repeating: 0, count: outCap)

        var roleCStrings: [UnsafeMutablePointer<CChar>?] = []
        var contentCStrings: [UnsafeMutablePointer<CChar>?] = []
        roleCStrings.reserveCapacity(messages.count)
        contentCStrings.reserveCapacity(messages.count)
        for msg in messages {
            roleCStrings.append(strdup(msg.role))
            contentCStrings.append(strdup(msg.content))
        }
        defer {
            for ptr in roleCStrings { free(ptr) }
            for ptr in contentCStrings { free(ptr) }
        }

        let roleConst: [UnsafePointer<CChar>?] = roleCStrings.map { $0.map { UnsafePointer($0) } }
        let contentConst: [UnsafePointer<CChar>?] = contentCStrings.map { $0.map { UnsafePointer($0) } }

        let written: Int32 = roleConst.withUnsafeBufferPointer { rBuf in
            contentConst.withUnsafeBufferPointer { cBuf in
                itx_format_chat(context,
                                rBuf.baseAddress,
                                cBuf.baseAddress,
                                Int32(messages.count),
                                addAssistant ? 1 : 0,
                                &outBuf,
                                Int32(outCap))
            }
        }
        guard written > 0 else { return nil }
        return String(cString: outBuf)
    }

    /// 流式生成（供局域网 server / 多模型 / low think 使用）。
    /// `onPiece` 返回 true 继续生成，返回 false 立刻中止生成。
    func generateStream(prompt: String,
                        options: LlamaGenerationOptions,
                        onPiece: @escaping (String) -> Bool) throws -> LlamaStreamResult {
        workLock.lock()
        defer { workLock.unlock() }

        lock.lock()
        let currentHandle: OpaquePointer? = handle
        lock.unlock()

        guard let context: OpaquePointer = currentHandle else {
            throw LlamaError.notLoaded
        }

        var cParams = itx_gen_params(
            max_tokens: options.maxTokens,
            temperature: options.temperature,
            top_p: options.topP,
            top_k: options.topK,
            seed: options.seed,
            think_budget_tokens: options.thinkBudgetTokens,
            initially_thinking: options.initiallyThinking ? 1 : 0
        )
        var stats = itx_stats()

        let box = StreamCallbackBox(onPiece: onPiece)
        let unmanaged = Unmanaged.passRetained(box)
        defer { unmanaged.release() }

        let cCallback: itx_token_callback = { piecePtr, pieceLen, userData in
            guard let userData = userData, let piecePtr = piecePtr else { return 0 }
            let box = Unmanaged<StreamCallbackBox>.fromOpaque(userData).takeUnretainedValue()
            return box.accept(bytes: piecePtr, length: pieceLen)
        }

        let code: Int32 = prompt.withCString { promptPtr in
            itx_generate_stream(context, promptPtr, &cParams, cCallback, unmanaged.toOpaque(), &stats)
        }
        if stats.aborted != 0 { throw CancellationError() }
        box.flushRemaining()

        guard code == 0 else {
            throw LlamaError.generateFailed(code: code)
        }

        let timing = LlamaTiming(promptTokens: stats.prompt_tokens,
                                 genTokens: stats.gen_tokens,
                                 promptMS: stats.prompt_ms,
                                 genMS: stats.gen_ms)
        return LlamaStreamResult(timing: timing,
                                 lengthLimited: stats.length_limited != 0,
                                 thinkBudgetTriggered: stats.think_budget_triggered != 0)
    }

    /// 释放 C 侧资源（会等待正在进行的推理结束）。
    func unload() {
        workLock.lock()
        defer { workLock.unlock() }

        lock.lock()
        let oldHandle: OpaquePointer? = handle
        handle = nil
        descriptionStorage = "未加载模型"
        loadedPathStorage = ""
        loadedGPULayersStorage = 0
        loadedNCtxStorage = 0
        lock.unlock()

        if let context: OpaquePointer = oldHandle {
            itx_free(context)
        }
    }

    // MARK: - 参数

    /// max(2, min(8, 活跃核数 - 2))
    static var recommendedThreadCount: Int32 {
        let active: Int = ProcessInfo.processInfo.activeProcessorCount
        let candidate: Int = active - 2
        let clamped: Int = max(2, min(8, candidate))
        return Int32(clamped)
    }

    /// 真机全量 offload 到 Metal；模拟器不支持 Metal，必须为 0。
    static var recommendedGPULayers: Int32 {
        #if targetEnvironment(simulator)
        return 0
        #else
        return 999
        #endif
    }
}

/// 兼容写法：`LlamaError` 和 `LlamaTranslator.LlamaError` 都可用。
typealias LlamaError = LlamaTranslator.LlamaError

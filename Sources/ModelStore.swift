//
//  ModelStore.swift
//  IndexTranslate
//
//  GGUF 模型的定位 / 导入 / 下载。翻译模型放在 Documents 根目录，实验服务导入到 ServerModels 子目录。
//  Documents 里可以同时放多个 .gguf（Q4_K_M / Q8_0 ...）：
//  默认用哪个由 UserDefaults 的 ITXSelectedModel 决定；没选就取体积最大的。
//

import Foundation

// MARK: - 模型列表条目

/// Documents 里的一个 GGUF 模型。
struct ModelEntry: Identifiable, Equatable {
    let url: URL
    /// 相对 Documents 的路径，兼作模型 ID
    let name: String
    let sizeBytes: Int64

    var id: String { name }

    /// 给界面显示的大小（一位小数 GB/MB）
    var displaySize: String { ModelStore.humanSize(sizeBytes) }
}

enum ModelStore {

    // MARK: - 常量

    /// 默认模型文件名（官方 Q4_K_M，下载回退用）
    static let modelFileName: String = "Index-Translate-2B.Q4_K_M.gguf"

    /// 兼容旧文件名：早前从 mobile 仓库下的是同名不同哈希（体积一样 1,251.4 MB，实测都能跑）
    static let legacyModelFileName: String = "Index-Translate-2B-Q4_K_M.gguf"

    /// Q4_K_M（官方默认档，约 1.22 GB）
    static let q4FileName: String = "Index-Translate-2B.Q4_K_M.gguf"

    /// 首选源：ModelScope。国内 CDN 直连（会 302 到 cdn-lfs-cn-1.modelscope.cn），
    /// 实测支持 Range、文件与官方 HF 完全一致（LFS 哈希 044b313d…，1,312,164,352 字节）。
    static let q4DownloadURLString: String = "https://www.modelscope.cn/models/IndexTeam/Index-Translate-2B-GGUF/resolve/master/Index-Translate-2B.Q4_K_M.gguf"

    /// 备用源一：hf-mirror（国内镜像）
    static let hfMirrorQ4URLString: String = "https://hf-mirror.com/IndexTeam/Index-Translate-2B-GGUF/resolve/main/Index-Translate-2B.Q4_K_M.gguf?download=true"

    /// 备用源二：HuggingFace 官方
    static let hfOfficialQ4URLString: String = "https://huggingface.co/IndexTeam/Index-Translate-2B-GGUF/resolve/main/Index-Translate-2B.Q4_K_M.gguf"

    /// 下载顺序：ModelScope → hf-mirror → HuggingFace
    static let q4DownloadCandidates: [String] = [q4DownloadURLString, hfMirrorQ4URLString, hfOfficialQ4URLString]

    /// Q8_0（官方高质量档，约 2 GB；M 系列实测延迟和 Q4 几乎一样，可直接当默认）
    static let q8FileName: String = "Index-Translate-2B.Q8_0.gguf"
    static let q8DownloadURLString: String = "https://www.modelscope.cn/models/IndexTeam/Index-Translate-2B-GGUF/resolve/master/Index-Translate-2B.Q8_0.gguf"
    static let hfMirrorQ8URLString: String = "https://hf-mirror.com/IndexTeam/Index-Translate-2B-GGUF/resolve/main/Index-Translate-2B.Q8_0.gguf?download=true"
    static let hfOfficialQ8URLString: String = "https://huggingface.co/IndexTeam/Index-Translate-2B-GGUF/resolve/main/Index-Translate-2B.Q8_0.gguf"
    static let q8DownloadCandidates: [String] = [q8DownloadURLString, hfMirrorQ8URLString, hfOfficialQ8URLString]

    /// 模型页（给「手动下载」用，浏览器打开可直接点下载）
    static let modelScopePageURLString: String = "https://www.modelscope.cn/models/IndexTeam/Index-Translate-2B-GGUF"
    static let huggingFacePageURLString: String = "https://huggingface.co/IndexTeam/Index-Translate-2B-GGUF"

    /// 官方直连（不走镜像），镜像不通时可在 App 里粘这个
    static let officialDownloadURLString: String = "https://huggingface.co/IndexTeam/Index-Translate-2B-GGUF/resolve/main/Index-Translate-2B.Q4_K_M.gguf?download=true"
    static let officialQ8DownloadURLString: String = "https://huggingface.co/IndexTeam/Index-Translate-2B-GGUF/resolve/main/Index-Translate-2B.Q8_0.gguf?download=true"

    /// 默认下载地址，保持等于 q4DownloadURLString
    static let defaultDownloadURLString: String = "https://hf-mirror.com/IndexTeam/Index-Translate-2B-GGUF/resolve/main/Index-Translate-2B.Q4_K_M.gguf?download=true"

    /// 用户选中的模型文件名存这个 key
    private static let selectedModelDefaultsKey: String = "ITXSelectedModel"

    // MARK: - 位置

    /// App 沙盒的 Documents 目录。
    static var documentsDirectory: URL {
        let urls: [URL] = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        if let first: URL = urls.first {
            return first
        }
        let home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return home.appendingPathComponent("Documents", isDirectory: true)
    }

    // MARK: - 多模型列表与选择

    /// Documents 下所有 .gguf，按体积降序（同体积按文件名升序，保证顺序稳定）。
    private static let serverFolder = "ServerModels"
    private static var serverDirectory: URL {
        documentsDirectory.appendingPathComponent(serverFolder, isDirectory: true)
    }

    static func listModels() -> [ModelEntry] {
        listModels(in: documentsDirectory, prefix: "")
    }

    static func listServerModels() -> [ModelEntry] {
        listModels(in: serverDirectory, prefix: serverFolder + "/") + listModels()
    }

    private static func listModels(in directory: URL, prefix: String) -> [ModelEntry] {
        let fileManager: FileManager = FileManager.default

        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let entries: [URL] = try? fileManager.contentsOfDirectory(at: directory,
                                                                       includingPropertiesForKeys: keys,
                                                                       options: [.skipsHiddenFiles]) else {
            return []
        }

        var models: [ModelEntry] = []
        models.reserveCapacity(entries.count)
        for entry: URL in entries {
            if entry.pathExtension.lowercased() != "gguf" {
                continue
            }
            let values: URLResourceValues? = try? entry.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == false {
                continue
            }
            let fileSize: Int64 = Int64(values?.fileSize ?? 0)
            models.append(ModelEntry(url: entry,
                                     name: prefix + entry.lastPathComponent,
                                     sizeBytes: fileSize))
        }

        models.sort { (lhs: ModelEntry, rhs: ModelEntry) -> Bool in
            if lhs.sizeBytes != rhs.sizeBytes {
                return lhs.sizeBytes > rhs.sizeBytes
            }
            return lhs.name < rhs.name
        }
        return models
    }

    /// 用户选中的模型文件名（UserDefaults key "ITXSelectedModel"，空串视为未选）。
    static func selectedModelName() -> String? {
        let stored: String? = UserDefaults.standard.string(forKey: selectedModelDefaultsKey)
        guard let name: String = stored else {
            return nil
        }
        if name.isEmpty {
            return nil
        }
        return name
    }

    /// 记住用户选中的模型文件名。
    static func selectModel(name: String) {
        UserDefaults.standard.set(name, forKey: selectedModelDefaultsKey)
    }

    /// 找模型：有选中且文件仍在 → 它；否则 → 体积最大的 .gguf；再否则 nil。
    static func locateModel() -> URL? {
        let fileManager: FileManager = FileManager.default
        let directory: URL = documentsDirectory

        // 1) 用户选中的模型（文件被删了就忽略，走回退）
        if let selectedName: String = selectedModelName() {
            let selectedURL: URL = directory.appendingPathComponent(selectedName, isDirectory: false)
            if fileManager.fileExists(atPath: selectedURL.path) {
                return selectedURL
            }
        }

        // 2) 回退：体积最大的 .gguf（Q8 比 Q4 大，用户放进 Q8 后自然成为默认）
        if let largest: ModelEntry = listModels().first {
            return largest.url
        }

        return nil
    }

    // MARK: - 导入

    static func importServerModel(from source: URL) throws -> String {
        let url = try importModel(from: source, forServer: true)
        return serverFolder + "/" + url.lastPathComponent
    }

    static func importModel(from source: URL, forServer: Bool = false) throws -> URL {
        let fileManager: FileManager = FileManager.default
        let directory: URL = forServer ? serverDirectory : documentsDirectory
        let fileName: String = sanitizedModelFileName(from: source.lastPathComponent)
        let destination: URL = directory.appendingPathComponent(fileName, isDirectory: false)

        if source.standardizedFileURL == destination.standardizedFileURL {
            return destination
        }

        let accessing: Bool = source.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                source.stopAccessingSecurityScopedResource()
            }
        }

        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        }
        if forServer && fileManager.fileExists(atPath: destination.path) {
            // 保留之前导入的同名模型。
            let stem = destination.deletingPathExtension().lastPathComponent
            var index = 2
            var candidate: URL
            repeat {
                candidate = directory.appendingPathComponent("\(stem)-\(index).gguf")
                index += 1
            } while fileManager.fileExists(atPath: candidate.path)
            try fileManager.copyItem(at: source, to: candidate)
            return candidate
        }
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: source, to: destination)
        return destination
    }

    // MARK: - 下载

    /// 依次尝试多个下载源（默认顺序 ModelScope → hf-mirror → HuggingFace），
    /// 任一成功即返回；全失败时抛出的错误里带上每个源的失败原因，方便在 App 里直接看到。
    static func downloadModel(candidates: [String],
                              progress: @escaping @Sendable (Double) -> Void,
                              bytes: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> URL {
        guard !candidates.isEmpty else {
            throw modelError("没有可用的下载源")
        }
        var failures: [String] = []
        for (index, urlString) in candidates.enumerated() {
            do {
                return try await downloadModel(from: urlString, progress: progress, bytes: bytes)
            } catch {
                let host: String = URL(string: urlString)?.host ?? urlString
                failures.append("源 \(index + 1)（\(host)）：\(error.localizedDescription)")
                progress(0)
            }
        }
        throw modelError("模型下载失败，已尝试 \(candidates.count) 个源：\n" + failures.joined(separator: "\n"))
    }

    /// 官方文件的字节数（服务器没给 Content-Length 时用来算进度）。
    private static let knownSizeBytes: [String: Int64] = [
        "Index-Translate-2B.Q4_K_M.gguf": 1312164352,
        "Index-Translate-2B.Q8_0.gguf": 2076674560,
    ]

    /// 下载模型：自己分块收流写盘（不再用 URLSession.download 的 async 版，
    /// 那条路在真机上不回调 didWriteData，进度条会一直停在 0）。
    /// 目标文件名从 URL 的 lastPathComponent 推导（忽略 ?download=true 这类 query），
    /// 完成后替换 Documents 里的同名文件，并自动选中这个模型。
    /// 失败抛 domain 为 "ITXModelStore" 的中文 NSError。
    static func downloadModel(from urlString: String,
                              progress: @escaping @Sendable (Double) -> Void,
                              bytes: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> URL {
        guard let url: URL = URL(string: urlString),
              let scheme: String = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw modelError("下载地址无效")
        }

        // URL.path 不含 query，所以 ?download=true 不会混进文件名。
        let rawName: String = url.lastPathComponent
        let fileName: String = rawName.isEmpty ? modelFileName : sanitizedModelFileName(from: rawName)

        let tempURL: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("itx-\(UUID().uuidString).part")

        let downloader: ChunkDownloader
        do {
            downloader = try ChunkDownloader(tempURL: tempURL,
                                             expected: knownSizeBytes[fileName] ?? 0,
                                             progress: progress,
                                             bytes: bytes)
        } catch {
            throw modelError("无法创建临时文件：\(error.localizedDescription)")
        }

        do {
            try await downloader.run(url: url)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw modelError("模型下载失败：\(error.localizedDescription)")
        }

        let fileManager: FileManager = FileManager.default
        let directory: URL = documentsDirectory
        let destination: URL = directory.appendingPathComponent(fileName, isDirectory: false)

        do {
            if !fileManager.fileExists(atPath: directory.path) {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            }
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            do {
                try fileManager.moveItem(at: tempURL, to: destination)
            } catch {
                // 兜底：跨卷之类 move 失败时改为复制
                try fileManager.copyItem(at: tempURL, to: destination)
                try? fileManager.removeItem(at: tempURL)
            }
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw modelError("模型文件保存失败：\(error.localizedDescription)")
        }

        // 下载完成自动把新文件设为选中，App 重新 locate 时就直接用它。
        selectModel(name: fileName)
        progress(1.0)
        return destination
    }

    // MARK: - 展示

    /// 把字节数显示成一位小数的 GB / MB。
    static func humanSize(_ bytes: Int64) -> String {
        let mb: Double = 1024.0 * 1024.0
        let gb: Double = mb * 1024.0
        let value: Double = Double(max(0, bytes))
        if value >= gb {
            return String(format: "%.1f GB", value / gb)
        }
        return String(format: "%.1f MB", value / mb)
    }

    // MARK: - 内部

    /// 文件名清洗：去掉路径分隔符，只保留 [A-Za-z0-9._ -]，其余替换成 "_"；
    /// 清理后没有有效名字就用 "model"；后缀不是 .gguf 时补 ".gguf"。
    private static func sanitizedModelFileName(from proposedName: String) -> String {
        var name: String = proposedName

        // 1) 去掉路径分隔符（正常来自 lastPathComponent，这里再兜一层）
        name = name.replacingOccurrences(of: "/", with: "")
        name = name.replacingOccurrences(of: "\\", with: "")

        // 2) 非 [A-Za-z0-9._ -] 的字符替换成 "_"
        name = name.replacingOccurrences(of: "[^A-Za-z0-9._ -]",
                                         with: "_",
                                         options: .regularExpression)

        // 3) 去首尾空白
        name = name.trimmingCharacters(in: .whitespaces)

        // 4) 空名 / 只剩点号、下划线、空格 → 用 "model" 兜底
        let stem: String = name.trimmingCharacters(in: CharacterSet(charactersIn: ". _"))
        if stem.isEmpty {
            name = "model"
        }

        // 5) 后缀不是 .gguf → 补上
        if !name.lowercased().hasSuffix(".gguf") {
            name = name + ".gguf"
        }
        return name
    }

    private static func modelError(_ message: String, code: Int = -1) -> NSError {
        return NSError(domain: "ITXModelStore",
                       code: code,
                       userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// 分块下载器：URLSessionDataTask + URLSessionDataDelegate，边收边写盘。
    /// 用它的原因：`URLSession.download(from:delegate:)` 的 async 版在真机上
    /// 不回调 didWriteData，导致下载进度一直是 0（用户以为没在下载）。
    private final class ChunkDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {

        private let stateLock: NSLock = NSLock()
        private let tempURL: URL
        private let expectedFallback: Int64
        private let progress: @Sendable (Double) -> Void
        private let bytes: @Sendable (Int64, Int64) -> Void
        private var handle: FileHandle?
        private var received: Int64 = 0
        private var expected: Int64 = 0
        private var head: Data = Data()
        private var failure: Error?
        private var continuation: CheckedContinuation<Void, Error>?
        private var session: URLSession?

        init(tempURL: URL,
             expected: Int64,
             progress: @escaping @Sendable (Double) -> Void,
             bytes: @escaping @Sendable (Int64, Int64) -> Void) throws {
            self.tempURL = tempURL
            self.expectedFallback = expected
            self.progress = progress
            self.bytes = bytes
            self.expected = expected
            super.init()
            FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            self.handle = try FileHandle(forWritingTo: tempURL)
        }

        func run(url: URL) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.continuation = cont
                var request = URLRequest(url: url)
                request.timeoutInterval = 60
                request.setValue("ITXTranslate/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
                let config: URLSessionConfiguration = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 60 * 60
                let session: URLSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                self.session = session
                session.dataTask(with: request).resume()
            }
            self.session?.finishTasksAndInvalidate()
            self.session = nil
            try? self.handle?.close()
            self.handle = nil

            if let failure: Error = self.failure {
                throw failure
            }
            // 校验：必须是 GGUF（防止把错误页/登录页当成模型存下来）
            let magic: String = String(data: self.head.prefix(4), encoding: .ascii) ?? ""
            guard magic == "GGUF" else {
                throw ModelStore.modelError("下载到的不是 GGUF 模型文件（可能是错误页），换一个下载源再试")
            }
            if self.expected > 0 && self.received < self.expected {
                throw ModelStore.modelError("下载不完整（\(ModelStore.humanSize(self.received)) / \(ModelStore.humanSize(self.expected))）")
            }
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http: HTTPURLResponse = response as? HTTPURLResponse {
                if http.statusCode < 200 || http.statusCode >= 300 {
                    self.failure = ModelStore.modelError("下载失败（HTTP \(http.statusCode)）")
                    completionHandler(.cancel)
                    return
                }
                if http.expectedContentLength > 0 {
                    self.expected = http.expectedContentLength
                }
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            guard let handle: FileHandle = self.handle else { return }
            if self.head.count < 4 {
                self.head.append(data.prefix(4 - self.head.count))
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                self.failure = ModelStore.modelError("写文件失败：\(error.localizedDescription)")
                dataTask.cancel()
                return
            }
            self.received += Int64(data.count)
            let total: Int64 = self.expected > 0 ? self.expected : self.expectedFallback
            if total > 0 {
                self.progress(min(0.995, Double(self.received) / Double(total)))
                self.bytes(self.received, total)
            } else {
                self.bytes(self.received, 0)
            }
        }

        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            stateLock.lock()
            if let error: Error = error, self.failure == nil {
                self.failure = ModelStore.modelError(error.localizedDescription)
            }
            let cont = self.continuation
            self.continuation = nil
            stateLock.unlock()
            cont?.resume()
        }
    }
}

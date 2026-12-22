// 实验面板可见时才定时刷新设备温度和可用内存。
import Combine
import Foundation

@MainActor
final class LongRunDiagnostics: ObservableObject {

    @Published var thermalStateText: String = "正常"
    @Published var availableMemoryBytes: UInt64 = 0
    private var telemetryTimer: Timer?
    init() {
        refreshHardwareTelemetry()
    }

    deinit {
        telemetryTimer?.invalidate()
    }

    var availableMemoryText: String {
        guard availableMemoryBytes > 0 else { return "未知" }
        return ModelStore.humanSize(Int64(availableMemoryBytes))
    }

    func refreshHardwareTelemetry() {
        let state = ProcessInfo.processInfo.thermalState
        thermalStateText = Self.describeThermalState(state)
        availableMemoryBytes = LlamaTranslator.availableMemoryBytes
    }

    static func describeThermalState(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal:  return "正常（Nominal）"
        case .fair:     return "轻度发热（Fair）"
        case .serious:  return "严重发热（Serious，可能降频）"
        case .critical: return "过热保护（Critical，强烈建议降温）"
        @unknown default:
            return "未知"
        }
    }

    /// 评估选中模型文件大小 + 上下文 KV Cache 相对当前剩余 Jetsam 内存的风险。
    func memoryAssessment(forModelBytes bytes: Int64, contextLength: Int32 = 8192) -> (level: String, detail: String) {
        guard availableMemoryBytes > 0, bytes > 0 else {
            return ("未知", "无法读取当前可用内存。")
        }
        // 经验估算：权重与 Metal 工作区约 1.2x 文件大小 + KV Cache（按模型规模估算每 1K ctx 约 64–150 MB）
        let isLargeModel = bytes >= 3_500_000_000
        let kvBytesPer1K: Double = isLargeModel ? 140.0 * 1024 * 1024 : 72.0 * 1024 * 1024
        let kvNeed = (Double(max(contextLength, 2048)) / 1024.0) * kvBytesPer1K
        let estimatedNeed = Double(bytes) * 1.2 + kvNeed
        let avail = Double(availableMemoryBytes)
        let ratio = estimatedNeed / max(avail, 1.0)
        let needStr = ModelStore.humanSize(Int64(estimatedNeed))
        if ratio < 0.65 {
            return ("充裕", "模型+\(contextLength / 1024)K KV 预计占用约 \(needStr)，当前剩余可用 \(availableMemoryText)，可稳定运行。")
        } else if ratio < 0.90 {
            return ("偏紧", "模型+\(contextLength / 1024)K KV 预计占用约 \(needStr)，接近剩余可用 \(availableMemoryText)，建议开启「启动服务时释放翻译模型」或选用 8K/16K 上下文。")
        } else {
            return ("高风险", "模型+\(contextLength / 1024)K KV 预计占用约 \(needStr)，超过或紧贴剩余可用 \(availableMemoryText)，可能触发 iOS Jetsam 闪退，建议调低上下文长度或换用 Q4_K_M。")
        }
    }

    func stopTelemetryTimer() {
        telemetryTimer?.invalidate()
        telemetryTimer = nil
    }

    func startTelemetryTimer() {
        guard telemetryTimer == nil else { return }
        refreshHardwareTelemetry()
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshHardwareTelemetry()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        telemetryTimer = timer
    }
}

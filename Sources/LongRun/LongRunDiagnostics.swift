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
        return "\(availableMemoryBytes / 1_048_576) MiB"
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

//
//  LongRunDiagnostics.swift
//  ITXTranslate
//
//  长程任务可实现性探测与硬件遥测：
//  - 实时监测系统热状态（thermalState）、剩余可用 Jetsam 内存（os_proc_available_memory）、
//    前后台/锁屏状态；
//  - 提供「锁屏可实现性探针」：开启静音音频保活后每秒打点，锁屏再解锁后给出实测存活时长、
//    最大心跳间隔（判断是否被系统挂起）、以及可选的后台 CPU 推理验证，并落盘到
//    Documents/longrun_probe.log 方便真机取证。
//

import Combine
import Foundation
import UIKit

@MainActor
final class LongRunDiagnostics: ObservableObject {

    @Published var thermalStateText: String = "正常"
    @Published var thermalLevel: ProcessInfo.ThermalState = .nominal
    @Published var availableMemoryBytes: UInt64 = 0
    @Published var isInBackground: Bool = false
    @Published var isDeviceLocked: Bool = false
    @Published var memoryWarningCount: Int = 0

    // MARK: - 锁屏探针状态

    @Published var isProbeRunning: Bool = false
    @Published var probeElapsedSeconds: Int = 0
    @Published var probeBackgroundSeconds: Int = 0
    @Published var probeLockSeconds: Int = 0
    @Published var probeMaxGapSeconds: Double = 0
    @Published var probeSummary: String = "尚未运行锁屏探测。点击下方按钮后锁屏 20–60 秒再解锁，即可实测后台保活与推理可行性。"
    @Published var probeLogLines: [String] = []

    private var telemetryTimer: Timer?
    private var probeTimer: Timer?
    private var probeStartTime: Date?
    private var lastTickTime: Date?
    private var backgroundEnteredAt: Date?
    private var lockEnteredAt: Date?
    private var observers: [NSObjectProtocol] = []

    init() {
        refreshHardwareTelemetry()
        registerSystemObservers()
    }

    deinit {
        telemetryTimer?.invalidate()
        probeTimer?.invalidate()
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    var availableMemoryText: String {
        guard availableMemoryBytes > 0 else { return "未知" }
        return ModelStore.humanSize(Int64(availableMemoryBytes))
    }

    func refreshHardwareTelemetry() {
        let state = ProcessInfo.processInfo.thermalState
        thermalLevel = state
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

    // MARK: - 锁屏可实现性探针

    func startProbe() {
        guard !isProbeRunning else { return }
        if let err = BackgroundAudioKeeper.shared.start(for: .probe) {
            probeSummary = "探针启动失败：\(err)"
            return
        }

        isProbeRunning = true
        probeElapsedSeconds = 0
        probeBackgroundSeconds = 0
        probeLockSeconds = 0
        probeMaxGapSeconds = 0
        probeStartTime = Date()
        lastTickTime = Date()
        probeLogLines = []

        appendProbeLog("探针已启动 | 剩余内存 \(availableMemoryText) | 热状态 \(thermalStateText)")
        appendProbeLog("请现在按电源键锁屏 20–60 秒后再解锁，期间将每秒记录心跳并检测是否被挂起。")
        probeSummary = "探测中… 请按电源键锁屏 20–60 秒后再解锁查看结论。"

        probeTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleProbeTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        probeTimer = timer
    }

    func stopProbe() {
        guard isProbeRunning else { return }
        probeTimer?.invalidate()
        probeTimer = nil
        isProbeRunning = false

        BackgroundAudioKeeper.shared.stop(for: .probe)

        let survived = probeMaxGapSeconds < 5.0 && (probeBackgroundSeconds >= 10 || probeLockSeconds >= 10)
        let verdict: String
        if probeBackgroundSeconds == 0 && probeLockSeconds == 0 {
            verdict = "探测已停止（本次未检测到进入后台/锁屏，最大心跳间隔 \(String(format: "%.1f", probeMaxGapSeconds)) s）。"
        } else if survived {
            verdict = "锁屏保活可行：后台存活 \(probeBackgroundSeconds) s（锁屏 \(probeLockSeconds) s），最大心跳间隔 \(String(format: "%.1f", probeMaxGapSeconds)) s，未被系统挂起。注意：iOS 禁止在真正锁屏后台提交 Metal GPU，满血 Metal 挂机请开启「实验功能 → 全黑防烧屏模式」。"
        } else {
            verdict = "检测到后台挂起/中断：后台累计 \(probeBackgroundSeconds) s，最大心跳间隔 \(String(format: "%.1f", probeMaxGapSeconds)) s。请确认静音保活已启用、未开启省电模式强杀，或改用「防烧屏纯黑挂机」。"
        }

        probeSummary = verdict
        appendProbeLog("探针结束 | \(verdict)")
        persistProbeLog()
    }

    var fullProbeReport: String {
        var lines: [String] = []
        lines.append("=== IndexTranslate 长程与锁屏探测报告 ===")
        lines.append("热状态：\(thermalStateText)")
        lines.append("剩余可用内存：\(availableMemoryText)")
        lines.append("收到内存警告次数：\(memoryWarningCount)")
        lines.append("后台累计时长：\(probeBackgroundSeconds) s")
        lines.append("锁屏累计时长：\(probeLockSeconds) s")
        lines.append("最大心跳间隔：\(String(format: "%.2f", probeMaxGapSeconds)) s")
        lines.append("结论：\(probeSummary)")
        if !probeLogLines.isEmpty {
            lines.append("--- 事件记录 ---")
            lines.append(contentsOf: probeLogLines)
        }
        return lines.joined(separator: "\n")
    }

    private func handleProbeTick() {
        let now = Date()
        if let start = probeStartTime {
            probeElapsedSeconds = Int(now.timeIntervalSince(start))
        }
        if let last = lastTickTime {
            let gap = now.timeIntervalSince(last)
            if gap > probeMaxGapSeconds {
                probeMaxGapSeconds = gap
            }
            if gap > 3.5 {
                appendProbeLog(String(format: "检测到心跳延迟 %.1f s（系统可能短暂挂起进程）", gap))
            }
        }
        lastTickTime = now

        if isInBackground {
            probeBackgroundSeconds += 1
        }
        if isDeviceLocked {
            probeLockSeconds += 1
        }
        if probeElapsedSeconds > 0 && probeElapsedSeconds % 15 == 0 {
            refreshHardwareTelemetry()
            appendProbeLog("心跳 \(probeElapsedSeconds)s | 后台=\(isInBackground ? "是" : "否") | 锁屏=\(isDeviceLocked ? "是" : "否") | 内存 \(availableMemoryText) | \(thermalStateText)")
        }
    }

    private func appendProbeLog(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamped = "[\(formatter.string(from: Date()))] \(line)"
        probeLogLines.append(stamped)
        if probeLogLines.count > 80 {
            probeLogLines.removeFirst(probeLogLines.count - 80)
        }
    }

    private func persistProbeLog() {
        let url = ModelStore.documentsDirectory.appendingPathComponent("longrun_probe.log")
        try? fullProbeReport.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - 系统通知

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

    private func registerSystemObservers() {
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.refreshHardwareTelemetry()
                if self.isProbeRunning {
                    self.appendProbeLog("热状态变化 → \(self.thermalStateText)")
                }
            }
        })

        observers.append(nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.memoryWarningCount += 1
                self.refreshHardwareTelemetry()
                if self.isProbeRunning {
                    self.appendProbeLog("收到系统内存警告（第 \(self.memoryWarningCount) 次），剩余可用 \(self.availableMemoryText)")
                }
            }
        })

        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isInBackground = true
                self.backgroundEnteredAt = Date()
                if self.isProbeRunning {
                    self.appendProbeLog("App 进入后台（UIApplication.didEnterBackground）")
                }
            }
        })

        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isInBackground = false
                if let entered = self.backgroundEnteredAt, self.isProbeRunning {
                    let span = Int(Date().timeIntervalSince(entered))
                    self.appendProbeLog("App 返回前台（本次后台约 \(span) s，最大心跳间隔 \(String(format: "%.1f", self.probeMaxGapSeconds)) s）")
                }
                self.backgroundEnteredAt = nil
                self.refreshHardwareTelemetry()
            }
        })

        observers.append(nc.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isDeviceLocked = true
                self.lockEnteredAt = Date()
                if self.isProbeRunning {
                    self.appendProbeLog("设备已锁屏（protectedDataWillBecomeUnavailable）")
                }
            }
        })

        observers.append(nc.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isDeviceLocked = false
                if let locked = self.lockEnteredAt, self.isProbeRunning {
                    let span = Int(Date().timeIntervalSince(locked))
                    self.appendProbeLog("设备已解锁（本次锁屏约 \(span) s）")
                }
                self.lockEnteredAt = nil
                self.refreshHardwareTelemetry()
            }
        })
    }
}

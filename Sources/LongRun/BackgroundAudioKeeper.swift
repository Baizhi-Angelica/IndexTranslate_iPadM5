//
//  BackgroundAudioKeeper.swift
//  ITXTranslate
//
//  静音音频后台保活器（依赖 Info.plist 的 UIBackgroundModes: audio）。
//
//  用途：
//  - 在局域网 LLM 服务或长程任务运行期间，维持一个极低开销的静音 AVAudioSourceNode 播放流，
//    让 iPadOS 在锁屏或切到后台后不会立刻挂起进程，从而保持局域网 TCP 监听存活。
//  - 使用 .playback + .mixWithOthers，不打断其他 App 的音乐或播客。
//  - 与 ASR 录音协同：当语音识别正在录音时自动让出 AVAudioSession（录音本身已满足后台音频保活），
//    录音停止后自动恢复静音保活。
//

import AVFoundation
import Foundation

final class BackgroundAudioKeeper: @unchecked Sendable {

    static let shared = BackgroundAudioKeeper()

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    enum Owner { case server, probe }
    private var owners: Set<Owner> = []
    private var isRequested: Bool { !owners.isEmpty }
    private var isSuspendedForASR: Bool = false
    private var isEngineRunning: Bool = false
    private var observersRegistered: Bool = false

    private init() {
        registerObservers()
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRequested && (isEngineRunning || isSuspendedForASR)
    }

    /// 请求开启后台静音保活。返回 nil 表示成功，返回字符串表示错误信息。
    @discardableResult
    func start(for owner: Owner) -> String? {
        lock.lock()
        owners.insert(owner)
        if isSuspendedForASR {
            lock.unlock()
            return nil
        }
        if isEngineRunning {
            lock.unlock()
            return nil
        }
        lock.unlock()
        let error = startEngineLocked()
        if error != nil { stop(for: owner) }
        return error
    }

    /// 停止后台静音保活。
    func stop(for owner: Owner) {
        lock.lock()
        owners.remove(owner)
        guard owners.isEmpty else {
            lock.unlock()
            return
        }
        let wasRunning = isEngineRunning
        let currentEngine = engine
        engine = nil
        sourceNode = nil
        isEngineRunning = false
        lock.unlock()

        if wasRunning {
            currentEngine?.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    /// ASR 开始录音前调用：让出 AVAudioSession（ASR 的 .record 会话本身已保持后台存活）。
    func suspendForASR() {
        lock.lock()
        isSuspendedForASR = true
        let currentEngine = engine
        engine = nil
        sourceNode = nil
        isEngineRunning = false
        lock.unlock()

        currentEngine?.stop()
    }

    /// ASR 停止录音后调用：若仍有保活需求则自动恢复静音保活。
    func resumeAfterASR() {
        lock.lock()
        isSuspendedForASR = false
        let shouldRestart = isRequested && !isEngineRunning
        lock.unlock()

        if shouldRestart {
            _ = startEngineLocked()
        }
    }

    private func startEngineLocked() -> String? {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let audioEngine = AVAudioEngine()
            // 极低开销单声道 8 kHz 静音帧，全 0.0 零振幅，既满足系统音频保活又无任何声音
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1) else {
                return "无法创建静音音频格式"
            }
            let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                for buf in abl {
                    if let data = buf.mData {
                        memset(data, 0, Int(buf.mDataByteSize))
                    }
                }
                return noErr
            }
            audioEngine.attach(node)
            audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
            audioEngine.mainMixerNode.outputVolume = 0.0
            audioEngine.prepare()
            try audioEngine.start()

            lock.lock()
            // 若在启动过程中被外部 stop 或 ASR 抢占，则立刻清理
            if !isRequested || isSuspendedForASR {
                lock.unlock()
                audioEngine.stop()
                return nil
            }
            engine = audioEngine
            sourceNode = node
            isEngineRunning = true
            lock.unlock()
            return nil
        } catch {
            return "后台静音保活启动失败：\(error.localizedDescription)"
        }
    }

    private func registerObservers() {
        lock.lock()
        if observersRegistered {
            lock.unlock()
            return
        }
        observersRegistered = true
        lock.unlock()

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self = self,
                  let userInfo = notification.userInfo,
                  let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            if type == .ended {
                self.lock.lock()
                let shouldRecover = self.isRequested && !self.isSuspendedForASR
                self.isEngineRunning = false
                let oldEngine = self.engine
                self.engine = nil
                self.sourceNode = nil
                self.lock.unlock()

                oldEngine?.stop()
                if shouldRecover {
                    _ = self.startEngineLocked()
                }
            }
        }
    }
}

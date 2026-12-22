//
//  BurnInGuardView.swift
//  ITXTranslate
//
//  iPad Tandem OLED 防烧屏纯黑熄屏模式：
//  - 全屏纯黑（#000000），在 OLED 屏幕上绝大部分像素完全熄灭；
//  - 保持 App 处于前台，供 Metal 推理使用；
//  - 使用白字标注「双击屏幕退出」，并持续平滑滚动/漂移位置，
//    避免任何静态像素长期点亮造成烧屏；
//  - 可选自动调低屏幕亮度并在退出/切后台时自动恢复。
//

import SwiftUI
import UIKit

struct BurnInGuardView: View {

    let statusLine: String
    let detailLine: String
    let dimBrightnessOnEnter: Bool
    let onExit: () -> Void

    @State private var clockText: String = ""
    @State private var savedBrightness: CGFloat?
    @State private var startDate: Date = Date()
    @State private var clockTimer: Timer?

    var body: some View {
        GeometryReader { geometry in
            let textWidth = max(0, min(geometry.size.width - 32, 360))
            let safeW = max(0, min(geometry.size.width * 0.34, (geometry.size.width - textWidth) / 2 - 8))
            let safeH = max(0, min(geometry.size.height * 0.34, geometry.size.height / 2 - 92))

            TimelineView(.animation(minimumInterval: 1.0 / 15.0)) { timeline in
                let elapsed = timeline.date.timeIntervalSince(startDate)
                // 李萨如（Lissajous）双频平滑轨迹：持续缓慢滚动遍历屏幕安全区域，绝不停留于同一像素
                let offsetX = CGFloat(sin(elapsed * 0.019)) * safeW
                let offsetY = CGFloat(cos(elapsed * 0.013)) * safeH

                ZStack {
                    Color.black
                        .ignoresSafeArea()

                    VStack(spacing: 8) {
                        Text("双击屏幕任意位置退出")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.white)

                        Text(clockText)
                            .font(.system(size: 28, weight: .light, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.90))

                        Text(statusLine)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(Color.white.opacity(0.82))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)

                        if !detailLine.isEmpty {
                            Text(detailLine)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.76))
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: textWidth)
                    .offset(x: offsetX, y: offsetY)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            restoreBrightness()
            onExit()
        }
        .onAppear {
            startDate = Date()
            updateClock()
            dimIfNeeded()
            let t = Timer(timeInterval: 30.0, repeats: true) { _ in
                updateClock()
            }
            RunLoop.main.add(t, forMode: .common)
            clockTimer = t
        }
        .onDisappear {
            clockTimer?.invalidate()
            clockTimer = nil
            restoreBrightness()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            dimIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            restoreBrightness()
        }
    }

    private func updateClock() {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        clockText = formatter.string(from: Date())
    }

    private func dimIfNeeded() {
        guard dimBrightnessOnEnter, savedBrightness == nil,
              UIApplication.shared.applicationState == .active else { return }
        savedBrightness = UIScreen.main.brightness
        UIScreen.main.brightness = min(UIScreen.main.brightness, 0.20)
    }

    private func restoreBrightness() {
        if let original = savedBrightness {
            UIScreen.main.brightness = original
            savedBrightness = nil
        }
    }
}

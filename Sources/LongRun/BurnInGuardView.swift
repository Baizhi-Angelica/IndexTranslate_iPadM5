//
//  BurnInGuardView.swift
//  ITXTranslate
//
//  iPad Tandem OLED 防烧屏纯黑熄屏遮罩：
//  - 全屏纯黑（#000000），在 OLED 屏幕上像素完全关闭、零发光、防烧屏；
//  - 保持 App 处于前台（Metal GPU 满血不降频、不被 iOS 后台拦截）；
//  - 可选自动调低屏幕亮度并在退出/切后台时自动恢复；
//  - 极低亮度状态文字每 60 秒平滑漂移像素位置，避免任何静态元素残影；
//  - 支持「全黑无字」模式（100% 像素关闭，双击屏幕唤醒）。
//

import SwiftUI
import UIKit

struct BurnInGuardView: View {

    let statusLine: String
    let detailLine: String
    let dimBrightnessOnEnter: Bool
    let pureBlackZeroPixels: Bool
    let onExit: () -> Void

    @State private var clockText: String = ""
    @State private var driftIndex: Int = 0
    @State private var savedBrightness: CGFloat?
    @State private var hintVisible: Bool = true
    @State private var timer: Timer?

    /// 9 宫格微漂移偏移量（pt），每 60 秒轮换一次，防止任何像素长时间点亮
    private static let driftOffsets: [CGSize] = [
        CGSize(width: 0, height: 0),
        CGSize(width: -90, height: -70),
        CGSize(width: 85, height: -55),
        CGSize(width: -70, height: 80),
        CGSize(width: 95, height: 65),
        CGSize(width: 0, height: -95),
        CGSize(width: -105, height: 15),
        CGSize(width: 100, height: -15),
        CGSize(width: 15, height: 95),
    ]

    var body: some View {
        ZStack {
            // 纯黑背景：Tandem OLED 像素完全熄灭
            Color.black
                .ignoresSafeArea()

            if !pureBlackZeroPixels {
                VStack(spacing: 10) {
                    Text(clockText)
                        .font(.system(size: 36, weight: .light, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.22))

                    Text(statusLine)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.20))
                        .multilineTextAlignment(.center)

                    if !detailLine.isEmpty {
                        Text(detailLine)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.16))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }

                    if hintVisible {
                        Text("双击屏幕任意位置唤醒")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.white.opacity(0.18))
                            .padding(.top, 14)
                    }
                }
                .padding(.horizontal, 32)
                .offset(Self.driftOffsets[driftIndex % Self.driftOffsets.count])
                .animation(.easeInOut(duration: 1.2), value: driftIndex)
            } else if hintVisible {
                // 全黑无字模式：仅在前 4 秒提示一次双击唤醒，之后 100% 像素全黑
                Text("已进入全黑防烧屏模式 · 双击屏幕唤醒")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.white.opacity(0.20))
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            restoreBrightness()
            onExit()
        }
        .onAppear {
            updateClock()
            if dimBrightnessOnEnter {
                savedBrightness = UIScreen.main.brightness
                UIScreen.main.brightness = 0.01
            }
            // 4 秒后隐藏唤醒提示，进一步减少发光像素
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                withAnimation(.easeOut(duration: 0.6)) {
                    hintVisible = false
                }
            }
            let t = Timer(timeInterval: 60.0, repeats: true) { _ in
                updateClock()
                driftIndex = (driftIndex + 1) % Self.driftOffsets.count
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
            restoreBrightness()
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

    private func restoreBrightness() {
        if let original = savedBrightness {
            UIScreen.main.brightness = original
            savedBrightness = nil
        }
    }
}

import SwiftUI
import UIKit

/// 只旁听窗口输入，包含设置面板。拒绝接收事件，不参与按钮、滚动或选字识别。
struct InputObserver: UIViewRepresentable {
    let onInput: () -> Void

    final class ObserverView: UIView, UIGestureRecognizerDelegate {
        var onInput: (() -> Void)?
        private let observer = UITapGestureRecognizer()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observer.view?.removeGestureRecognizer(observer)
            observer.delegate = self
            window?.addGestureRecognizer(observer)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            onInput?()
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
            onInput?()
            return false
        }
    }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.onInput = onInput
    }
}

/// 只挪动内容，白底固定。最大偏移 2 pt，留在现有内边距内，不触发布局重排。
struct TranslationPixelShift: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = 0
    let hidden: Bool

    private static let positions: [CGPoint] = [
        .zero, CGPoint(x: 1, y: -1), CGPoint(x: 2, y: 0), CGPoint(x: 1, y: 1),
        CGPoint(x: 0, y: 2), CGPoint(x: -1, y: 1), CGPoint(x: -2, y: 0),
        CGPoint(x: -1, y: -1), CGPoint(x: 0, y: -2)
    ]

    func body(content: Content) -> some View {
        let position = Self.positions[step]
        let enabled = phase == .active && !hidden
        content.offset(x: position.x, y: position.y)
            .task(id: enabled) {
                guard enabled else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 2)) {
                        step = (step + 1) % Self.positions.count
                    }
                }
            }
    }
}

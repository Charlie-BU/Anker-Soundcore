import SwiftUI

enum BeanMotion {
    private static func settle(_ duration: Double) -> Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: duration)
    }

    static let press = Animation.easeOut(duration: 0.12)
    static let streamLine = Animation.timingCurve(0.24, 0.54, 0.28, 1, duration: 0.20)
    static let menu = settle(0.20)
    static let panel = settle(0.24)
}

extension AnyTransition {
    static var lift: AnyTransition { .offset(y: 8).combined(with: .opacity) }
    static var unfold: AnyTransition { .offset(y: -7).combined(with: .opacity) }
}

private struct WorkingShimmer: ViewModifier {
    let active: Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if active && phase == .active && !reduced && contrast != .increased {
            let base = Palette.inkSecondary
            let highlight = scheme == .dark ? Palette.ink : base.opacity(0.37)
            content.keyframeAnimator(initialValue: CGFloat(-0.55)) { text, center in
                text.foregroundStyle(LinearGradient(
                    colors: [base, highlight, base],
                    startPoint: UnitPoint(x: center - 0.48, y: 0.5),
                    endPoint: UnitPoint(x: center + 0.48, y: 0.5)
                ))
            } keyframes: { _ in
                LinearKeyframe(1.55, duration: 1.85)
                MoveKeyframe(-0.55)
            }
        } else {
            content
        }
    }
}

extension View {
    func workingShimmer(_ active: Bool = true) -> some View {
        modifier(WorkingShimmer(active: active))
    }
}

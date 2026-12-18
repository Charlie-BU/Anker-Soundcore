import SwiftUI

enum BeanPresenceState: Equatable {
    case offline
    case scanning
    case connected
    case recording
    case syncing
    case error

    var statusColor: Color {
        switch self {
        case .offline: Palette.inkTertiary
        case .scanning, .syncing: Palette.accent
        case .connected: Palette.success
        case .recording: Palette.recording
        case .error: Palette.danger
        }
    }
}

/// Procedural vector rendering of the Anker D3200 Recording Bean (23.2mm titanium coin form)
/// inspired by MausBot's time-sampled Canvas `Glyph`. Automatically pauses offscreen or in background.
struct BeanGlyph: View {
    var state: BeanPresenceState
    var size: CGFloat = 72
    var darkFinish: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme

    private var animates: Bool {
        !reduced && phase == .active && (state == .recording || state == .scanning || state == .syncing)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: size > 48 ? 1.0 / 60 : 1.0 / 30, paused: !animates)) { tick in
            BeanCanvas(
                state: state,
                size: size,
                useTitaniumDark: darkFinish || scheme == .dark,
                animates: animates,
                t: animates ? tick.date.timeIntervalSinceReferenceDate : 0
            )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct BeanCanvas: View {
    let state: BeanPresenceState
    let size: CGFloat
    let useTitaniumDark: Bool
    let animates: Bool
    let t: Double

    var body: some View {
        Canvas { context, bounds in
            let center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            let radius = min(bounds.width, bounds.height) * 0.42
            let pulse = animates ? (0.5 + 0.5 * sin(t * (state == .recording ? 3.2 : 2.4))) : 0.5

            if state == .recording || state == .scanning || state == .syncing {
                let haloRadius = radius * (1.12 + 0.14 * pulse)
                let haloRect = CGRect(
                    x: center.x - haloRadius,
                    y: center.y - haloRadius,
                    width: haloRadius * 2,
                    height: haloRadius * 2
                )
                context.fill(
                    Path(ellipseIn: haloRect),
                    with: .radialGradient(
                        Gradient(colors: [state.statusColor.opacity(0.28 * (0.5 + 0.5 * pulse)), .clear]),
                        center: center,
                        startRadius: radius * 0.75,
                        endRadius: haloRadius
                    )
                )
            }

            let bodyRect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            let circle = Path(ellipseIn: bodyRect)

            let topColor = useTitaniumDark ? Color(rgba: 0x3D4047FF) : Color(rgba: 0xF3F5F8FF)
            let midColor = useTitaniumDark ? Color(rgba: 0x26282DFF) : Color(rgba: 0xDCE0E7FF)
            let deepColor = useTitaniumDark ? Color(rgba: 0x17181BFF) : Color(rgba: 0xBFC5D0FF)

            context.fill(
                circle,
                with: .linearGradient(
                    Gradient(colors: [topColor, midColor, deepColor]),
                    startPoint: CGPoint(x: bodyRect.minX, y: bodyRect.minY),
                    endPoint: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY)
                )
            )

            context.stroke(
                circle,
                with: .linearGradient(
                    Gradient(colors: [
                        .white.opacity(useTitaniumDark ? 0.35 : 0.85),
                        .black.opacity(useTitaniumDark ? 0.55 : 0.18),
                    ]),
                    startPoint: CGPoint(x: bodyRect.minX, y: bodyRect.minY),
                    endPoint: CGPoint(x: bodyRect.maxX, y: bodyRect.maxY)
                ),
                lineWidth: max(1, size * 0.022)
            )

            let innerR = radius * 0.66
            let innerRect = CGRect(
                x: center.x - innerR,
                y: center.y - innerR,
                width: innerR * 2,
                height: innerR * 2
            )
            context.stroke(
                Path(ellipseIn: innerRect),
                with: .color(.white.opacity(useTitaniumDark ? 0.10 : 0.45)),
                lineWidth: max(0.75, size * 0.014)
            )

            let portR = max(1.1, size * 0.022)
            let portOffset = radius * 0.38
            for sign in [-1.0, 1.0] {
                let pt = CGPoint(x: center.x + CGFloat(sign) * portOffset * 0.62, y: center.y - portOffset * 0.72)
                let portRect = CGRect(x: pt.x - portR, y: pt.y - portR, width: portR * 2, height: portR * 2)
                context.fill(Path(ellipseIn: portRect), with: .color(.black.opacity(useTitaniumDark ? 0.65 : 0.35)))
            }

            let ledWidth = max(6, radius * 0.40)
            let ledHeight = max(2.5, radius * 0.11)
            let ledRect = CGRect(
                x: center.x - ledWidth / 2,
                y: center.y + radius * 0.40 - ledHeight / 2,
                width: ledWidth,
                height: ledHeight
            )
            let ledOpacity = state == .offline ? 0.25 : (animates ? 0.55 + 0.45 * pulse : 0.92)
            context.fill(
                Path(roundedRect: ledRect, cornerRadius: ledHeight / 2),
                with: .color(state.statusColor.opacity(ledOpacity))
            )
        }
    }
}

struct BatteryRing: View {
    let percent: Int?
    var charging: Bool = false
    var label: String
    var size: CGFloat = 68

    private var clamped: Int { min(100, max(0, percent ?? 0)) }
    private var ringColor: Color {
        guard percent != nil else { return Palette.inkTertiary }
        if charging { return Palette.success }
        if clamped <= 20 { return Palette.danger }
        if clamped <= 35 { return Palette.warning }
        return Palette.success
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Palette.hairline.opacity(0.45), lineWidth: 5)
                Circle()
                    .trim(from: 0, to: CGFloat(clamped) / 100)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 1) {
                    if let percent {
                        HStack(spacing: 2) {
                            if charging {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(Palette.success)
                            }
                            Text("\(min(100, max(0, percent)))%")
                                .font(.system(size: size * 0.22, weight: .semibold))
                                .monospacedDigit()
                        }
                    } else {
                        Text("—")
                            .font(.subheadline)
                            .foregroundStyle(Palette.inkTertiary)
                    }
                }
            }
            .frame(width: size, height: size)

            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(Palette.inkSecondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label)电量 \(percent.map { "\($0)%" } ?? "未知")\(charging ? "，充电中" : "")")
    }
}

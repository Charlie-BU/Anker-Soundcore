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

    var badgeText: String {
        switch self {
        case .offline: "蓝牙未连接"
        case .scanning: "正在扫描"
        case .connected: "蓝牙已就绪"
        case .recording: "正在录音"
        case .syncing: "传输同步中"
        case .error: "连接异常"
        }
    }
}

/// Precision vector rendering of the Anker Soundcore Work (`D3200`) coin recorder:
/// Machined anodized metallic disc, micro-chamfer ring, center acoustic waveform emblem, and status LED jewel.
struct BeanGlyph: View {
    var state: BeanPresenceState
    var size: CGFloat = 64
    var darkFinish: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme

    private var animates: Bool {
        !reduced && phase == .active && (state == .recording || state == .scanning || state == .syncing)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: size > 48 ? 1.0 / 60 : 1.0 / 30, paused: !animates)) { tick in
            BeanCoinCanvas(
                state: state,
                size: size,
                titaniumDark: darkFinish || scheme == .dark,
                animates: animates,
                t: animates ? tick.date.timeIntervalSinceReferenceDate : 0
            )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct BeanCoinCanvas: View {
    let state: BeanPresenceState
    let size: CGFloat
    let titaniumDark: Bool
    let animates: Bool
    let t: Double

    var body: some View {
        Canvas { context, bounds in
            let center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            let radius = min(bounds.width, bounds.height) * 0.43
            let pulse = animates ? (0.5 + 0.5 * sin(t * (state == .recording ? 3.4 : 2.5))) : 0.5

            if state == .recording || state == .scanning || state == .syncing {
                let haloR = radius * (1.10 + 0.14 * pulse)
                let haloRect = CGRect(x: center.x - haloR, y: center.y - haloR, width: haloR * 2, height: haloR * 2)
                context.fill(
                    Path(ellipseIn: haloRect),
                    with: .radialGradient(
                        Gradient(colors: [state.statusColor.opacity(0.26 * (0.45 + 0.55 * pulse)), .clear]),
                        center: center,
                        startRadius: radius * 0.78,
                        endRadius: haloR
                    )
                )
            }

            let discRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            let disc = Path(ellipseIn: discRect)

            // Brushed metallic body (anodized slate titanium in light, lifted titanium sheen in dark)
            let cTop = titaniumDark ? Color(rgba: 0x3F4452FF) : Color(rgba: 0x282C34FF)
            let cMid = titaniumDark ? Color(rgba: 0x282C36FF) : Color(rgba: 0x1B1E24FF)
            let cBot = titaniumDark ? Color(rgba: 0x191C22FF) : Color(rgba: 0x121418FF)

            context.fill(
                disc,
                with: .linearGradient(
                    Gradient(colors: [cTop, cMid, cBot]),
                    startPoint: CGPoint(x: discRect.minX, y: discRect.minY),
                    endPoint: CGPoint(x: discRect.maxX, y: discRect.maxY)
                )
            )

            // Specular metallic chamfer rim
            context.stroke(
                disc,
                with: .linearGradient(
                    Gradient(colors: [
                        .white.opacity(titaniumDark ? 0.52 : 0.42),
                        .white.opacity(titaniumDark ? 0.16 : 0.10),
                        .black.opacity(0.45),
                    ]),
                    startPoint: CGPoint(x: discRect.minX, y: discRect.minY),
                    endPoint: CGPoint(x: discRect.maxX, y: discRect.maxY)
                ),
                lineWidth: max(1, size * 0.024)
            )

            // Inner machined groove
            let innerR = radius * 0.70
            let innerRect = CGRect(x: center.x - innerR, y: center.y - innerR, width: innerR * 2, height: innerR * 2)
            context.stroke(
                Path(ellipseIn: innerRect),
                with: .color(.white.opacity(0.11)),
                lineWidth: max(0.75, size * 0.014)
            )

            // Center acoustic waveform emblem (5 precision bars — unmistakable audio hardware mark)
            let barCount = 5
            let barWidth = max(1.3, radius * 0.085)
            let barGap = max(1.6, radius * 0.13)
            let totalW = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barGap
            let startX = center.x - totalW / 2
            let baseHeights: [CGFloat] = [0.22, 0.38, 0.52, 0.38, 0.22]

            for idx in 0..<barCount {
                let waveMod: CGFloat = animates
                    ? (0.78 + 0.36 * CGFloat(abs(sin(t * 4.2 + Double(idx) * 0.75))))
                    : 1.0
                let barH = max(2.2, radius * baseHeights[idx] * waveMod)
                let barX = startX + CGFloat(idx) * (barWidth + barGap)
                let barRect = CGRect(
                    x: barX,
                    y: center.y - barH / 2 - radius * 0.04,
                    width: barWidth,
                    height: barH
                )
                let barColor: Color = state == .recording
                    ? Palette.recording.opacity(0.95)
                    : .white.opacity(state == .offline ? 0.38 : 0.82)
                context.fill(
                    Path(roundedRect: barRect, cornerRadius: barWidth / 2),
                    with: .color(barColor)
                )
            }

            // Bottom status jewel dot
            let dotR = max(1.6, radius * 0.085)
            let dotCenter = CGPoint(x: center.x, y: center.y + radius * 0.48)
            let dotRect = CGRect(x: dotCenter.x - dotR, y: dotCenter.y - dotR, width: dotR * 2, height: dotR * 2)
            let dotOpacity = state == .offline ? 0.35 : (animates ? 0.55 + 0.45 * pulse : 0.95)
            context.fill(
                Path(ellipseIn: dotRect),
                with: .color(state.statusColor.opacity(dotOpacity))
            )
        }
    }
}

struct BatteryRing: View {
    let percent: Int?
    var charging: Bool = false
    var label: String
    var size: CGFloat = 60

    private var clamped: Int { min(100, max(0, percent ?? 0)) }
    private var ringColor: Color {
        guard percent != nil else { return Palette.inkTertiary.opacity(0.5) }
        if charging { return Palette.success }
        if clamped <= 20 { return Palette.danger }
        if clamped <= 35 { return Palette.warning }
        return Palette.success
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Palette.hairlineStrong, lineWidth: 4.5)
                Circle()
                    .trim(from: 0, to: CGFloat(clamped) / 100)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))

                if let percent {
                    HStack(spacing: 1.5) {
                        if charging {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Palette.success)
                        }
                        Text("\(min(100, max(0, percent)))%")
                            .font(.system(size: size * 0.22, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Palette.ink)
                    }
                } else {
                    Text("—")
                        .font(Typo.control)
                        .foregroundStyle(Palette.inkTertiary)
                }
            }
            .frame(width: size, height: size)

            Text(label)
                .font(Typo.sublabel)
                .foregroundStyle(Palette.inkSecondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label)电量 \(percent.map { "\($0)%" } ?? "未知")\(charging ? "，充电中" : "")")
    }
}

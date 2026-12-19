import SwiftUI

// MARK: - Liquid Glass & Beautiful UI Surface Modifiers

private struct FloatingGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let tint: Color?

    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale

    @ViewBuilder func body(content: Content) -> some View {
        if opaque || contrast == .increased {
            content
                .background(tint ?? Palette.surfaceRaised, in: shape)
                .overlay(
                    shape.strokeBorder(
                        Palette.ink.opacity(contrast == .increased ? 0.5 : 0.16),
                        lineWidth: contrast == .increased ? 1 : 1 / scale
                    )
                    .allowsHitTesting(false)
                )
        } else if #available(iOS 26, macOS 26, *) {
            let glass: Glass = {
                var base = Glass.regular
                if let tint { base = base.tint(tint) }
                return base.interactive(interactive && !reduced)
            }()
            content
                .background((tint ?? Palette.surfaceRaised).opacity(interactive ? 0 : 0.58), in: shape)
                .glassEffect(glass, in: shape)
        } else {
            let dark = scheme == .dark
            content.background {
                shape.fill(.regularMaterial)
                    .shadow(color: .black.opacity(dark ? 0.22 : 0.07), radius: 8, y: 2)
                    .overlay(shape.fill((tint ?? Palette.surfaceRaised).opacity(dark ? 0.36 : 0.62)))
                    .overlay(shape.strokeBorder(Palette.hairlineStrong, lineWidth: 1 / scale))
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct BuiCardModifier: ViewModifier {
    let radius: CGFloat
    let selected: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let dark = scheme == .dark
        content
            .background(selected ? Palette.surfaceRaised : Palette.surface, in: shape)
            .overlay(
                shape.strokeBorder(
                    selected ? Palette.ink.opacity(dark ? 0.38 : 0.28) : Palette.hairline,
                    lineWidth: selected ? 1 : max(0.75, 1 / scale)
                )
                .allowsHitTesting(false)
            )
            .shadow(
                color: .black.opacity(dark ? 0.22 : 0.03),
                radius: selected ? 8 : 5,
                y: 1.5
            )
    }
}

private struct BuiFieldModifier: ViewModifier {
    var compact: Bool = false
    @Environment(\.displayScale) private var scale

    private var minHeight: CGFloat {
        #if os(macOS)
        compact ? 36 : 40
        #else
        compact ? 42 : 46
        #endif
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .padding(.horizontal, 13)
            .frame(minHeight: minHeight)
            .background(Palette.inset, in: shape)
            .overlay(
                shape.strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale))
                    .allowsHitTesting(false)
            )
    }
}

private struct EdgeFade: ViewModifier {
    let edge: VerticalEdge
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let top = edge == .top
        let solid = opaque || contrast == .increased
        content.background {
            LinearGradient(
                stops: [
                    .init(color: Palette.app, location: 0),
                    .init(color: Palette.app.opacity(solid ? 1 : 0.82), location: 0.6),
                    .init(color: Palette.app.opacity(0), location: 1),
                ],
                startPoint: top ? .top : .bottom,
                endPoint: top ? .bottom : .top
            )
            .padding(top ? .bottom : .top, -16)
            .ignoresSafeArea(edges: top ? .top : .bottom)
            .allowsHitTesting(false)
        }
    }
}

private struct SheetSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let solid = opaque || contrast == .increased
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Palette.app.opacity(solid ? 1 : 0.92).ignoresSafeArea())
            .beanStyle()
            .presentationBackground(solid ? AnyShapeStyle(Palette.app) : AnyShapeStyle(.regularMaterial))
            .presentationDragIndicator(.visible)
    }
}

extension View {
    /// Root typography & monochrome tint — intentionally does NOT override `.buttonStyle(...)` globally
    /// so macOS 26 / iOS 26 toolbars, switches, menus, and alerts retain authentic native OS geometry.
    func beanStyle() -> some View {
        font(Typo.readingBody)
            .foregroundStyle(Palette.ink)
            .tint(Palette.accentText)
    }

    func plate(_ radius: CGFloat = 20, interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(
            FloatingGlassModifier(
                shape: RoundedRectangle(cornerRadius: radius, style: .continuous),
                interactive: interactive,
                tint: tint
            )
        )
    }

    func glassCircle(interactive: Bool = true, tint: Color? = nil) -> some View {
        modifier(FloatingGlassModifier(shape: Circle(), interactive: interactive, tint: tint))
    }

    func glassCapsule(interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(FloatingGlassModifier(shape: Capsule(), interactive: interactive, tint: tint))
    }

    @ViewBuilder func floatingBar<Bar: View>(_ edge: VerticalEdge, @ViewBuilder content: () -> Bar) -> some View {
        if #available(iOS 26, macOS 26, *) {
            safeAreaBar(edge: edge, spacing: 0, content: content)
                .scrollEdgeEffectStyle(.soft, for: edge == .top ? .top : .bottom)
        } else {
            safeAreaInset(edge: edge, spacing: 0) {
                content().modifier(EdgeFade(edge: edge))
            }
        }
    }

    func sheetSurface() -> some View {
        modifier(SheetSurface())
    }

    func fieldSurface(compact: Bool = false) -> some View {
        modifier(BuiFieldModifier(compact: compact))
    }

    func cardSurface(radius: CGFloat = 14, selected: Bool = false) -> some View {
        modifier(BuiCardModifier(radius: radius, selected: selected))
    }

    /// Native Apple HIG confirmation dialog:
    /// - macOS: centered Liquid Glass alert sheet (`Esc` cancels, never clips or mispositions).
    /// - iOS: native Liquid Glass bottom confirmation action sheet.
    @ViewBuilder
    func confirmAction(
        _ title: String,
        isPresented: Binding<Bool>,
        message: String? = nil,
        confirm: String,
        destructive: Bool = false,
        cancel: String = "取消",
        perform: @escaping () -> Void
    ) -> some View {
        #if os(macOS)
        alert(title, isPresented: isPresented) {
            Button(cancel, role: .cancel) {}
            Button(confirm, role: destructive ? .destructive : nil) {
                perform()
            }
        } message: {
            if let message, !message.isEmpty {
                Text(message)
            }
        }
        #else
        confirmationDialog(title, isPresented: isPresented, titleVisibility: .visible) {
            Button(confirm, role: destructive ? .destructive : nil) {
                perform()
            }
            Button(cancel, role: .cancel) {}
        } message: {
            if let message, !message.isEmpty {
                Text(message)
            }
        }
        #endif
    }
}

extension Binding {
    @MainActor func presenting<Choice: Equatable>(_ choice: Choice) -> Binding<Bool> where Value == Choice? {
        Binding<Bool>(
            get: { wrappedValue == choice },
            set: { show in
                if show { wrappedValue = choice }
                else if wrappedValue == choice { wrappedValue = nil }
            }
        )
    }
}

// MARK: - Beautiful UI Control Primitives (Non-Wrapping Buttons, Pure Circles, Selects, Segmented Tabs, FlowLayout)

enum BeanButtonVariant {
    case primary
    case secondary
    case subtle
    case danger
}

enum BeanControlSize {
    case regular
    case compact

    var height: CGFloat {
        #if os(macOS)
        switch self {
        case .regular: 36
        case .compact: 32
        }
        #else
        switch self {
        case .regular: 42
        case .compact: 38
        }
        #endif
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .regular: 15
        case .compact: 12
        }
    }

    var font: Font {
        switch self {
        case .regular: Typo.control
        case .compact: Typo.controlCompact
        }
    }

    var strongFont: Font {
        switch self {
        case .regular: Typo.controlStrong
        case .compact: Typo.controlCompactStrong
        }
    }

    var iconSize: CGFloat {
        #if os(macOS)
        switch self {
        case .regular: 13.5
        case .compact: 12.5
        }
        #else
        switch self {
        case .regular: 14.5
        case .compact: 13.5
        }
        #endif
    }
}

/// Non-wrapping Beautiful UI action button (`--b-r-control: 9.5pt`, monochrome primary, crisp hairline secondary).
/// Guarantees single-line rendering (never wraps mid-word or stacks vertically).
struct BeanButton: View {
    let title: String
    var systemImage: String? = nil
    var variant: BeanButtonVariant = .secondary
    var size: BeanControlSize = .regular
    var busy: Bool = false
    var fullWidth: Bool = false
    let action: () -> Void

    @Environment(\.isEnabled) private var enabled
    @Environment(\.displayScale) private var scale

    private var foreground: Color {
        guard enabled else { return Palette.inkTertiary }
        switch variant {
        case .primary: return Palette.onInk
        case .secondary: return Palette.ink
        case .subtle: return Palette.inkSecondary
        case .danger: return Palette.danger
        }
    }

    private var background: Color {
        guard enabled else { return Palette.canvas }
        switch variant {
        case .primary: return Palette.ink
        case .secondary: return Palette.surface
        case .subtle: return Palette.canvas
        case .danger: return Palette.danger.opacity(0.10)
        }
    }

    private var border: Color {
        guard enabled else { return Palette.hairline }
        switch variant {
        case .primary: return .clear
        case .secondary: return Palette.hairlineStrong
        case .subtle: return Palette.hairline
        case .danger: return Palette.danger.opacity(0.26)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9.5, style: .continuous)
        Button(action: action) {
            HStack(spacing: 6) {
                if busy {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(foreground)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: size.iconSize, weight: .medium))
                }
                Text(title)
                    .font(variant == .primary ? size.strongFont : size.font)
                    .lineLimit(1)
                    .minimumScaleFactor(fullWidth ? 0.88 : 1.0)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, size.horizontalPadding)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: size.height)
            .background(background, in: shape)
            .overlay(
                shape.strokeBorder(border, lineWidth: max(0.75, 1 / scale))
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .fixedSize(horizontal: !fullWidth, vertical: false)
    }
}

struct TactilePressStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        let pressed = enabled && configuration.isPressed
        configuration.label
            .scaleEffect(pressed && !reduced ? 0.97 : 1)
            .opacity(enabled ? (pressed ? 0.82 : 1) : 0.48)
            .animation(reduced ? nil : BeanMotion.press, value: pressed)
    }
}

/// Strictly pure circular (`Circle()`) icon button (`width == height`) — never stretches into a vertical or oblong pill.
struct CircleIconButton: View {
    let symbol: String
    let label: String
    var diameter: CGFloat = {
        #if os(macOS)
        return 36
        #else
        return 42
        #endif
    }()
    var iconSize: CGFloat = 15.5
    var prominent: Bool = false
    var glass: Bool = false
    var tint: Color? = nil
    var busy: Bool = false
    let action: () -> Void

    @Environment(\.displayScale) private var scale

    var body: some View {
        let fg = prominent ? Palette.onInk : (tint ?? Palette.ink)
        Button(action: action) {
            Group {
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(fg)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: iconSize, weight: prominent ? .semibold : .medium))
                        .foregroundStyle(fg)
                }
            }
            .frame(width: diameter, height: diameter)
            .background {
                if prominent {
                    Circle().fill(tint ?? Palette.ink)
                } else if !glass {
                    Circle().fill(Palette.surface)
                        .overlay(Circle().strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale)))
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(TactilePressStyle())
        .modifier(OptionalCircleGlassModifier(enabled: glass && !prominent))
        .frame(width: diameter, height: diameter)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct OptionalCircleGlassModifier: ViewModifier {
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.glassCircle(interactive: true)
        } else {
            content
        }
    }
}

/// Pure circular (`Circle()`) native menu trigger button (`width == height`) — replaces clumsy `[⋯ 更多 ⌄]` boxes.
/// Only pass standard `Button` & `Divider` items inside `content` (never `ShareLink`) so `NSMenu` highlight geometry stays exact.
struct CircleMenuButton<MenuItems: View>: View {
    let symbol: String
    let label: String
    var diameter: CGFloat = {
        #if os(macOS)
        return 34
        #else
        return 38
        #endif
    }()
    var iconSize: CGFloat = 14.5
    @ViewBuilder let content: () -> MenuItems

    @Environment(\.displayScale) private var scale

    var body: some View {
        Menu {
            content()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .frame(width: diameter, height: diameter)
                .background(Palette.surface, in: Circle())
                .overlay(Circle().strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale)))
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: diameter, height: diameter)
        .accessibilityLabel(label)
        .help(label)
    }
}

/// Beautiful UI dropdown select menu replacing ugly truncated macOS bevel `Picker`s.
struct BeanSelectMenu<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let title: String
        var id: Value { value }
    }

    let label: String
    @Binding var selection: Value
    let options: [Option]
    var expandHorizontally: Bool = false

    @Environment(\.displayScale) private var scale
    @Environment(\.isEnabled) private var enabled

    private var currentTitle: String {
        options.first(where: { $0.value == selection })?.title ?? "\(selection)"
    }

    private var controlHeight: CGFloat {
        #if os(macOS)
        return 36
        #else
        return 42
        #endif
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Menu {
            ForEach(options) { opt in
                Button {
                    selection = opt.value
                } label: {
                    if opt.value == selection {
                        Label(opt.title, systemImage: "checkmark")
                    } else {
                        Text(opt.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(currentTitle)
                    .font(Typo.control)
                    .foregroundStyle(enabled ? Palette.ink : Palette.inkTertiary)
                    .lineLimit(1)
                if expandHorizontally {
                    Spacer(minLength: 4)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Palette.inkTertiary)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: expandHorizontally ? .infinity : nil, minHeight: controlHeight)
            .background(Palette.surface, in: shape)
            .overlay(
                shape.strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale))
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: !expandHorizontally, vertical: false)
        .accessibilityLabel(label)
    }
}

/// Beautiful UI sliding segmented control replacing raw Aqua blue `Picker(.segmented)`.
/// Renders optional counts inline with tabular digits (zero triple-nested badge borders).
struct BeanSegmentedTabs<Value: Hashable>: View {
    struct Segment: Identifiable {
        let value: Value
        let title: String
        var count: Int? = nil
        var id: Value { value }
    }

    @Binding var selection: Value
    let segments: [Segment]
    var expandEqually: Bool = false

    @Namespace private var thumbSpace
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.displayScale) private var scale
    @Environment(\.colorScheme) private var scheme

    private var segmentHeight: CGFloat {
        #if os(macOS)
        return 32
        #else
        return 36
        #endif
    }

    var body: some View {
        let trackShape = RoundedRectangle(cornerRadius: 10.5, style: .continuous)
        HStack(spacing: 3) {
            ForEach(segments) { seg in
                let active = selection == seg.value
                Button {
                    withAnimation(reduced ? nil : BeanMotion.menu) {
                        selection = seg.value
                    }
                } label: {
                    HStack(spacing: 4.5) {
                        Text(seg.title)
                            .font(active ? Typo.controlCompactStrong : Typo.controlCompact)
                            .lineLimit(1)
                        if let count = seg.count, count > 0 {
                            Text("\(count)")
                                .font(Typo.badge.monospacedDigit())
                                .foregroundStyle(active ? Palette.inkSecondary : Palette.inkTertiary)
                        }
                    }
                    .foregroundStyle(active ? Palette.ink : Palette.inkSecondary)
                    .padding(.horizontal, expandEqually ? 8 : 14)
                    .frame(maxWidth: expandEqually ? .infinity : nil, minHeight: segmentHeight)
                    .background {
                        if active {
                            let thumbShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                            thumbShape
                                .fill(Palette.surfaceRaised)
                                .overlay(thumbShape.strokeBorder(Palette.hairlineStrong, lineWidth: max(0.75, 1 / scale)))
                                .shadow(color: .black.opacity(scheme == .dark ? 0.24 : 0.05), radius: 2.5, y: 1)
                                .matchedGeometryEffect(id: "seg-thumb", in: thumbSpace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Palette.canvas, in: trackShape)
        .overlay(trackShape.strokeBorder(Palette.hairlineSoft, lineWidth: max(0.75, 1 / scale)))
    }
}

/// Multi-line adaptive wrapping row layout so action buttons never crush, truncate, or wrap mid-word on narrow widths.
struct FlowRow: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        let cap = ProposedViewSize(width: maxW.isFinite ? maxW : nil, height: nil)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowH: CGFloat = 0
        var usedW: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(cap)
            let clampedW = maxW.isFinite ? min(sz.width, maxW) : sz.width
            if x > 0 && x + clampedW > maxW {
                usedW = max(usedW, x - spacing)
                x = 0
                y += rowH + lineSpacing
                rowH = 0
            }
            x += clampedW + spacing
            rowH = max(rowH, sz.height)
            usedW = max(usedW, min(maxW, x - spacing))
        }
        return CGSize(width: proposal.width ?? usedW, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cap = ProposedViewSize(width: bounds.width > 0 ? bounds.width : nil, height: nil)
        var x = bounds.minX
        var y = bounds.minY
        var rowH: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(cap)
            let clampedW = bounds.width > 0 ? min(sz.width, bounds.width) : sz.width
            if x > bounds.minX && x + clampedW > bounds.maxX {
                x = bounds.minX
                y += rowH + lineSpacing
                rowH = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: clampedW, height: sz.height))
            x += clampedW + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

// MARK: - Structured Cards, Setting Groups & List Rows

struct SettingsGroupCard<HeaderAccessory: View, Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    @ViewBuilder var accessory: () -> HeaderAccessory
    @ViewBuilder var content: () -> Content

    init(
        _ title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        @ViewBuilder accessory: @escaping () -> HeaderAccessory = { EmptyView() },
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.accessory = accessory
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 10) {
                    headerIcon
                    Text(title)
                        .font(Typo.cardTitle)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        .layoutPriority(2)
                    Spacer(minLength: 8)
                    accessory()
                        .layoutPriority(1)
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.inkSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            Rectangle()
                .fill(Palette.hairlineSoft)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 13) {
                content()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(radius: 16)
    }

    @ViewBuilder
    private var headerIcon: some View {
        if let systemImage {
            Image(systemName: systemImage)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Palette.inkSecondary)
                .frame(width: 28, height: 28)
                .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
    }
}

struct SettingRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(Typo.rowTitle)
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.inkSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            control()
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Collapsible disclosure row replacing floating `[凭证配置]` / `[离线语音兜底]` / `[展开]` pills.
struct BeanDisclosureRow: View {
    let title: String
    var detail: String? = nil
    var systemImage: String? = nil
    @Binding var isExpanded: Bool

    @Environment(\.accessibilityReduceMotion) private var reduced

    private var minRowHeight: CGFloat {
        #if os(macOS)
        return 36
        #else
        return 42
        #endif
    }

    var body: some View {
        Button {
            withAnimation(reduced ? nil : BeanMotion.menu) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 10) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Palette.inkSecondary)
                        .frame(width: 20)
                }
                Text(title)
                    .font(Typo.control)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(Typo.badge.monospaced())
                        .foregroundStyle(Palette.inkTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.inkTertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .frame(minHeight: minRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? "已展开" : "已收起")
    }
}

/// Quiet Apple-HIG destructive row replacing floating red `.danger` pills inside button clusters.
struct BeanDestructiveRow: View {
    let title: String
    var systemImage: String = "trash"
    let action: () -> Void

    @Environment(\.isEnabled) private var enabled

    private var minRowHeight: CGFloat {
        #if os(macOS)
        return 36
        #else
        return 42
        #endif
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20)
                Text(title)
                    .font(Typo.control)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(enabled ? Palette.danger : Palette.inkTertiary)
            .frame(minHeight: minRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressStyle())
    }
}

struct StatusBadge: View {
    let text: String
    var tone: Color = Palette.inkSecondary
    var dot: Bool = false

    var body: some View {
        HStack(spacing: 5.5) {
            if dot {
                Circle()
                    .fill(tone)
                    .frame(width: 6.5, height: 6.5)
            }
            Text(text)
                .font(Typo.badge)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(tone)
        .padding(.horizontal, 9.5)
        .padding(.vertical, 4.5)
        .background(tone.opacity(0.11), in: Capsule())
        .layoutPriority(1)
    }
}

struct SheetTitle<Trailing: View>: View {
    let text: String
    var busy: Bool
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.dismiss) private var dismiss

    init(_ text: String, busy: Bool = false, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.text = text
        self.busy = busy
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(text)
                .font(Typo.sectionTitle)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing()
            CircleIconButton(symbol: "xmark", label: "关闭", diameter: 34, iconSize: 13.5, glass: true) {
                dismiss()
            }
            .accessibilityIdentifier("close-panel")
            .disabled(busy)
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }
}

struct BlankSlate: View {
    let symbol: String
    let title: String
    var hint: String?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(Palette.inkTertiary)
                .padding(.bottom, 2)
            Text(title)
                .font(Typo.sectionTitle)
                .foregroundStyle(Palette.ink)
            if let hint, !hint.isEmpty {
                Text(hint)
                    .font(Typo.secondaryBody)
                    .foregroundStyle(Palette.inkSecondary)
                    .lineSpacing(3)
                    .frame(maxWidth: 380)
            }
        }
        .multilineTextAlignment(.center)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

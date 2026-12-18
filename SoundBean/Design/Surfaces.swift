import SwiftUI

private struct FloatingSurface: ViewModifier {
    let radius: CGFloat
    let interactive: Bool
    let tint: Color?
    let morphID: String?
    let morph: Namespace.ID?

    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }

    @ViewBuilder func body(content: Content) -> some View {
        if opaque || contrast == .increased {
            content
                .background(tint ?? Palette.composer, in: shape)
                .overlay(
                    shape.strokeBorder(
                        Palette.ink.opacity(contrast == .increased ? 0.52 : 0.19),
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
            let panel = content
                .background(
                    (tint ?? Palette.composer).opacity(interactive ? 0 : 0.61),
                    in: shape
                )
                .glassEffect(glass, in: shape)
            if let morph, !reduced {
                panel
                    .glassEffectID(morphID ?? "surface", in: morph)
                    .glassEffectTransition(.matchedGeometry)
            } else if reduced {
                panel
            } else {
                panel.glassEffectTransition(.materialize)
            }
        } else {
            frosted(content)
        }
    }

    private func frosted(_ content: Content) -> some View {
        let dark = scheme == .dark
        let rim = LinearGradient(
            colors: [
                .white.opacity(dark ? 0.27 : 0.94),
                .white.opacity(dark ? 0.07 : 0.20),
                .white.opacity(dark ? 0.14 : 0.66),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        return content.background {
            shape.fill(.regularMaterial)
                .shadow(color: .black.opacity(dark ? 0.16 : 0.075), radius: 7, y: 2)
                .overlay(shape.fill((tint ?? Palette.composer).opacity(dark ? 0.34 : 0.58)))
                .overlay(shape.strokeBorder(rim, lineWidth: 1))
                .overlay(shape.stroke(.black.opacity(dark ? 0.28 : 0.12), lineWidth: 1 / scale))
                .allowsHitTesting(false)
        }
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
                    .init(color: Palette.app.opacity(solid ? 1 : 0.78), location: 0.59),
                    .init(color: Palette.app.opacity(0), location: 1),
                ],
                startPoint: top ? .top : .bottom,
                endPoint: top ? .bottom : .top
            )
            .padding(top ? .bottom : .top, -18)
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
            .background(Palette.app.opacity(solid ? 1 : 0.82).ignoresSafeArea())
            .beanStyle()
            .presentationBackground(solid ? AnyShapeStyle(Palette.app) : AnyShapeStyle(.regularMaterial))
            .presentationDragIndicator(.visible)
    }
}

extension View {
    func beanStyle() -> some View {
        font(.body)
            .foregroundStyle(Palette.ink)
            .tint(Palette.accentText)
            .buttonStyle(TouchStyle())
    }

    func plate(
        _ radius: CGFloat = 22,
        interactive: Bool = false,
        tint: Color? = nil,
        morphID: String? = nil,
        morph: Namespace.ID? = nil
    ) -> some View {
        modifier(FloatingSurface(radius: radius, interactive: interactive, tint: tint, morphID: morphID, morph: morph))
    }

    @ViewBuilder func glassGroup(spacing: CGFloat = 2) -> some View {
        if #available(iOS 26, macOS 26, *) {
            GlassEffectContainer(spacing: spacing) { self }
        } else {
            self
        }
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

    func fieldSurface() -> some View {
        padding(.horizontal, 14)
            .frame(minHeight: 46)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    func cardSurface(radius: CGFloat = 18) -> some View {
        background(Palette.panel, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    func confirmAction(
        _ title: String,
        isPresented: Binding<Bool>,
        message: String? = nil,
        confirm: String,
        destructive: Bool = false,
        cancel: String = "取消",
        perform: @escaping () -> Void
    ) -> some View {
        @ViewBuilder func buttons(stacked: Bool) -> some View {
            Button(role: .cancel) { isPresented.wrappedValue = false } label: {
                Text(cancel)
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: !stacked, vertical: true)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .tint(.secondary)

            Button(role: destructive ? .destructive : nil) {
                perform()
                isPresented.wrappedValue = false
            } label: {
                Text(confirm)
                    .fontWeight(.medium)
                    .foregroundStyle(Palette.app)
                    .fixedSize(horizontal: !stacked, vertical: true)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(destructive ? Palette.danger : Palette.accentText)
        }

        return popover(isPresented: isPresented) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: title)
                    .font(.headline)
                    .foregroundStyle(Palette.ink)
                    .accessibilityAddTraits(.isHeader)
                if let message, !message.isEmpty {
                    ScrollView {
                        Text(verbatim: message)
                            .font(.subheadline)
                            .foregroundStyle(Palette.inkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 154)
                    .fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttons(stacked: false) }
                    VStack(spacing: 8) { buttons(stacked: true) }
                }
                .padding(.top, 4)
            }
            .multilineTextAlignment(.leading)
            .padding(18)
            .frame(width: 288)
            .presentationBackground(Palette.app.opacity(0.65))
            .presentationCompactAdaptation(.popover)
        }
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

struct InkButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduced

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .padding(.horizontal, 18)
            .frame(minHeight: 46)
            .foregroundStyle(enabled ? Palette.app : Palette.inkSecondary)
            .background(enabled ? Palette.ink : Palette.inset, in: Capsule())
            .opacity(enabled && configuration.isPressed ? 0.85 : 1)
            .animation(reduced ? nil : BeanMotion.press, value: configuration.isPressed)
    }
}

struct IconButton: View {
    var symbol: String
    var label: String
    var size: CGFloat = 17
    var action: () -> Void

    init(_ symbol: String, _ label: String, size: CGFloat = 17, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.size = size
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}

struct IconMenu<Content: View>: View {
    let symbol: String
    let label: String
    @ViewBuilder let items: () -> Content

    var body: some View {
        Menu(content: items) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        #if os(iOS)
        .menuOrder(.fixed)
        #endif
        .frame(width: 44, height: 44)
        .accessibilityLabel(label)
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
        HStack {
            Text(text)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing()
            IconButton("xmark", "关闭", size: 15) { dismiss() }
                .plate(interactive: true)
                .accessibilityIdentifier("close-panel")
                .disabled(busy)
        }
        .padding(.leading, 20)
        .padding(.trailing, 14)
        .padding(.top, 14)
    }
}

struct BlankSlate: View {
    let symbol: String
    let title: String
    var hint: String?

    var body: some View {
        VStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 28))
                .foregroundStyle(Palette.inkTertiary)
            Text(title)
                .font(.headline)
            if let hint {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(Palette.inkSecondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SectionHeaderLabel: View {
    let text: String
    var systemImage: String?

    init(_ text: String, systemImage: String? = nil) {
        self.text = text
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text).lineLimit(1)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(Palette.inkSecondary)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .padding(.leading, 6)
        .accessibilityAddTraits(.isHeader)
    }
}

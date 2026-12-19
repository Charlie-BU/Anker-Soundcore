import SwiftUI

/// Face-to-Face Dual-Language Live Conversation Studio:
/// - **iPhone portrait**: Top Guest card (180°-flippable for across-the-table reading), clean middle language bar, bottom Host card, and dedicated start/stop CTA.
/// - **macOS / wide landscape**: Spacious top language bar + primary start/stop button, and side-by-side bilingual panels.
struct CommunicationView: View {
    @Bindable var workspace: BeanWorkspace
    @State private var guestFlipped = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var isListening: Bool {
        workspace.isRecordingOnBean || workspace.isLocalMicStreaming
    }

    private var languageOptions: [BeanSelectMenu<String>.Option] {
        LanguageOption.commonPresets.map { .init(value: $0.code, title: $0.name) }
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width > 660
            ZStack {
                Palette.app.ignoresSafeArea()

                if isWide {
                    VStack(spacing: 16) {
                        wideHeaderBar
                        HStack(spacing: 16) {
                            hostPanel
                            guestPanel(flipped: false, showFlipControl: false)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 1120)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 12) {
                        #if os(iOS)
                        HStack {
                            Text("双语同传")
                                .font(Typo.pageTitle)
                                .foregroundStyle(Palette.ink)
                            Spacer()
                            StatusBadge(
                                text: workspace.ble.isConnected ? "录音豆收音" : "本机麦克风",
                                tone: workspace.ble.isConnected ? Palette.success : Palette.inkSecondary,
                                dot: true
                            )
                        }
                        .padding(.top, 4)
                        #endif

                        guestPanel(flipped: guestFlipped, showFlipControl: true)
                        compactLanguageBar
                        hostPanel
                        primaryListenButton(fullWidth: true)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 12)
                }
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
    }

    // MARK: - Language & Session Controls (Never Truncates or Stacks Vertically)

    private var wideHeaderBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                BeanSelectMenu(
                    label: "我方语言",
                    selection: $workspace.store.preferences.sourceLanguage,
                    options: languageOptions
                )
                .disabled(isListening)

                CircleIconButton(symbol: "arrow.left.arrow.right", label: "交换双方语言", diameter: 34, iconSize: 13) {
                    swapLanguages()
                }
                .disabled(isListening)

                BeanSelectMenu(
                    label: "对方语言",
                    selection: $workspace.store.preferences.guestLanguage,
                    options: languageOptions
                )
                .disabled(isListening)
            }

            Spacer(minLength: 12)

            StatusBadge(
                text: workspace.ble.isConnected ? "音源：安克录音豆 BLE" : "音源：本机麦克风",
                tone: workspace.ble.isConnected ? Palette.success : Palette.inkSecondary,
                dot: true
            )

            primaryListenButton(fullWidth: false)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .cardSurface(radius: 14)
    }

    private var compactLanguageBar: some View {
        HStack(spacing: 8) {
            BeanSelectMenu(
                label: "我方语言",
                selection: $workspace.store.preferences.sourceLanguage,
                options: languageOptions,
                expandHorizontally: true
            )
            .disabled(isListening)

            CircleIconButton(symbol: "arrow.left.arrow.right", label: "交换双方语言", diameter: 38, iconSize: 14) {
                swapLanguages()
            }
            .disabled(isListening)

            BeanSelectMenu(
                label: "对方语言",
                selection: $workspace.store.preferences.guestLanguage,
                options: languageOptions,
                expandHorizontally: true
            )
            .disabled(isListening)
        }
    }

    private func primaryListenButton(fullWidth: Bool) -> some View {
        BeanButton(
            title: isListening ? "结束双语同传" : (workspace.ble.isConnected ? "开始录音豆同传" : "开始麦克风同传"),
            systemImage: isListening ? "stop.fill" : "waveform",
            variant: isListening ? .recording : .primary,
            fullWidth: fullWidth
        ) {
            Task { @MainActor in await workspace.toggleConversationListening() }
        }
    }

    private func swapLanguages() {
        let tmp = workspace.store.preferences.sourceLanguage
        workspace.store.preferences.sourceLanguage = workspace.store.preferences.guestLanguage
        workspace.store.preferences.guestLanguage = tmp
    }

    // MARK: - Bilingual Stage Panels

    private var hostPanel: some View {
        let hostBase = SonioxEngine.baseLanguageCode(workspace.store.preferences.sourceLanguage)
        let langName = LanguageOption.commonPresets.first { $0.code == workspace.store.preferences.sourceLanguage }?.name
            ?? workspace.store.preferences.sourceLanguage

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("我方视角 · \(langName)", systemImage: "person.wave.2")
                    .font(Typo.sublabelStrong)
                    .foregroundStyle(Palette.inkSecondary)
                Spacer()
                if isListening {
                    StatusBadge(text: "实时收音中", tone: Palette.recording, dot: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Rectangle()
                .fill(Palette.hairline)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !workspace.liveSpeech.conversationTurns.isEmpty {
                        ForEach(workspace.liveSpeech.conversationTurns) { turn in
                            let targetsHost = SonioxEngine.baseLanguageCode(turn.targetLanguage) == hostBase
                            let primary = targetsHost ? turn.translatedText : (turn.sourceText.isEmpty ? turn.translatedText : turn.sourceText)
                            let secondary = targetsHost ? turn.sourceText : turn.translatedText
                            VStack(alignment: .leading, spacing: 5) {
                                Text(primary)
                                    .font(Typo.stageSpeech)
                                    .foregroundStyle(Palette.ink)
                                    .lineSpacing(4)
                                if !secondary.isEmpty && secondary != primary {
                                    Text(secondary)
                                        .font(Typo.secondaryBody)
                                        .foregroundStyle(Palette.inkSecondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } else if workspace.liveSpeech.transcriptText.isEmpty {
                        Text(isListening ? "正在实时收音与识别…" : "点击开始同传，发言内容与实时译文将在此逐句呈现。")
                            .font(Typo.readingBody)
                            .foregroundStyle(Palette.inkTertiary)
                            .lineSpacing(5)
                            .padding(.top, 6)
                    } else {
                        StreamingTranscriptText(
                            text: workspace.liveSpeech.transcriptText,
                            isStreaming: isListening
                        )
                        .font(Typo.stageSpeech)
                        .lineSpacing(6)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .cardSurface(radius: 14)
    }

    private func guestPanel(flipped: Bool, showFlipControl: Bool) -> some View {
        let guestBase = SonioxEngine.baseLanguageCode(workspace.store.preferences.guestLanguage)
        let langName = LanguageOption.commonPresets.first { $0.code == workspace.store.preferences.guestLanguage }?.name
            ?? workspace.store.preferences.guestLanguage

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label("对方视角 · \(langName)", systemImage: "globe")
                    .font(Typo.sublabelStrong)
                    .foregroundStyle(Palette.accentText)
                    .lineLimit(1)
                Spacer()
                if flipped {
                    Text("180° 对面直读")
                        .font(Typo.badge)
                        .foregroundStyle(Palette.inkTertiary)
                }
                if showFlipControl {
                    CircleIconButton(
                        symbol: "rectangle.portrait.rotate",
                        label: "翻转对面阅读视角 180 度",
                        diameter: 32,
                        iconSize: 13.5,
                        tint: guestFlipped ? Palette.accentText : Palette.inkSecondary
                    ) {
                        withAnimation(reduced ? nil : BeanMotion.panel) {
                            guestFlipped.toggle()
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Rectangle()
                .fill(Palette.hairline)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !workspace.liveSpeech.conversationTurns.isEmpty {
                        ForEach(workspace.liveSpeech.conversationTurns) { turn in
                            let targetsGuest = SonioxEngine.baseLanguageCode(turn.targetLanguage) == guestBase
                            let primary = targetsGuest ? turn.translatedText : (turn.sourceText.isEmpty ? turn.translatedText : turn.sourceText)
                            let secondary = targetsGuest ? turn.sourceText : turn.translatedText
                            VStack(alignment: .leading, spacing: 5) {
                                Text(primary)
                                    .font(Typo.stageSpeech)
                                    .foregroundStyle(Palette.ink)
                                    .lineSpacing(4)
                                if !secondary.isEmpty && secondary != primary {
                                    Text(secondary)
                                        .font(Typo.secondaryBody)
                                        .foregroundStyle(Palette.inkSecondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } else if !workspace.liveSpeech.translatedText.isEmpty {
                        StreamingTranscriptText(
                            text: workspace.liveSpeech.translatedText,
                            isStreaming: isListening
                        )
                        .font(Typo.stageSpeech)
                        .lineSpacing(6)
                    } else {
                        Text(isListening ? "译文将随句实时呈现…" : "支持 Apple 离线翻译与 Soniox 双向自动语种识别。")
                            .font(Typo.readingBody)
                            .foregroundStyle(Palette.inkTertiary)
                            .lineSpacing(5)
                            .padding(.top, 6)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .cardSurface(radius: 14)
        .rotationEffect(.degrees(flipped ? 180 : 0))
    }
}

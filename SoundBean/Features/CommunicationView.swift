import SwiftUI

/// Face-to-Face Dual-Language Live Conversation Studio.
/// - On iPhone portrait: top Guest card (180°-flippable for across-the-table reading) + middle control bar + bottom Host card.
/// - On macOS / wide landscape: side-by-side split view with breathing radial aura.
struct CommunicationView: View {
    @Bindable var workspace: BeanWorkspace
    @State private var guestFlipped = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var isListening: Bool {
        workspace.isRecordingOnBean || workspace.isLocalMicStreaming
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width > 680
            ZStack {
                Palette.app.ignoresSafeArea()
                RadialGradient(
                    colors: [
                        (isListening ? Palette.accent : Palette.inkTertiary).opacity(isListening ? 0.16 : 0.05),
                        .clear,
                    ],
                    center: .center,
                    startRadius: 12,
                    endRadius: max(geo.size.width, geo.size.height) * 0.55
                )
                .ignoresSafeArea()
                .animation(reduced ? nil : .easeInOut(duration: 0.55), value: isListening)

                if isWide {
                    VStack(spacing: 14) {
                        controlHeader(allowFlip: false)
                        HStack(spacing: 14) {
                            hostPanel
                            guestPanel(flipped: false)
                        }
                    }
                    .padding(18)
                } else {
                    VStack(spacing: 12) {
                        guestPanel(flipped: guestFlipped)
                        controlHeader(allowFlip: true)
                        hostPanel
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private func controlHeader(allowFlip: Bool) -> some View {
        HStack(spacing: 10) {
            Picker("我方语言", selection: $workspace.store.preferences.sourceLanguage) {
                ForEach(LanguageOption.commonPresets) { lang in
                    Text(lang.name).tag(lang.code)
                }
            }
            .labelsHidden()
            .disabled(isListening)

            Button {
                let tmp = workspace.store.preferences.sourceLanguage
                workspace.store.preferences.sourceLanguage = workspace.store.preferences.guestLanguage
                workspace.store.preferences.guestLanguage = tmp
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 34, height: 34)
            }
            .plate(17, interactive: true)
            .disabled(isListening)
            .accessibilityLabel("交换双方语言")

            Picker("对方语言", selection: $workspace.store.preferences.guestLanguage) {
                ForEach(LanguageOption.commonPresets) { lang in
                    Text(lang.name).tag(lang.code)
                }
            }
            .labelsHidden()
            .disabled(isListening)

            Spacer(minLength: 4)

            if allowFlip {
                Button {
                    withAnimation(reduced ? nil : BeanMotion.panel) {
                        guestFlipped.toggle()
                    }
                } label: {
                    Image(systemName: "rectangle.portrait.rotate")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(guestFlipped ? Palette.accentText : Palette.inkSecondary)
                        .frame(width: 36, height: 36)
                }
                .plate(18, interactive: true)
                .accessibilityLabel("翻转对面阅读视角 180 度")
            }

            Button {
                Task { @MainActor in await workspace.toggleConversationListening() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isListening ? "stop.fill" : "waveform")
                        .symbolEffect(.variableColor.iterative, isActive: isListening && !reduced)
                    Text(isListening ? "结束同传" : (workspace.ble.isConnected ? "录音豆同传" : "麦克风同传"))
                        .font(.footnote.weight(.semibold))
                }
                .foregroundStyle(isListening ? Color.white : Palette.app)
                .padding(.horizontal, 14)
                .frame(height: 38)
                .background(isListening ? Palette.recording : Palette.ink, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .plate(20)
    }

    private var hostPanel: some View {
        let hostBase = SonioxEngine.baseLanguageCode(workspace.store.preferences.sourceLanguage)
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("我方视角 (\(workspace.store.preferences.sourceLanguage))", systemImage: "person.wave.2")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.inkSecondary)
                    Spacer()
                    if workspace.ble.isConnected {
                        Text("音源：安克录音豆 BLE")
                            .font(.caption2)
                            .foregroundStyle(Palette.success)
                    }
                }

                if !workspace.liveSpeech.conversationTurns.isEmpty {
                    ForEach(workspace.liveSpeech.conversationTurns) { turn in
                        let targetsHost = SonioxEngine.baseLanguageCode(turn.targetLanguage) == hostBase
                        let primary = targetsHost ? turn.translatedText : (turn.sourceText.isEmpty ? turn.translatedText : turn.sourceText)
                        let secondary = targetsHost ? turn.sourceText : turn.translatedText
                        VStack(alignment: .leading, spacing: 3) {
                            Text(primary)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Palette.ink)
                            if !secondary.isEmpty && secondary != primary {
                                Text(secondary)
                                    .font(.caption)
                                    .foregroundStyle(Palette.inkSecondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } else if workspace.liveSpeech.transcriptText.isEmpty {
                    Text(isListening ? "正在实时收音与识别…" : "点击中间按钮开始面对面双语实时翻译。")
                        .font(.body)
                        .foregroundStyle(Palette.inkTertiary)
                        .padding(.top, 8)
                } else {
                    StreamingTranscriptText(
                        text: workspace.liveSpeech.transcriptText,
                        isStreaming: isListening
                    )
                    .font(.title3.weight(.medium))
                    .lineSpacing(5)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .cardSurface(radius: 22)
    }

    private func guestPanel(flipped: Bool) -> some View {
        let guestBase = SonioxEngine.baseLanguageCode(workspace.store.preferences.guestLanguage)
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("对方视角 (\(workspace.store.preferences.guestLanguage))", systemImage: "globe")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.accentText)
                    Spacer()
                    if flipped {
                        Text("已旋转 180° 供对面直读")
                            .font(.caption2)
                            .foregroundStyle(Palette.inkTertiary)
                    }
                }

                if !workspace.liveSpeech.conversationTurns.isEmpty {
                    ForEach(workspace.liveSpeech.conversationTurns) { turn in
                        let targetsGuest = SonioxEngine.baseLanguageCode(turn.targetLanguage) == guestBase
                        let primary = targetsGuest ? turn.translatedText : (turn.sourceText.isEmpty ? turn.translatedText : turn.sourceText)
                        let secondary = targetsGuest ? turn.sourceText : turn.translatedText
                        VStack(alignment: .leading, spacing: 3) {
                            Text(primary)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Palette.ink)
                            if !secondary.isEmpty && secondary != primary {
                                Text(secondary)
                                    .font(.caption)
                                    .foregroundStyle(Palette.inkSecondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } else if !workspace.liveSpeech.translatedText.isEmpty {
                    StreamingTranscriptText(
                        text: workspace.liveSpeech.translatedText,
                        isStreaming: isListening
                    )
                    .font(.title3.weight(.semibold))
                    .lineSpacing(5)
                } else {
                    Text(isListening ? "译文将随句实时呈现…" : "支持 Apple 离线翻译与 Soniox 双向自动语种识别。")
                        .font(.body)
                        .foregroundStyle(Palette.inkTertiary)
                        .padding(.top, 8)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .cardSurface(radius: 22)
        .rotationEffect(.degrees(flipped ? 180 : 0))
    }
}

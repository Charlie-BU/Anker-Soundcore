import SwiftUI

private enum StudioContentMode: String, CaseIterable, Identifiable {
    case transcript = "逐字稿"
    case digest = "AI 纪要"
    case translation = "译文"

    var id: String { rawValue }
}

/// Unified Live & Saved Recording Studio with 60fps `StreamingTranscriptText`, tap-segment-to-seek,
/// speaker rename sheet, Feishu Minutes push, Markdown/SRT share, and Liquid Glass waveform + ★ pin scrubber.
struct RecordingStudioView: View {
    @Bindable var workspace: BeanWorkspace
    let recordingId: String

    @State private var mode: StudioContentMode = .transcript
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @State private var waveformBars: [Float] = []
    @State private var showingSpeakerSheet = false
    @State private var userScrolledUp = false
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var item: RecordingItem? {
        workspace.store.recording(byId: recordingId)
    }

    private var isPlayingThis: Bool {
        workspace.playback.activeRecordingId == recordingId && workspace.playback.isPlaying
    }

    private var currentPlayMs: Int {
        workspace.playback.activeRecordingId == recordingId ? workspace.playback.currentTimeMs : 0
    }

    private var effectiveDurationMs: Int {
        if workspace.playback.activeRecordingId == recordingId && workspace.playback.durationMs > 0 {
            return workspace.playback.durationMs
        }
        return max(1, item?.durationMs ?? 1)
    }

    private var isLiveRecordingThis: Bool {
        workspace.isRecordingOnBean && workspace.activeLiveRecordingId == recordingId
    }

    var body: some View {
        if let rec = item {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerSection(rec)
                        actionChipsBar(rec)
                        modePicker

                        switch mode {
                        case .transcript:
                            transcriptSection(rec)
                        case .digest:
                            digestSection(rec)
                        case .translation:
                            translationSection(rec)
                        }

                        Color.clear.frame(height: 12).id("studio-bottom")
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
                .onScrollGeometryChange(for: Bool.self) { geo in
                    let remaining = geo.contentSize.height - (geo.contentOffset.y + geo.containerSize.height)
                    return remaining > 140
                } action: { _, awayFromBottom in
                    userScrolledUp = awayFromBottom
                }
                .overlay(alignment: .bottom) {
                    if isLiveRecordingThis && userScrolledUp {
                        Button {
                            withAnimation(BeanMotion.menu) {
                                proxy.scrollTo("studio-bottom", anchor: .bottom)
                            }
                        } label: {
                            Label("回到最新", systemImage: "arrow.down")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 14)
                                .frame(height: 32)
                        }
                        .plate(16, interactive: true)
                        .padding(.bottom, 12)
                        .transition(.lift)
                    }
                }
                .onChange(of: rec.transcriptText) { _, _ in
                    if isLiveRecordingThis && !userScrolledUp {
                        withAnimation(reduced ? nil : BeanMotion.streamLine) {
                            proxy.scrollTo("studio-bottom", anchor: .bottom)
                        }
                    }
                }
            }
            .floatingBar(.bottom) {
                scrubberDock(rec)
            }
            .background(Palette.app.ignoresSafeArea())
            .sheet(isPresented: $showingSpeakerSheet) {
                SpeakerAliasSheet(workspace: workspace, recording: rec)
            }
            .task(id: rec.localAudioFilename) {
                loadWaveform(for: rec)
            }
        } else {
            BlankSlate(symbol: "waveform.slash", title: "录音不存在或已被移除")
        }
    }

    // MARK: - Header & Action Chips

    private func headerSection(_ rec: RecordingItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if editingTitle {
                HStack(spacing: 8) {
                    TextField("录音标题", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(.title3.bold())
                        .fieldSurface()
                        .onSubmit { commitTitle(for: rec) }
                    Button("保存") { commitTitle(for: rec) }
                        .buttonStyle(InkButton())
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(rec.title)
                        .font(.title2.bold())
                        .foregroundStyle(Palette.ink)
                    Button {
                        titleDraft = rec.title
                        editingTitle = true
                    } label: {
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundStyle(Palette.inkTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 10) {
                Text(rec.source.badgeTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(rec.source == .feishuMinutes ? Palette.feishu : Palette.accentText)
                Text("·")
                    .foregroundStyle(Palette.inkTertiary)
                Text(rec.recordedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Palette.inkSecondary)
                Text("·")
                    .foregroundStyle(Palette.inkTertiary)
                Text(rec.syncStatus.label)
                    .font(.caption)
                    .foregroundStyle(rec.syncStatus == .synced ? Palette.success : Palette.inkSecondary)

                if let feishuURLStr = rec.feishuMinuteUrl, let fURL = URL(string: feishuURLStr) {
                    Button {
                        openURL(fURL)
                    } label: {
                        Label("打开飞书妙记", systemImage: "arrow.up.right.square")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.feishu)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func commitTitle(for rec: RecordingItem) {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        editingTitle = false
        guard !trimmed.isEmpty, trimmed != rec.title else { return }
        workspace.store.update(rec.id, markPendingSync: true) { $0.title = trimmed }
        if workspace.store.preferences.autoCloudSync {
            Task { @MainActor in await workspace.syncEngine.syncNow() }
        }
    }

    private func actionChipsBar(_ rec: RecordingItem) -> some View {
        let isTranscribing = workspace.isTranscribingIds.contains(rec.id) || workspace.mossQueue.jobsByRecordingId[rec.id] != nil
        let isSummarizing = workspace.isGeneratingMinutesIds.contains(rec.id)
        let isTranslating = workspace.isTranslatingIds.contains(rec.id)
        let isPushing = workspace.isPushingFeishuIds.contains(rec.id)
        let speakers = SpeechTextNormalizer.uniqueSpeakers(segments: rec.transcriptSegments, text: rec.transcriptText)

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(SttProviderKind.allCases) { provider in
                        Button(provider.title) {
                            Task { @MainActor in await workspace.transcribeRecording(rec.id, overrideProvider: provider) }
                        }
                    }
                } label: {
                    chipLabel(isTranscribing ? "转写中…" : "转写语音", symbol: "waveform.badge.mic", busy: isTranscribing)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)

                Button {
                    mode = .digest
                    Task { @MainActor in await workspace.generateMinutes(for: rec.id) }
                } label: {
                    chipLabel(isSummarizing ? "提炼中…" : "AI 纪要", symbol: "sparkles", busy: isSummarizing)
                }
                .disabled(!rec.hasTranscript || isSummarizing)

                Button {
                    mode = .translation
                    Task { @MainActor in await workspace.translateRecording(rec.id) }
                } label: {
                    chipLabel(isTranslating ? "翻译中…" : "翻译", symbol: "character.bubble", busy: isTranslating)
                }
                .disabled(!rec.hasTranscript || isTranslating)

                if !speakers.isEmpty {
                    Button {
                        showingSpeakerSheet = true
                    } label: {
                        chipLabel("说话人 (\(speakers.count))", symbol: "person.2")
                    }
                }

                if rec.source == .d3200 {
                    Button {
                        Task { @MainActor in await workspace.pushRecordingToFeishu(rec.id) }
                    } label: {
                        chipLabel(isPushing ? "推送中…" : "推至飞书妙记", symbol: "paperplane", busy: isPushing)
                    }
                    .disabled(isPushing)
                }

                Menu {
                    Button("复制 Markdown 完整纪要", systemImage: "doc.richtext") {
                        copyToPasteboard(RecordingStore.exportMarkdown(for: rec))
                        workspace.showNotice("已复制 Markdown 纪要")
                    }
                    Button("复制 SRT 时间轴字幕", systemImage: "captions.bubble") {
                        copyToPasteboard(RecordingStore.exportSRT(for: rec))
                        workspace.showNotice("已复制 SRT 字幕")
                    }
                    if let audioURL = workspace.store.localAudioURL(for: rec) {
                        ShareLink(item: audioURL) {
                            Label("分享音频文件 (.ogg)", systemImage: "square.and.arrow.up")
                        }
                    }
                } label: {
                    chipLabel("导出分享", symbol: "square.and.arrow.up")
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
            }
        }
    }

    private func chipLabel(_ title: String, symbol: String, busy: Bool = false) -> some View {
        HStack(spacing: 5) {
            if busy {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: symbol).font(.caption)
            }
            Text(title).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .plate(16, interactive: true)
    }

    private var modePicker: some View {
        Picker("视图模式", selection: $mode) {
            ForEach(StudioContentMode.allCases) { m in
                Text(m.rawValue).tag(m)
            }
        }
        .pickerStyle(.segmented)
    }

    // MARK: - Content Sections

    @ViewBuilder
    private func transcriptSection(_ rec: RecordingItem) -> some View {
        if !rec.highlightsMs.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(rec.highlightsMs, id: \.self) { pinMs in
                        Button {
                            seekAndPlay(rec: rec, targetMs: pinMs)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "star.fill")
                                Text(RecordingItem.formatTimestamp(ms: pinMs))
                                    .monospacedDigit()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.highlight)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(Palette.highlight.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }

        if isLiveRecordingThis {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Circle().fill(Palette.recording).frame(width: 8, height: 8)
                    Text("实时流式转写中")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.recording)
                }
                StreamingTranscriptText(
                    text: rec.transcriptText.isEmpty ? "正在聆听录音豆实时音频…" : rec.transcriptText,
                    isStreaming: true
                )
                .font(.body)
                .lineSpacing(5)
            }
            .padding(16)
            .cardSurface()
        } else if !rec.transcriptSegments.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(rec.transcriptSegments) { seg in
                    let isActiveSeg = workspace.playback.activeRecordingId == rec.id
                        && currentPlayMs >= seg.startMs && currentPlayMs < max(seg.startMs + 600, seg.endMs)
                    Button {
                        seekAndPlay(rec: rec, targetMs: seg.startMs)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(RecordingItem.formatTimestamp(ms: seg.startMs))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(isActiveSeg ? Palette.accentText : Palette.inkTertiary)
                                .frame(width: 46, alignment: .leading)

                            VStack(alignment: .leading, spacing: 3) {
                                if let spk = rec.displaySpeaker(for: seg.speaker) {
                                    Text(spk)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Palette.speakerColor(for: spk))
                                }
                                Text(seg.text)
                                    .font(.body)
                                    .foregroundStyle(Palette.ink)
                                    .multilineTextAlignment(.leading)
                                    .lineSpacing(4)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(
                            isActiveSeg ? Palette.accent.opacity(0.11) : Palette.panel,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if !rec.transcriptText.isEmpty {
            Text(rec.displayTranscriptText)
                .font(.body)
                .lineSpacing(6)
                .textSelection(.enabled)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardSurface()
        } else {
            BlankSlate(
                symbol: "text.bubble",
                title: "尚无逐字稿",
                hint: "点击上方「转写语音」可在设备端离线转写，或调用 Soniox / MOSS Pro 说话人分离。"
            )
            .padding(.vertical, 24)
        }
    }

    @ViewBuilder
    private func digestSection(_ rec: RecordingItem) -> some View {
        if let digest = rec.aiDigest {
            VStack(alignment: .leading, spacing: 14) {
                if !digest.summary.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("核心结论摘要", systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Palette.accentText)
                        Text(digest.summary)
                            .font(.body)
                            .lineSpacing(5)
                            .textSelection(.enabled)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardSurface()
                }

                if !digest.todos.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("待办与下一步行动", systemImage: "checklist")
                            .font(.subheadline.weight(.semibold))
                        ForEach(digest.todos, id: \.self) { todo in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: "circle")
                                    .font(.caption)
                                    .foregroundStyle(Palette.accentText)
                                Text(todo)
                                    .font(.subheadline)
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardSurface()
                }

                if !digest.chapters.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("章节提纲", systemImage: "list.bullet.indent")
                            .font(.subheadline.weight(.semibold))
                        ForEach(digest.chapters) { ch in
                            Button {
                                if let ms = ch.startMs {
                                    seekAndPlay(rec: rec, targetMs: ms)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        if let ms = ch.startMs {
                                            Text(RecordingItem.formatTimestamp(ms: ms))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(Palette.accentText)
                                        }
                                        Text(ch.title)
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    if let sub = ch.summary, !sub.isEmpty {
                                        Text(sub)
                                            .font(.caption)
                                            .foregroundStyle(Palette.inkSecondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardSurface()
                }
            }
        } else {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "sparkles",
                    title: "尚未生成 AI 纪要",
                    hint: "基于 iOS 26 / macOS 26 端侧 FoundationModels 自动提炼结论摘要、待办清单与章节提纲。"
                )
                if rec.hasTranscript {
                    Button("立即生成 AI 纪要") {
                        Task { @MainActor in await workspace.generateMinutes(for: rec.id) }
                    }
                    .buttonStyle(InkButton())
                }
            }
            .padding(.vertical, 24)
        }
    }

    @ViewBuilder
    private func translationSection(_ rec: RecordingItem) -> some View {
        let targetLang = workspace.store.preferences.targetLanguage
        if let translated = rec.translations[targetLang] ?? rec.translations.values.first, !translated.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("译文 (\(targetLang))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.inkSecondary)
                Text(translated)
                    .font(.body)
                    .lineSpacing(5)
                    .textSelection(.enabled)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
        } else {
            VStack(spacing: 12) {
                BlankSlate(
                    symbol: "character.bubble",
                    title: "暂无译文",
                    hint: "使用 Apple 端侧 TranslationSession 离线翻译整篇逐字稿。"
                )
                if rec.hasTranscript {
                    Button("翻译为 \(targetLang)") {
                        Task { @MainActor in await workspace.translateRecording(rec.id, targetLanguage: targetLang) }
                    }
                    .buttonStyle(InkButton())
                }
            }
            .padding(.vertical, 24)
        }
    }

    // MARK: - Floating Liquid Glass Waveform & ★ Highlight Pin Scrubber

    private func scrubberDock(_ rec: RecordingItem) -> some View {
        let fraction = workspace.playback.activeRecordingId == rec.id ? workspace.playback.progressFraction : 0
        let bars = waveformBars.isEmpty ? Self.syntheticBars(seed: rec.id) : waveformBars

        return VStack(spacing: 8) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    HStack(alignment: .center, spacing: 2) {
                        ForEach(Array(bars.enumerated()), id: \.offset) { idx, amp in
                            let barFrac = Double(idx) / Double(max(1, bars.count - 1))
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(barFrac <= fraction ? Palette.accent : Palette.inkTertiary.opacity(0.35))
                                .frame(height: max(4, CGFloat(amp) * 28))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Hardware double-tap & manual ★ highlight pins along timeline
                    ForEach(rec.highlightsMs, id: \.self) { pinMs in
                        let pinX = min(width - 6, max(6, width * CGFloat(Double(pinMs) / Double(effectiveDurationMs))))
                        Image(systemName: "star.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(Palette.highlight)
                            .position(x: pinX, y: 5)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let ratio = min(1.0, max(0.0, value.location.x / width))
                            let targetMs = Int(ratio * Double(effectiveDurationMs))
                            seekAndPlay(rec: rec, targetMs: targetMs, autoStart: false)
                        }
                )
            }
            .frame(height: 34)

            HStack(spacing: 14) {
                Text(RecordingItem.formatTimestamp(ms: currentPlayMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Palette.inkSecondary)
                    .frame(width: 46, alignment: .leading)

                Spacer()

                Button {
                    skipInStudio(rec: rec, deltaMs: -15_000)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 36, height: 36)
                }

                Button {
                    Task { @MainActor in await workspace.togglePlayback(for: rec) }
                } label: {
                    Image(systemName: isPlayingThis ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Palette.app)
                        .frame(width: 44, height: 44)
                        .background(Palette.ink, in: Circle())
                }
                .buttonStyle(.plain)

                Button {
                    skipInStudio(rec: rec, deltaMs: 15_000)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 36, height: 36)
                }

                Button {
                    workspace.markLiveHighlight(for: rec.id)
                } label: {
                    Image(systemName: "star.badge.plus")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Palette.highlight)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("在当前位置标记重点星标")

                Spacer()

                Button {
                    workspace.playback.cycleRate()
                } label: {
                    Text(String(format: "%.2gx", workspace.playback.rate))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(Palette.raised, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .plate(24)
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    private func skipInStudio(rec: RecordingItem, deltaMs: Int) {
        if workspace.playback.activeRecordingId == rec.id {
            workspace.playback.skip(deltaMs: deltaMs)
        } else {
            seekAndPlay(rec: rec, targetMs: max(0, deltaMs), autoStart: true)
        }
    }

    private func seekAndPlay(rec: RecordingItem, targetMs: Int, autoStart: Bool = true) {
        if workspace.playback.activeRecordingId == rec.id {
            workspace.playback.seek(toMs: targetMs)
            if autoStart && !workspace.playback.isPlaying {
                workspace.playback.resume()
            }
        } else {
            Task { @MainActor in
                if let resolved = try? await workspace.syncEngine.resolveAudioForPlayback(recordingId: rec.id) {
                    try? workspace.playback.loadAndPlay(
                        recordingId: rec.id,
                        title: rec.title,
                        localURL: resolved.localURL,
                        remoteURL: resolved.remoteURL,
                        fallbackDurationMs: rec.durationMs,
                        autoPlay: autoStart
                    )
                    workspace.playback.seek(toMs: targetMs)
                }
            }
        }
    }

    private func loadWaveform(for rec: RecordingItem) {
        guard let url = workspace.store.localAudioURL(for: rec) else {
            waveformBars = []
            return
        }
        Task.detached(priority: .utility) {
            let analyzed = WaveformAnalyzer.analyze(url: url, bucketCount: 72)
            await MainActor.run {
                waveformBars = analyzed
            }
        }
    }

    private static func syntheticBars(seed: String) -> [Float] {
        var h: UInt64 = 1469598103934665603
        for b in seed.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return (0..<72).map { i in
            h = h &* 6364136223846793005 &+ 1
            let wave = Float((h >> 33) & 0xFF) / 255.0
            let env = 0.25 + 0.70 * abs(sin(Float(i) * 0.19))
            return min(1.0, max(0.12, wave * env))
        }
    }
}

private struct SpeakerAliasSheet: View {
    @Bindable var workspace: BeanWorkspace
    let recording: RecordingItem
    @State private var drafts: [String: String] = [:]
    @Environment(\.dismiss) private var dismiss

    private var speakers: [String] {
        SpeechTextNormalizer.uniqueSpeakers(segments: recording.transcriptSegments, text: recording.transcriptText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetTitle("重命名说话人") {
                Button("保存") {
                    saveAliases()
                    dismiss()
                }
                .font(.subheadline.weight(.semibold))
                .padding(.trailing, 6)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(speakers, id: \.self) { spk in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(spk)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Palette.speakerColor(for: spk))
                            TextField("输入真实姓名（如：Charlie）", text: Binding(
                                get: { drafts[spk] ?? recording.speakerAliases[spk] ?? "" },
                                set: { drafts[spk] = $0 }
                            ))
                            .textFieldStyle(.plain)
                            .fieldSurface()
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }
        }
        .sheetSurface()
        .onAppear {
            drafts = recording.speakerAliases
        }
    }

    private func saveAliases() {
        workspace.store.update(recording.id, markPendingSync: true) { rec in
            for (k, v) in drafts {
                let clean = v.trimmingCharacters(in: .whitespacesAndNewlines)
                // Store "" tombstone when clearing an existing alias so Railway deletes it too!
                rec.speakerAliases[k] = clean
            }
        }
        if workspace.store.preferences.autoCloudSync {
            Task { @MainActor in await workspace.syncEngine.syncNow() }
        }
    }
}

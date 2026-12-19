import SwiftUI

struct SettingsView: View {
    @Bindable var workspace: BeanWorkspace

    // Cloud Pairing State
    @State private var endpointInput = KeychainStore.defaultRailwayEndpoint
    @State private var pairCodeOrURLInput = ""
    @State private var generatedInvite: PairingInvite?
    @State private var activeSessions: [ActiveClientSession] = []
    @State private var isLoadingInvite = false
    @State private var confirmingSignOut = false

    // Feishu Integration State
    @State private var feishuAppId = ""
    @State private var feishuAppSecret = ""
    @State private var feishuAccessTokenInput = ""
    @State private var feishuMinuteUrlInput = ""
    @State private var showingFeishuConfig = false

    // AI Keys & Apple Speech Capabilities
    @State private var sonioxKey = ""
    @State private var mossKey = ""
    @State private var appleCaps = AppleSpeechCapabilities()
    @State private var isDownloadingAssets = false
    @State private var mossValidationStatus: String?
    @State private var audioCacheBytes: Int64 = 0
    @State private var confirmingClearCache = false

    @Environment(\.openURL) private var openURL

    private var sttOptions: [BeanSelectMenu<String>.Option] {
        SttProviderKind.allCases.map { .init(value: $0.rawValue, title: $0.title) }
    }

    private var languageOptions: [BeanSelectMenu<String>.Option] {
        LanguageOption.commonPresets.map { .init(value: $0.code, title: $0.name) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                railwayCloudCard
                feishuMinutesCard
                aiProvidersCard
                automationPreferencesCard
                storageCacheCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 36)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        #if os(iOS)
        .navigationTitle("连接与设置")
        .navigationBarTitleDisplayMode(.large)
        #endif
        .background(Palette.app.ignoresSafeArea())
        .task {
            audioCacheBytes = workspace.clearableAudioCacheBytes
            let keys = KeychainStore.loadProviderKeys(appSupportDirectory: workspace.store.baseDirectory)
            sonioxKey = keys.sonioxApiKey
            mossKey = keys.mossApiKey
            if let existingEndpoint = workspace.syncEngine.session?.normalizedEndpoint {
                endpointInput = existingEndpoint
            }
            #if os(macOS)
            if feishuAppId.isEmpty, let detected = FeishuMinutesClient.detectLocalLarkAppId() {
                feishuAppId = detected
            }
            #endif
            if let cloudAppId = workspace.syncEngine.feishuStatus.appId, !cloudAppId.isEmpty, feishuAppId.isEmpty {
                feishuAppId = cloudAppId
            }
            if let session = workspace.syncEngine.session {
                activeSessions = (try? await CloudPairing.listSessions(session: session)) ?? []
            }
        }
        .task(id: "\(workspace.store.preferences.sourceLanguage)|\(workspace.store.preferences.targetLanguage)") {
            appleCaps = await workspace.appleSpeech.inspectCapabilities(
                sourceLanguage: workspace.store.preferences.sourceLanguage,
                targetLanguage: workspace.store.preferences.targetLanguage
            )
        }
    }

    // MARK: - 1. Railway Cloud & Multi-Device QR Pairing

    private var railwayCloudCard: some View {
        let sync = workspace.syncEngine
        let statusTone: Color = sync.isPaired
            ? (sync.reachability == .offline ? Palette.warning : Palette.success)
            : Palette.inkTertiary
        let statusText: String = sync.isPaired
            ? (sync.reachability == .offline ? "离线缓存中" : "已连接")
            : "未配对"

        return SettingsGroupCard(
            "云端与多端配对",
            subtitle: "iPhone 与 Mac 共享录音音频、逐字稿、飞书妙记与录音豆 0B/8B 绑定密钥",
            systemImage: "icloud"
        ) {
            StatusBadge(text: statusText, tone: statusTone, dot: true)
        } content: {
            if sync.isPaired, let session = sync.session {
                SettingRow(
                    title: "云端服务地址",
                    subtitle: session.normalizedEndpoint
                ) {
                    BeanButton(
                        title: sync.isSyncing ? "同步中…" : "立即同步",
                        systemImage: "arrow.triangle.2.circlepath",
                        variant: .secondary,
                        size: .compact,
                        busy: sync.isSyncing
                    ) {
                        Task { @MainActor in await sync.syncNow() }
                    }
                    .disabled(sync.isSyncing)
                }

                FlowRow(spacing: 8, lineSpacing: 8) {
                    BeanButton(
                        title: isLoadingInvite ? "生成中…" : "生成新设备扫码配对码",
                        systemImage: "qrcode",
                        variant: .primary,
                        size: .compact,
                        busy: isLoadingInvite
                    ) {
                        generatePairingQR(session: session)
                    }
                    .disabled(isLoadingInvite)

                    BeanButton(title: "刷新设备列表", systemImage: "arrow.clockwise", variant: .secondary, size: .compact) {
                        Task { @MainActor in
                            activeSessions = (try? await CloudPairing.listSessions(session: session)) ?? []
                        }
                    }

                    BeanButton(title: "退出本机配对", variant: .danger, size: .compact) {
                        confirmingSignOut = true
                    }
                }
                .confirmAction(
                    "退出本机云端配对？",
                    isPresented: $confirmingSignOut,
                    message: "本机已下载的录音文件仍会保留在本地，可随时重新扫码连接。",
                    confirm: "退出配对",
                    destructive: true
                ) {
                    generatedInvite = nil
                    activeSessions = []
                    sync.signOut()
                    workspace.showNotice("已退出本机云端配对")
                }

                if let invite = generatedInvite {
                    VStack(spacing: 12) {
                        if let cgImage = CloudPairing.generateQRCodeImage(from: invite.pairUrl, scale: 7) {
                            Image(decorative: cgImage, scale: 1.0)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 172, height: 172)
                                .padding(12)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Palette.hairline, lineWidth: 1)
                                )
                        }
                        Text("邀请码：\(invite.code)（10 分钟内单次有效）")
                            .font(Typo.controlStrong.monospaced())
                        HStack(spacing: 10) {
                            BeanButton(title: "复制邀请码", systemImage: "doc.on.doc", variant: .secondary, size: .compact) {
                                copyToPasteboard(invite.code)
                                workspace.showNotice("已复制邀请码 \(invite.code)")
                            }
                            BeanButton(title: "复制配对链接", systemImage: "link", variant: .secondary, size: .compact) {
                                copyToPasteboard(invite.pairUrl)
                                workspace.showNotice("已复制 soundbean:// 配对链接")
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(16)
                    .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !activeSessions.isEmpty {
                    Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                    VStack(alignment: .leading, spacing: 9) {
                        Text("已授权设备 (\(activeSessions.count))")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)

                        ForEach(activeSessions) { client in
                            HStack(spacing: 10) {
                                Image(systemName: client.platform == "macos" ? "laptopcomputer" : "iphone")
                                    .font(.system(size: 14.5, weight: .medium))
                                    .foregroundStyle(Palette.inkSecondary)
                                    .frame(width: 20)
                                Text(client.deviceName)
                                    .font(client.isCurrent ? Typo.controlStrong : Typo.rowTitle)
                                    .lineLimit(1)
                                if client.isCurrent {
                                    StatusBadge(text: "本机", tone: Palette.accentText)
                                }
                                Spacer()
                                if !client.isCurrent {
                                    BeanButton(title: "移除", variant: .danger, size: .compact) {
                                        Task { @MainActor in
                                            try? await CloudPairing.revokeSession(id: client.id, session: session)
                                            activeSessions = (try? await CloudPairing.listSessions(session: session)) ?? []
                                        }
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Railway 服务地址")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("https://...", text: $endpointInput)
                            .textFieldStyle(.plain)
                            .font(Typo.monoCode)
                            .fieldSurface()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("配对邀请码或 soundbean://pair 链接")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("输入 8 位邀请码（首次留空可初始化）", text: $pairCodeOrURLInput)
                            .textFieldStyle(.plain)
                            .font(Typo.control)
                            .fieldSurface()
                    }

                    BeanButton(title: "连接 Railway 云端工作区", systemImage: "link", variant: .primary) {
                        Task { @MainActor in
                            do {
                                if let parsed = CloudPairing.parsePairInput(pairCodeOrURLInput, fallbackEndpoint: endpointInput) {
                                    let creds = try await CloudPairing.pair(endpoint: parsed.endpoint, inviteCode: parsed.inviteCode)
                                    sync.adoptSession(creds)
                                    workspace.showNotice("已成功配对 Railway 云端")
                                } else {
                                    let creds = try await CloudPairing.pair(endpoint: endpointInput, bootstrap: true)
                                    sync.adoptSession(creds)
                                    workspace.showNotice("已初始化云端主会话")
                                }
                            } catch {
                                workspace.showError(error.localizedDescription)
                            }
                        }
                    }
                }
            }
        }
    }

    private func generatePairingQR(session: CloudSessionCredentials) {
        isLoadingInvite = true
        Task { @MainActor in
            defer { isLoadingInvite = false }
            do {
                generatedInvite = try await CloudPairing.createInvite(session: session)
            } catch {
                workspace.showError(error.localizedDescription)
            }
        }
    }

    // MARK: - 2. Feishu Minutes Bidirectional Integration

    private var feishuMinutesCard: some View {
        let fStatus = workspace.syncEngine.feishuStatus
        return SettingsGroupCard(
            "飞书妙记互通",
            subtitle: "独立于录音豆蓝牙绑定，支持拉取飞书妙记列表/逐字稿/纪要，以及把录音豆音频一键推上妙记",
            systemImage: "sparkles.rectangle.stack"
        ) {
            StatusBadge(
                text: fStatus.connected ? (fStatus.userName.map { "已连接 · \($0)" } ?? "已连接") : "按需同步",
                tone: fStatus.connected ? Palette.success : Palette.feishu,
                dot: true
            )
        } content: {
            FlowRow(spacing: 8, lineSpacing: 8) {
                BeanButton(
                    title: workspace.isSyncingFeishu ? "同步中…" : "同步飞书妙记",
                    systemImage: "arrow.triangle.2.circlepath",
                    variant: .primary,
                    size: .compact,
                    busy: workspace.isSyncingFeishu
                ) {
                    Task { @MainActor in await workspace.syncFeishuMinutes(urlOrToken: feishuMinuteUrlInput) }
                }
                .disabled(workspace.isSyncingFeishu)

                #if os(macOS)
                if FeishuMinutesClient.detectLocalLarkCliPath() != nil {
                    BeanButton(
                        title: "本机 lark-cli 同步上云",
                        systemImage: "terminal",
                        variant: .secondary,
                        size: .compact
                    ) {
                        Task { @MainActor in
                            await workspace.syncFeishuMinutes(urlOrToken: feishuMinuteUrlInput, preferLocalCli: true)
                        }
                    }
                    .disabled(workspace.isSyncingFeishu)
                }
                #endif

                BeanButton(title: "网页 OAuth 授权", systemImage: "globe", variant: .secondary, size: .compact) {
                    Task { @MainActor in
                        do {
                            let authURL = try await workspace.feishuClient.startOAuth()
                            openURL(authURL)
                        } catch {
                            showingFeishuConfig = true
                            workspace.showError("请先配置飞书 App ID / Secret，或在 Mac 上使用 lark-cli 同步")
                        }
                    }
                }

                BeanButton(
                    title: showingFeishuConfig ? "收起凭证配置" : "凭证配置",
                    systemImage: "key",
                    variant: .subtle,
                    size: .compact
                ) {
                    showingFeishuConfig.toggle()
                }

                if fStatus.connected {
                    BeanButton(title: "断开飞书", variant: .danger, size: .compact) {
                        Task { @MainActor in
                            try? await workspace.feishuClient.disconnect()
                            workspace.showNotice("已断开云端飞书妙记连接")
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("指定妙记链接或 minute_token（留空则拉取最近全部妙记）")
                        .font(Typo.sublabelStrong)
                        .foregroundStyle(Palette.inkSecondary)
                    Spacer()
                    if let appId = fStatus.appId, !appId.isEmpty {
                        Text("App: \(appId)")
                            .font(Typo.badge.monospaced())
                            .foregroundStyle(Palette.inkTertiary)
                    }
                }

                HStack(spacing: 8) {
                    TextField("https://feishu.cn/minutes/obcn...", text: $feishuMinuteUrlInput)
                        .textFieldStyle(.plain)
                        .font(Typo.control)
                        .fieldSurface(compact: true)

                    if !feishuMinuteUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        BeanButton(title: "申请查看权限", variant: .secondary, size: .compact) {
                            if let tk = FeishuMinutesClient.extractMinuteToken(feishuMinuteUrlInput) {
                                Task { @MainActor in
                                    try? await workspace.feishuClient.applyPermission(minuteToken: tk)
                                    workspace.showNotice("已向妙记所有者发送权限申请")
                                }
                            }
                        }
                    }
                }
            }

            if showingFeishuConfig {
                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                VStack(alignment: .leading, spacing: 11) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("飞书 App ID")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        TextField("cli_xxxxxxxxxxxxxxxx", text: $feishuAppId)
                            .textFieldStyle(.plain)
                            .font(Typo.monoCode)
                            .fieldSurface(compact: true)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("飞书 App Secret（用于云端 OAuth 自动续期）")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        SecureField("输入 App Secret", text: $feishuAppSecret)
                            .textFieldStyle(.plain)
                            .font(Typo.control)
                            .fieldSurface(compact: true)
                    }

                    if !feishuAppId.isEmpty && !feishuAppSecret.isEmpty {
                        BeanButton(title: "保存并打开飞书网页 OAuth", systemImage: "arrow.up.right.square", variant: .primary, size: .compact) {
                            Task { @MainActor in
                                do {
                                    try await workspace.feishuClient.configureApp(appId: feishuAppId, appSecret: feishuAppSecret)
                                    let url = try await workspace.feishuClient.startOAuth()
                                    openURL(url)
                                } catch {
                                    workspace.showError(error.localizedDescription)
                                }
                            }
                        }
                    }

                    Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("或直接导入飞书 user_access_token")
                            .font(Typo.sublabelStrong)
                            .foregroundStyle(Palette.inkSecondary)
                        HStack(spacing: 8) {
                            SecureField("u-...", text: $feishuAccessTokenInput)
                                .textFieldStyle(.plain)
                                .font(Typo.monoCode)
                                .fieldSurface(compact: true)
                            if !feishuAccessTokenInput.isEmpty {
                                BeanButton(title: "导入云端", variant: .primary, size: .compact) {
                                    Task { @MainActor in
                                        do {
                                            try await workspace.feishuClient.importUserToken(accessToken: feishuAccessTokenInput, appId: feishuAppId)
                                            feishuAccessTokenInput = ""
                                            workspace.showNotice("飞书令牌已存入云端")
                                        } catch {
                                            workspace.showError(error.localizedDescription)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 3. AI Speech & Translation Providers

    private var aiProvidersCard: some View {
        let speechReady = appleCaps.speechStatus == .ready
        let speechNeedsDownload = appleCaps.speechStatus == .needsDownload

        return SettingsGroupCard(
            "AI 语音与语言",
            subtitle: "默认采用 Apple 端侧离线识别与翻译，可按需接入 Soniox 实时同传与 MOSS Pro 说话人分离",
            systemImage: "cpu"
        ) {
            StatusBadge(
                text: speechReady ? "端侧模型就绪" : (speechNeedsDownload ? "可下载离线包" : "云端引擎可用"),
                tone: speechReady ? Palette.success : Palette.inkSecondary,
                dot: true
            )
        } content: {
            SettingRow(title: "默认语音转写引擎", subtitle: "录音拉取后与实时流默认调用的识别服务") {
                BeanSelectMenu(
                    label: "默认语音转写引擎",
                    selection: $workspace.store.preferences.sttProvider,
                    options: sttOptions
                )
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            SettingRow(title: "录音源语言", subtitle: "主要会议与录音发言语种") {
                BeanSelectMenu(
                    label: "录音源语言",
                    selection: $workspace.store.preferences.sourceLanguage,
                    options: languageOptions
                )
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            SettingRow(title: "默认翻译语言", subtitle: "逐字稿全文翻译的目标语种") {
                BeanSelectMenu(
                    label: "默认翻译语言",
                    selection: $workspace.store.preferences.targetLanguage,
                    options: languageOptions
                )
            }

            if speechNeedsDownload {
                Rectangle().fill(Palette.hairlineSoft).frame(height: 1)
                SettingRow(title: "Apple 端侧离线语音包", subtitle: "下载当前源语言的离线识别资产以支持无网转写") {
                    BeanButton(
                        title: isDownloadingAssets ? "下载中…" : "下载离线语音包",
                        systemImage: "arrow.down.circle",
                        variant: .secondary,
                        size: .compact,
                        busy: isDownloadingAssets
                    ) {
                        isDownloadingAssets = true
                        Task { @MainActor in
                            defer { isDownloadingAssets = false }
                            do {
                                try await workspace.appleSpeech.downloadSpeechAssets(sourceLanguage: workspace.store.preferences.sourceLanguage)
                                appleCaps = await workspace.appleSpeech.inspectCapabilities(
                                    sourceLanguage: workspace.store.preferences.sourceLanguage,
                                    targetLanguage: workspace.store.preferences.targetLanguage
                                )
                            } catch {
                                workspace.showError(error.localizedDescription)
                            }
                        }
                    }
                    .disabled(isDownloadingAssets)
                }
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Text("Soniox API Key（可选 · 60+ 语种实时双向同传）")
                    .font(Typo.sublabelStrong)
                    .foregroundStyle(Palette.inkSecondary)
                SecureField("输入 Soniox API Key，自动加密存入本机钥匙串", text: $sonioxKey)
                    .textFieldStyle(.plain)
                    .font(Typo.monoCode)
                    .fieldSurface(compact: true)
                    .onChange(of: sonioxKey) { _, next in
                        KeychainStore.saveProviderKeys(
                            ProviderApiKeys(sonioxApiKey: next, mossApiKey: mossKey),
                            appSupportDirectory: workspace.store.baseDirectory
                        )
                    }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("MOSS Pro API Key（可选 · 高精度中文多人说话人分离）")
                    .font(Typo.sublabelStrong)
                    .foregroundStyle(Palette.inkSecondary)
                HStack(spacing: 8) {
                    SecureField("输入 MOSS Pro API Key，自动加密存入本机钥匙串", text: $mossKey)
                        .textFieldStyle(.plain)
                        .font(Typo.monoCode)
                        .fieldSurface(compact: true)
                        .onChange(of: mossKey) { _, next in
                            KeychainStore.saveProviderKeys(
                                ProviderApiKeys(sonioxApiKey: sonioxKey, mossApiKey: next),
                                appSupportDirectory: workspace.store.baseDirectory
                            )
                        }
                    if !mossKey.isEmpty {
                        BeanButton(title: "校验密钥", variant: .secondary, size: .compact) {
                            Task { @MainActor in
                                do {
                                    try await MossDiarizeQueue.validateApiKey(mossKey)
                                    mossValidationStatus = "MOSS Pro 密钥验证通过"
                                    workspace.showNotice("MOSS Pro API Key 有效")
                                } catch {
                                    mossValidationStatus = error.localizedDescription
                                    workspace.showError(error.localizedDescription)
                                }
                            }
                        }
                    }
                }
                if let mossValidationStatus {
                    Text(mossValidationStatus)
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.inkSecondary)
                }
            }
        }
    }

    // MARK: - 4. Automation Workflow Switches & Local Cache Management

    private var automationPreferencesCard: some View {
        SettingsGroupCard(
            "静默同步与自动化",
            subtitle: "配置完成后的自动静默上云、飞书妙记并行推送与转写策略",
            systemImage: "bolt.badge.clock"
        ) {
            EmptyView()
        } content: {
            SettingRow(
                title: "连接录音豆后自动队列同步上云",
                subtitle: "发现未同步录音自动按序蓝牙传输（支持断点续传与随时切 Wi-Fi 快传）"
            ) {
                Toggle("", isOn: $workspace.store.preferences.autoPullOnConnect)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            SettingRow(
                title: "上云同时自动推送飞书妙记",
                subtitle: "自动由 Railway 推送音频至飞书妙记，完成后自动拉回说话人逐字稿与 AI 纪要"
            ) {
                Toggle("", isOn: $workspace.store.preferences.autoPushFeishu)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            SettingRow(
                title: "未连接飞书时自动端侧转写",
                subtitle: "仅在未连接云端飞书妙记时作为兜底自动调用本机或已配置的语音引擎"
            ) {
                Toggle("", isOn: $workspace.store.preferences.autoTranscribeAfterPull)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Rectangle().fill(Palette.hairlineSoft).frame(height: 1)

            SettingRow(
                title: "自动增量同步至 Railway 云端",
                subtitle: "在 iPhone 与 Mac 之间静默保持录音库、星标与飞书纪要一致"
            ) {
                Toggle("", isOn: $workspace.store.preferences.autoCloudSync)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
        }
    }

    private var storageCacheCard: some View {
        let formattedSize = ByteCountFormatter.string(fromByteCount: audioCacheBytes, countStyle: .file)
        return SettingsGroupCard(
            "存储空间管理",
            subtitle: "所有录音以 Railway 云端为准，本机仅自动保留最近播放的临时缓存（上限 500 MB）",
            systemImage: "internaldrive"
        ) {
            EmptyView()
        } content: {
            SettingRow(
                title: "清除本地音频缓存",
                subtitle: "当前占用 \(formattedSize) · 清除后不影响云端数据，播放时自动按需加载"
            ) {
                BeanButton(title: "清除缓存", systemImage: "trash", variant: .secondary, size: .compact) {
                    confirmingClearCache = true
                }
                .disabled(audioCacheBytes == 0)
            }
            .confirmAction(
                "清除本地音频缓存？",
                isPresented: $confirmingClearCache,
                message: "仅清除已安全同步至云端的本地临时音频缓存，未上传的记录与断点进度不受影响。",
                confirm: "确认清除",
                destructive: true
            ) {
                _ = workspace.clearAudioCache()
                audioCacheBytes = workspace.clearableAudioCacheBytes
            }
        }
    }
}

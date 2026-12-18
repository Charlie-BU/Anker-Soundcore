import SwiftUI

struct SettingsView: View {
    @Bindable var workspace: BeanWorkspace

    // Cloud Pairing State
    @State private var endpointInput = KeychainStore.defaultRailwayEndpoint
    @State private var pairCodeOrURLInput = ""
    @State private var generatedInvite: PairingInvite?
    @State private var activeSessions: [ActiveClientSession] = []
    @State private var isLoadingInvite = false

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

    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                railwayCloudCard
                feishuMinutesCard
                aiProvidersCard
                automationPreferencesCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 32)
        }
        .background(Palette.app.ignoresSafeArea())
        .task {
            let keys = KeychainStore.loadProviderKeys()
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
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeaderLabel("Railway 云端存储与 iPhone / Mac 配对", systemImage: "icloud.fill")

            HStack(spacing: 8) {
                Circle()
                    .fill(sync.isPaired ? (sync.reachability == .offline ? Palette.warning : Palette.success) : Palette.inkTertiary)
                    .frame(width: 8, height: 8)
                Text(sync.isPaired
                    ? "已连接 \(sync.session?.normalizedEndpoint ?? "")"
                    : "未配对云端工作区")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                if sync.isPaired {
                    Button(sync.isSyncing ? "同步中…" : "立即同步") {
                        Task { @MainActor in await sync.syncNow() }
                    }
                    .font(.caption.weight(.semibold))
                    .disabled(sync.isSyncing)
                }
            }

            if sync.isPaired, let session = sync.session {
                HStack(spacing: 8) {
                    Button {
                        generatePairingQR(session: session)
                    } label: {
                        Label(isLoadingInvite ? "生成中…" : "生成新设备扫码配对码", systemImage: "qrcode")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                    }
                    .plate(17, interactive: true)
                    .disabled(isLoadingInvite)

                    Button("刷新在线设备") {
                        Task { @MainActor in
                            activeSessions = (try? await CloudPairing.listSessions(session: session)) ?? []
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Palette.inkSecondary)

                    Spacer()

                    Button("退出本机配对", role: .destructive) {
                        generatedInvite = nil
                        activeSessions = []
                        sync.signOut()
                        workspace.showNotice("已退出本机云端配对（本地录音已保留）")
                    }
                    .font(.caption)
                    .foregroundStyle(Palette.danger)
                }

                if let invite = generatedInvite {
                    VStack(spacing: 10) {
                        if let cgImage = CloudPairing.generateQRCodeImage(from: invite.pairUrl, scale: 7) {
                            Image(decorative: cgImage, scale: 1.0)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 168, height: 168)
                                .padding(10)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        Text("邀请码：\(invite.code)（10 分钟内单次有效）")
                            .font(.footnote.weight(.semibold).monospaced())
                        HStack(spacing: 12) {
                            Button("复制邀请码") {
                                copyToPasteboard(invite.code)
                                workspace.showNotice("已复制配对邀请码 \(invite.code)")
                            }
                            Button("复制配对链接") {
                                copyToPasteboard(invite.pairUrl)
                                workspace.showNotice("已复制 soundbean:// 配对链接")
                            }
                        }
                        .font(.caption.weight(.medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(14)
                    .background(Palette.inset, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                if !activeSessions.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("已授权客户端 (\(activeSessions.count))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Palette.inkSecondary)
                        ForEach(activeSessions) { client in
                            HStack {
                                Image(systemName: client.platform == "macos" ? "laptopcomputer" : "iphone")
                                    .font(.caption)
                                Text(client.deviceName)
                                    .font(.caption.weight(client.isCurrent ? .semibold : .regular))
                                if client.isCurrent {
                                    Text("本机")
                                        .font(.caption2)
                                        .foregroundStyle(Palette.accentText)
                                }
                                Spacer()
                                if !client.isCurrent {
                                    Button("移除") {
                                        Task { @MainActor in
                                            try? await CloudPairing.revokeSession(id: client.id, session: session)
                                            activeSessions = (try? await CloudPairing.listSessions(session: session)) ?? []
                                        }
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(Palette.danger)
                                }
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            } else {
                TextField("Railway 服务地址", text: $endpointInput)
                    .textFieldStyle(.plain)
                    .font(.caption.monospaced())
                    .fieldSurface()
                TextField("输入 8 位配对邀请码或粘贴 soundbean://pair 链接", text: $pairCodeOrURLInput)
                    .textFieldStyle(.plain)
                    .font(.caption.monospaced())
                    .fieldSurface()
                Button("连接 Railway 云端") {
                    Task { @MainActor in
                        do {
                            if let parsed = CloudPairing.parsePairInput(pairCodeOrURLInput, fallbackEndpoint: endpointInput) {
                                let creds = try await CloudPairing.pair(endpoint: parsed.endpoint, inviteCode: parsed.inviteCode)
                                sync.adoptSession(creds)
                                workspace.showNotice("已成功配对 Railway 云端！")
                            } else {
                                let creds = try await CloudPairing.pair(endpoint: endpointInput, bootstrap: true)
                                sync.adoptSession(creds)
                                workspace.showNotice("已初始化云端主会话！")
                            }
                        } catch {
                            workspace.showError(error.localizedDescription)
                        }
                    }
                }
                .buttonStyle(InkButton())
            }
        }
        .padding(16)
        .cardSurface()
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
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeaderLabel("飞书妙记双向互通（独立于硬件绑定）", systemImage: "sparkles.rectangle.stack.fill")

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(fStatus.connected
                        ? "已连接飞书账号\(fStatus.userName.map { "：\($0)" } ?? "")"
                        : "支持拉取飞书妙记逐字稿/纪要，以及将录音豆音频一键推上妙记")
                        .font(.subheadline.weight(.medium))
                    if let appId = fStatus.appId, !appId.isEmpty {
                        Text("App ID: \(appId)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(Palette.inkTertiary)
                    }
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button {
                    Task { @MainActor in await workspace.syncFeishuMinutes(urlOrToken: feishuMinuteUrlInput) }
                } label: {
                    Label(workspace.isSyncingFeishu ? "同步中…" : "同步飞书妙记", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                }
                .plate(17, interactive: true)
                .disabled(workspace.isSyncingFeishu)

                #if os(macOS)
                if FeishuMinutesClient.detectLocalLarkCliPath() != nil {
                    Button {
                        Task { @MainActor in
                            await workspace.syncFeishuMinutes(urlOrToken: feishuMinuteUrlInput, preferLocalCli: true)
                        }
                    } label: {
                        Label("从本机 lark-cli 同步上云", systemImage: "terminal")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                    }
                    .plate(17, interactive: true)
                    .disabled(workspace.isSyncingFeishu)
                }
                #endif

                Button("网页 OAuth 授权") {
                    Task { @MainActor in
                        do {
                            let authURL = try await workspace.feishuClient.startOAuth()
                            openURL(authURL)
                        } catch {
                            showingFeishuConfig = true
                            workspace.showError("请先填写飞书应用 App Secret 或直接粘贴 User Access Token")
                        }
                    }
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 12)
                .frame(height: 34)
                .plate(17, interactive: true)

                Button(showingFeishuConfig ? "收起配置" : "凭证配置") {
                    showingFeishuConfig.toggle()
                }
                .font(.caption)
                .foregroundStyle(Palette.inkSecondary)

                if fStatus.connected {
                    Button("断开飞书", role: .destructive) {
                        Task { @MainActor in
                            try? await workspace.feishuClient.disconnect()
                            workspace.showNotice("已断开云端飞书妙记连接")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Palette.danger)
                }
            }

            HStack(spacing: 8) {
                TextField("粘贴指定飞书妙记链接或 minute_token（留空则拉取最近列表）", text: $feishuMinuteUrlInput)
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .fieldSurface()
                if !feishuMinuteUrlInput.isEmpty {
                    Button("申请权限") {
                        if let tk = FeishuMinutesClient.extractMinuteToken(feishuMinuteUrlInput) {
                            Task { @MainActor in
                                try? await workspace.feishuClient.applyPermission(minuteToken: tk)
                                workspace.showNotice("已向妙记所有者发送查看权限申请")
                            }
                        }
                    }
                    .font(.caption)
                }
            }

            if showingFeishuConfig {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("飞书 App ID (如 cli_xxxxxxxxxxxxxxxx)", text: $feishuAppId)
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .fieldSurface()
                    SecureField("飞书 App Secret（用于 Railway 自动刷新 OAuth 令牌）", text: $feishuAppSecret)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .fieldSurface()
                    if !feishuAppId.isEmpty && !feishuAppSecret.isEmpty {
                        Button("保存 App ID / Secret 并开启网页 OAuth") {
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
                        .font(.caption.weight(.semibold))
                    }

                    Divider()
                    SecureField("或直接粘贴飞书 user_access_token (u-...)", text: $feishuAccessTokenInput)
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .fieldSurface()
                    if !feishuAccessTokenInput.isEmpty {
                        Button("导入飞书 User Token 到云端") {
                            Task { @MainActor in
                                do {
                                    try await workspace.feishuClient.importUserToken(accessToken: feishuAccessTokenInput, appId: feishuAppId)
                                    feishuAccessTokenInput = ""
                                    workspace.showNotice("飞书令牌已存入 Railway 云端，双端可立即同步妙记")
                                } catch {
                                    workspace.showError(error.localizedDescription)
                                }
                            }
                        }
                        .buttonStyle(InkButton())
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - 3. AI Speech & Translation Providers

    private var aiProvidersCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderLabel("AI 语音转写、说话人分离与离线模型", systemImage: "cpu")

            Picker("默认语音引擎", selection: $workspace.store.preferences.sttProvider) {
                ForEach(SttProviderKind.allCases) { p in
                    Text(p.title).tag(p.rawValue)
                }
            }

            HStack(spacing: 12) {
                Picker("录音语言", selection: $workspace.store.preferences.sourceLanguage) {
                    ForEach(LanguageOption.commonPresets) { lang in
                        Text(lang.name).tag(lang.code)
                    }
                }
                Picker("翻译目标", selection: $workspace.store.preferences.targetLanguage) {
                    ForEach(LanguageOption.commonPresets) { lang in
                        Text(lang.name).tag(lang.code)
                    }
                }
            }

            HStack {
                Text("Apple 端侧语音包状态：\(appleCaps.speechStatus == .ready ? "已就绪 (离线可用)" : (appleCaps.speechStatus == .needsDownload ? "需下载语言包" : "系统受限"))")
                    .font(.caption)
                    .foregroundStyle(Palette.inkSecondary)
                Spacer()
                if appleCaps.speechStatus == .needsDownload {
                    Button(isDownloadingAssets ? "下载中…" : "下载离线包") {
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
                    .font(.caption.weight(.semibold))
                    .disabled(isDownloadingAssets)
                }
            }

            SecureField("Soniox API Key（可选，支持 60+ 语种实时双向同传）", text: $sonioxKey)
                .textFieldStyle(.plain)
                .font(.caption.monospaced())
                .fieldSurface()
                .onChange(of: sonioxKey) { _, next in
                    KeychainStore.saveProviderKeys(ProviderApiKeys(sonioxApiKey: next, mossApiKey: mossKey))
                }

            HStack(spacing: 8) {
                SecureField("MOSS Pro API Key（可选，高精度中文多人说话人分离）", text: $mossKey)
                    .textFieldStyle(.plain)
                    .font(.caption.monospaced())
                    .fieldSurface()
                    .onChange(of: mossKey) { _, next in
                        KeychainStore.saveProviderKeys(ProviderApiKeys(sonioxApiKey: sonioxKey, mossApiKey: next))
                    }
                if !mossKey.isEmpty {
                    Button("校验") {
                        Task { @MainActor in
                            do {
                                try await MossDiarizeQueue.validateApiKey(mossKey)
                                mossValidationStatus = "MOSS Pro 验证通过"
                                workspace.showNotice("MOSS Pro API Key 校验有效")
                            } catch {
                                mossValidationStatus = error.localizedDescription
                                workspace.showError(error.localizedDescription)
                            }
                        }
                    }
                    .font(.caption.weight(.semibold))
                }
            }
            if let mossValidationStatus {
                Text(mossValidationStatus)
                    .font(.caption2)
                    .foregroundStyle(Palette.inkSecondary)
            }
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: - 4. Automation Toggles

    private var automationPreferencesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeaderLabel("自动化工作流", systemImage: "gearshape.2")

            Toggle("蓝牙连接录音豆后自动拉取小型新录音 (≤ 2.5 MB)", isOn: $workspace.store.preferences.autoPullOnConnect)
                .font(.subheadline)
            Toggle("录音导出完成后自动离线转写并提炼 AI 纪要", isOn: $workspace.store.preferences.autoTranscribeAfterPull)
                .font(.subheadline)
            Toggle("本地变更自动增量同步至 Railway 云端", isOn: $workspace.store.preferences.autoCloudSync)
                .font(.subheadline)
        }
        .padding(16)
        .cardSurface()
    }
}

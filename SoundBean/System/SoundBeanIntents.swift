import AppIntents
import Foundation

struct StartBeanRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "开始安克录音豆录音"
    static let description = IntentDescription("立即通过蓝牙启动安克 AI 录音豆（D3200）录音并开启实时流式转写，可绑定至 iPhone 操作按钮（Action Button）或快捷指令。")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ws = BeanWorkspace.shared
        if !ws.ble.isConnected {
            await ws.autoReconnectIfPossible()
        }
        guard ws.ble.isConnected else {
            ws.isShowingScanner = true
            return .result(dialog: "正在打开安克录音豆扫描连接…")
        }
        await ws.startBeanRecording()
        return .result(dialog: "安克录音豆已开始录音。")
    }
}

struct StopBeanRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "停止安克录音豆录音"
    static let description = IntentDescription("停止当前正在进行的录音豆录音，自动保存音频并提炼 AI 纪要。")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ws = BeanWorkspace.shared
        await ws.stopBeanRecording()
        return .result(dialog: "已停止录音豆录音并正在保存。")
    }
}

struct MarkBeanHighlightIntent: AppIntent {
    static let title: LocalizedStringResource = "标记录音豆重点星标"
    static let description = IntentDescription("在当前录音或回放进度处插入一颗重点星标（★），与机身双击标记互通。")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        BeanWorkspace.shared.markLiveHighlight()
        return .result(dialog: "已标记重点星标。")
    }
}

struct SyncBeanCloudIntent: AppIntent {
    static let title: LocalizedStringResource = "同步安克录音豆与飞书妙记"
    static let description = IntentDescription("将本地录音与 Railway 云端及飞书妙记进行增量同步。")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ws = BeanWorkspace.shared
        await ws.syncEngine.syncNow()
        return .result(dialog: "已完成云端同步。")
    }
}

struct SoundBeanAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartBeanRecordingIntent(),
            phrases: [
                "用 \(.applicationName) 开始录音",
                "启动 \(.applicationName) 录音",
            ],
            shortTitle: "开始录音豆录音",
            systemImageName: "record.circle.fill"
        )
        AppShortcut(
            intent: StopBeanRecordingIntent(),
            phrases: [
                "用 \(.applicationName) 停止录音",
            ],
            shortTitle: "停止录音豆录音",
            systemImageName: "stop.circle.fill"
        )
        AppShortcut(
            intent: MarkBeanHighlightIntent(),
            phrases: [
                "在 \(.applicationName) 标记重点",
            ],
            shortTitle: "标记重点 ★",
            systemImageName: "star.fill"
        )
        AppShortcut(
            intent: SyncBeanCloudIntent(),
            phrases: [
                "同步 \(.applicationName)",
            ],
            shortTitle: "云端与妙记同步",
            systemImageName: "icloud.and.arrow.up.fill"
        )
    }
}

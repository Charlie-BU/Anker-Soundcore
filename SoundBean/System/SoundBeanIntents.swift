import AppIntents
import Foundation

struct MarkBeanHighlightIntent: AppIntent {
    static let title: LocalizedStringResource = "标记录音豆重点星标"
    static let description = IntentDescription("在当前回放进度处插入一颗重点星标（★），与机身双击标记互通。")
    static let openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        BeanWorkspace.shared.markPlaybackHighlight()
        return .result(dialog: "已标记重点星标。")
    }
}

struct SyncBeanCloudIntent: AppIntent {
    static let title: LocalizedStringResource = "同步安克录音豆与飞书妙记"
    static let description = IntentDescription("将录音与 Railway 云端及飞书妙记进行增量同步。")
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

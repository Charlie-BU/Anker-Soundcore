import SwiftUI

@main
struct SoundBeanApp: App {
    private static let isUnitTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    @State private var workspace: BeanWorkspace? = SoundBeanApp.isUnitTesting ? nil : BeanWorkspace.shared
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some Scene {
        WindowGroup("安克录音豆", id: "main") {
            if let workspace {
                WorkspaceShell(workspace: workspace)
                    #if os(macOS)
                    .frame(minWidth: 920, idealWidth: 1120, minHeight: 620, idealHeight: 740)
                    #endif
                    .onOpenURL { url in
                        workspace.handleIncomingURL(url)
                    }
            } else {
                EmptyView()
            }
        }
        #if os(macOS)
        .defaultSize(width: 1120, height: 740)
        #endif

        #if os(macOS)
        MenuBarExtra(isInserted: .constant(!Self.isUnitTesting)) {
            if let workspace {
                VStack(alignment: .leading, spacing: 6) {
                    Text(workspace.ble.isConnected
                        ? "\(workspace.ble.connectedDeviceName ?? "soundcore Work") · 豆 \(workspace.deviceInfo.displayBatteryPercent)%"
                        : "安克录音豆（未连接蓝牙）")
                        .font(.headline)

                    Divider()

                    Button(workspace.isRecordingOnBean ? "停止录音豆录音" : "开始录音豆录音") {
                        Task { @MainActor in
                            if workspace.isRecordingOnBean {
                                await workspace.stopBeanRecording()
                            } else if workspace.ble.isConnected {
                                await workspace.startBeanRecording()
                            } else {
                                openWindow(id: "main")
                                workspace.isShowingScanner = true
                            }
                        }
                    }
                    .keyboardShortcut("r", modifiers: [.command])

                    Button("标记重点 ★") {
                        workspace.markLiveHighlight()
                    }
                    .disabled(!workspace.isRecordingOnBean && workspace.playback.activeRecordingId == nil)

                    Button(workspace.syncEngine.isSyncing ? "云端同步中…" : "立即同步 Railway 云端") {
                        Task { @MainActor in await workspace.syncEngine.syncNow() }
                    }

                    Button(workspace.isSyncingFeishu ? "飞书妙记同步中…" : "同步飞书妙记") {
                        Task { @MainActor in await workspace.syncFeishuMinutes() }
                    }

                    Divider()

                    Button("打开主工作台") {
                        NSApplication.shared.activate(ignoringOtherApps: true)
                        openWindow(id: "main")
                    }

                    Button("退出安克录音豆") {
                        NSApplication.shared.terminate(nil)
                    }
                    .keyboardShortcut("q", modifiers: [.command])
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: workspace?.isRecordingOnBean == true ? "record.circle.fill" : "waveform")
                if workspace?.isRecordingOnBean == true, let started = workspace?.recordingStartedAt {
                    let sec = max(0, Int(Date.now.timeIntervalSince(started)))
                    Text(String(format: "%02d:%02d", sec / 60, sec % 60))
                        .monospacedDigit()
                } else if workspace?.ble.isConnected == true, let pct = workspace?.deviceInfo.displayBatteryPercent {
                    Text("\(pct)%")
                        .monospacedDigit()
                }
            }
        }
        #endif
    }
}

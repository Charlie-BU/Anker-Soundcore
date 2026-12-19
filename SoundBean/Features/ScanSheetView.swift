import SwiftUI

struct ScanSheetView: View {
    @Bindable var workspace: BeanWorkspace
    @State private var scanError: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetTitle("扫描安克录音豆", busy: workspace.ble.isConnecting) {
                BeanButton(
                    title: workspace.ble.isScanning ? "暂停" : "重新扫描",
                    variant: .secondary,
                    size: .compact
                ) {
                    if workspace.ble.isScanning {
                        workspace.ble.stopScan()
                    } else {
                        triggerScan()
                    }
                }
            }

            VStack(spacing: 10) {
                BeanGlyph(state: workspace.ble.isScanning ? .scanning : .offline, size: 66)
                Text(workspace.ble.isConnecting
                    ? "正在建立蓝牙连接与 0B/8B 鉴权握手…"
                    : (workspace.ble.isScanning ? "正在搜索附近的 D3200 录音豆（已发现 \(workspace.ble.adsSeenCount) 次广播）…" : "扫描已暂停"))
                    .font(Typo.secondaryBody)
                    .foregroundStyle(Palette.inkSecondary)
                if let scanError {
                    Text(scanError)
                        .font(Typo.sublabel)
                        .foregroundStyle(Palette.danger)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)

            ScrollView {
                VStack(spacing: 10) {
                    if workspace.ble.scannedDevices.isEmpty {
                        BlankSlate(
                            symbol: "dot.radiowaves.left.and.right",
                            title: "正在寻找附近的安克录音豆",
                            hint: "请打开充电舱或轻按录音豆机身唤醒蓝牙，并确保未被其他设备独占连接。"
                        )
                    } else {
                        ForEach(workspace.ble.scannedDevices) { dev in
                            Button {
                                connect(dev)
                            } label: {
                                HStack(spacing: 12) {
                                    BeanGlyph(state: .connected, size: 44)
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(dev.displayName)
                                                .font(Typo.cardTitle)
                                                .foregroundStyle(Palette.ink)
                                            if dev.isD3200 {
                                                StatusBadge(text: "D3200", tone: Palette.accentText)
                                            }
                                        }
                                        Text(dev.subtitle)
                                            .font(Typo.sublabel)
                                            .foregroundStyle(Palette.inkSecondary)
                                    }
                                    Spacer()
                                    Text("\(dev.rssi) dBm")
                                        .font(Typo.sublabel.monospacedDigit())
                                        .foregroundStyle(Palette.inkTertiary)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Palette.inkTertiary)
                                }
                                .padding(15)
                                .cardSurface(radius: 14)
                                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(TactilePressStyle())
                            .disabled(workspace.ble.isConnecting)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 20)
            }
        }
        .sheetSurface()
        .task {
            triggerScan()
        }
        .onDisappear {
            workspace.ble.stopScan()
        }
    }

    private func triggerScan() {
        scanError = nil
        Task { @MainActor in
            do {
                try await workspace.ble.startScan()
            } catch {
                scanError = error.localizedDescription
            }
        }
    }

    private func connect(_ dev: ScannedBeanDevice) {
        scanError = nil
        Task { @MainActor in
            do {
                try await workspace.connectToDevice(peripheralId: dev.peripheralId, nameHint: dev.displayName)
                dismiss()
            } catch {
                scanError = error.localizedDescription
            }
        }
    }
}

import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

extension Color {
    init(rgba value: UInt32) {
        self.init(
            .sRGB,
            red: Double(value >> 24) / 255,
            green: Double((value >> 16) & 255) / 255,
            blue: Double((value >> 8) & 255) / 255,
            opacity: Double(value & 255) / 255
        )
    }

    static func themed(_ light: UInt32, _ dark: UInt32) -> Color {
        #if os(iOS)
        return Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat(value >> 24) / 255,
                green: CGFloat((value >> 16) & 255) / 255,
                blue: CGFloat((value >> 8) & 255) / 255,
                alpha: CGFloat(value & 255) / 255
            )
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(value >> 24) / 255,
                green: CGFloat((value >> 16) & 255) / 255,
                blue: CGFloat((value >> 8) & 255) / 255,
                alpha: CGFloat(value & 255) / 255
            )
        })
        #endif
    }
}

/// Beautiful UI × Liquid Glass neutral cool-gray hierarchy + WCAG AA/AAA ink ramp (Light & Dark).
enum Palette {
    // Surfaces & elevation (`--b-page`, `--b-canvas`, `--b-surface`, `--b-surface-raised`, `--b-inset`, `--b-hover`)
    static let app = Color.themed(0xFAFAFBFF, 0x0C0D10FF)
    static let canvas = Color.themed(0xF1F2F4FF, 0x131519FF)
    static let surface = Color.themed(0xFFFFFFFF, 0x181A1FFF)
    static let surfaceRaised = Color.themed(0xFFFFFFFF, 0x20232AFF)
    static let inset = Color.themed(0xF6F7F9FF, 0x14161BFF)
    static let hover = Color.themed(0xF3F4F6FF, 0x242830FF)

    // Ink ramp (`--b-ink`, `--b-on-ink`, `--b-ink-2`, `--b-ink-3`)
    static let ink = Color.themed(0x18191CFF, 0xF2F3F6FF)
    static let onInk = Color.themed(0xFFFFFFFF, 0x131418FF)
    static let inkSecondary = Color.themed(0x5E6470FF, 0xA6ACB8FF)
    static let inkTertiary = Color.themed(0x8C929EFF, 0x6E7482FF)

    // Crisp 1px hairlines (`--b-line`, `--b-line-strong`, `--b-line-soft`)
    static let hairline = Color.themed(0x18191C17, 0xFFFFFF17)
    static let hairlineStrong = Color.themed(0x18191C28, 0xFFFFFF26)
    static let hairlineSoft = Color.themed(0x18191C0E, 0xFFFFFF0E)

    // Semantic accents (strictly for status, focus, waveform progress, highlights, and destructive actions)
    static let accent = Color.themed(0x1A6EE0FF, 0x52A2FFFF)
    static let accentText = Color.themed(0x1364D4FF, 0x76B8FFFF)
    static let success = Color.themed(0x0E8750FF, 0x38D591FF)
    static let danger = Color.themed(0xD42A38FF, 0xFF5C6AFF)
    static let warning = Color.themed(0xB86200FF, 0xFFAD33FF)

    static let recording = Color.themed(0xE02838FF, 0xFF5263FF)
    static let highlight = Color.themed(0xC26D00FF, 0xFFB429FF)
    static let feishu = Color.themed(0x0075C9FF, 0x4DB6FFFF)

    static let speakerInks: [Color] = [
        Color.themed(0x1364D4FF, 0x76B8FFFF),
        Color.themed(0x0E8750FF, 0x38D591FF),
        Color.themed(0x7B52C7FF, 0xB89BFFFF),
        Color.themed(0xB86200FF, 0xFFB020FF),
        Color.themed(0xC9386FFF, 0xFF7EB0FF),
        Color.themed(0x007E92FF, 0x4FD6EAFF),
    ]

    static func speakerColor(for speaker: String) -> Color {
        let hash = speaker.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0x7FFFFFFF }
        return speakerInks[hash % speakerInks.count]
    }
}

/// CJK-calibrated cross-platform typography ramp (eliminating macOS's tiny 10–11pt Aqua legacy sizes
/// and ensuring generous, effortless readability across both macOS Retina displays and iOS).
enum Typo {
    #if os(macOS)
    static let heroTitle = Font.system(size: 21, weight: .semibold)
    static let sectionTitle = Font.system(size: 17, weight: .semibold)
    static let cardTitle = Font.system(size: 16, weight: .semibold)
    static let readingBody = Font.system(size: 16, weight: .regular)
    static let rowTitle = Font.system(size: 15, weight: .medium)
    static let control = Font.system(size: 14.5, weight: .medium)
    static let controlStrong = Font.system(size: 14.5, weight: .semibold)
    static let controlCompact = Font.system(size: 13.5, weight: .medium)
    static let controlCompactStrong = Font.system(size: 13.5, weight: .semibold)
    static let secondaryBody = Font.system(size: 14, weight: .regular)
    static let sublabel = Font.system(size: 13, weight: .regular)
    static let sublabelStrong = Font.system(size: 13, weight: .semibold)
    static let badge = Font.system(size: 12.5, weight: .medium)
    static let badgeStrong = Font.system(size: 12.5, weight: .semibold)
    static let monoCode = Font.system(size: 13.5, weight: .regular, design: .monospaced)
    static func sidebarItem(active: Bool) -> Font {
        .system(size: 14.5, weight: active ? .semibold : .regular)
    }
    #else
    static let heroTitle = Font.system(size: 22, weight: .semibold)
    static let sectionTitle = Font.system(size: 18, weight: .semibold)
    static let cardTitle = Font.system(size: 17, weight: .semibold)
    static let readingBody = Font.system(size: 17, weight: .regular)
    static let rowTitle = Font.system(size: 16, weight: .medium)
    static let control = Font.system(size: 15.5, weight: .medium)
    static let controlStrong = Font.system(size: 15.5, weight: .semibold)
    static let controlCompact = Font.system(size: 14.5, weight: .medium)
    static let controlCompactStrong = Font.system(size: 14.5, weight: .semibold)
    static let secondaryBody = Font.system(size: 15, weight: .regular)
    static let sublabel = Font.system(size: 13.5, weight: .regular)
    static let sublabelStrong = Font.system(size: 13.5, weight: .semibold)
    static let badge = Font.system(size: 12.5, weight: .medium)
    static let badgeStrong = Font.system(size: 12.5, weight: .semibold)
    static let monoCode = Font.system(size: 14, weight: .regular, design: .monospaced)
    static func sidebarItem(active: Bool) -> Font {
        .system(size: 15.5, weight: active ? .semibold : .regular)
    }
    #endif
}

func copyToPasteboard(_ value: String) {
    #if os(iOS)
    UIPasteboard.general.string = value
    #else
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
    #endif
}

@MainActor
func shareOrExportAudioFile(_ url: URL, suggestedTitle: String) throws {
    let safeBase = suggestedTitle
        .replacingOccurrences(of: "/", with: "-")
        .replacingOccurrences(of: ":", with: "-")
        .replacingOccurrences(of: "\\", with: "-")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let ext = url.pathExtension.isEmpty ? "m4a" : url.pathExtension
    let exportFilename = "\(safeBase.isEmpty ? "录音音频" : safeBase).\(ext)"

    #if os(iOS)
    let shareDir = FileManager.default.temporaryDirectory.appendingPathComponent("SoundBeanShare", isDirectory: true)
    try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)
    let stagedURL = shareDir.appendingPathComponent(exportFilename)
    if stagedURL.standardizedFileURL != url.standardizedFileURL {
        try? FileManager.default.removeItem(at: stagedURL)
        if (try? FileManager.default.linkItem(at: url, to: stagedURL)) == nil {
            try FileManager.default.copyItem(at: url, to: stagedURL)
        }
    }

    guard let scene = UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .first(where: { $0.activationState == .foregroundActive })
        ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
          let root = scene.keyWindow?.rootViewController else {
        return
    }
    var top = root
    while let presented = top.presentedViewController {
        top = presented
    }
    let activity = UIActivityViewController(activityItems: [stagedURL], applicationActivities: nil)
    if let pop = activity.popoverPresentationController {
        pop.sourceView = top.view
        pop.sourceRect = CGRect(x: top.view.bounds.midX, y: 64, width: 1, height: 1)
    }
    top.present(activity, animated: true)
    #else
    let panel = NSSavePanel()
    panel.nameFieldStringValue = exportFilename
    panel.canCreateDirectories = true
    if panel.runModal() == .OK, let dest = panel.url, dest.standardizedFileURL != url.standardizedFileURL {
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: url, to: dest)
    }
    #endif
}

#if os(macOS)
@MainActor
func revealAudioInFinder(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
}
#endif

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

/// Neutral paper-and-ink design tokens adapted from Charlie's MausBot (`WebDesign`)
/// with recording, highlight, and Feishu Minutes semantic accents.
enum Palette {
    static let app = Color.themed(0xFCFCFCFF, 0x141414FF)
    static let panel = Color.themed(0xF5F5F5FF, 0x1C1C1EFF)
    static let card = Color.themed(0xEFEFEFFF, 0x242426FF)
    static let raised = Color.themed(0xE4E4E4FF, 0x2C2C2EFF)
    static let composer = Color.themed(0xFFFFFFFF, 0x2C2C2EFF)
    static let inset = Color.themed(0xE9E9E9FF, 0x1C1C1EFF)
    static let control = Color.themed(0xE3E3E3FF, 0x2C2C2EFF)

    static let ink = Color.themed(0x1C1C1CFF, 0xF5F5F5FF)
    static let inkSecondary = Color.themed(0x1C1C1CAD, 0xF5F5F5A8)
    static let inkTertiary = Color.themed(0x1C1C1CA6, 0xF5F5F591)
    static let hairline = Color.themed(0x1C1C1C3D, 0x3A3A3CFF)

    static let accent = Color.themed(0x126FD4FF, 0x1084FEFF)
    static let accentText = Color.themed(0x0B69CCFF, 0x7FC0FFFF)
    static let success = Color.themed(0x007A44FF, 0x38D591FF)
    static let danger = Color.themed(0xCD2834FF, 0xFF5667FF)
    static let warning = Color.themed(0x9C5B00FF, 0xFF9800FF)

    static let recording = Color.themed(0xD92332FF, 0xFF4F60FF)
    static let highlight = Color.themed(0xAF6100FF, 0xFFB020FF)
    static let feishu = Color.themed(0x0078CBFF, 0x45B4FFFF)

    static let speakerInks: [Color] = [
        Color.themed(0x0B69CCFF, 0x7FC0FFFF),
        Color.themed(0x007A44FF, 0x38D591FF),
        Color.themed(0x8057C8FF, 0xB89BFFFF),
        Color.themed(0xAF6100FF, 0xFFB020FF),
        Color.themed(0xD03B73FF, 0xFF7EB0FF),
        Color.themed(0x008094FF, 0x4FD6EAFF),
    ]

    static func speakerColor(for speaker: String) -> Color {
        let hash = speaker.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0x7FFFFFFF }
        return speakerInks[hash % speakerInks.count]
    }
}

func copyToPasteboard(_ value: String) {
    #if os(iOS)
    UIPasteboard.general.string = value
    #else
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
    #endif
}

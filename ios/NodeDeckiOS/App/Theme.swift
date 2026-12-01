import SwiftUI
import UIKit

enum AppTheme {
    static let accent = Color(red: 0.08, green: 0.52, blue: 0.46)
    static let accentSoft = Color(red: 0.08, green: 0.52, blue: 0.46).opacity(0.14)
    static let online = Color(red: 0.16, green: 0.62, blue: 0.37)
    static let offline = Color(red: 0.78, green: 0.25, blue: 0.27)
    static let warning = Color(red: 0.84, green: 0.52, blue: 0.12)
    static let info = Color(red: 0.18, green: 0.48, blue: 0.75)
    static let mesh = Color(red: 0.46, green: 0.35, blue: 0.72)

    static let cardBackground = Color(uiColor: .secondarySystemGroupedBackground)
    static let groupedBackground = Color(uiColor: .systemGroupedBackground)
    static let subtleBorder = Color(uiColor: .separator).opacity(0.45)

    static func avatarColor(for key: String) -> Color {
        let value = key.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        let palette: [Color] = [
            Color(red: 0.12, green: 0.47, blue: 0.45),
            Color(red: 0.20, green: 0.38, blue: 0.62),
            Color(red: 0.57, green: 0.38, blue: 0.19),
            Color(red: 0.44, green: 0.34, blue: 0.55)
        ]
        return palette[value % palette.count]
    }

    static func platformSymbol(_ platform: String) -> String {
        switch platform.lowercased() {
        case "macos", "darwin": return "desktopcomputer"
        case "linux": return "server.rack"
        case "windows": return "pc"
        case "android": return "iphone"
        case "ios", "ipados": return "ipad"
        default: return "display"
        }
    }
}

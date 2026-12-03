import Foundation
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable, Codable {
    case system
    case zhHans = "zh-Hans"
    case en

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "Follow System / 跟随系统"
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }

    var isChinese: Bool {
        switch self {
        case .zhHans: return true
        case .en: return false
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            return preferred.hasPrefix("zh")
        }
    }
}

enum AppAppearance: String, CaseIterable, Identifiable, Codable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    @MainActor
    var displayName: String {
        switch self {
        case .system: return L("Follow System", "跟随系统")
        case .light: return L("Light", "浅色模式")
        case .dark: return L("Dark", "深色模式")
        }
    }
}

@MainActor
final class LocalizationStore: ObservableObject {
    static let shared = LocalizationStore()

    @Published var language: AppLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "nodedeck.ios.language")
        }
    }

    @Published var appearance: AppAppearance {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "nodedeck.ios.appearance")
        }
    }

    private init() {
        let raw = UserDefaults.standard.string(forKey: "nodedeck.ios.language") ?? AppLanguage.system.rawValue
        self.language = AppLanguage(rawValue: raw) ?? .system
        let rawApp = UserDefaults.standard.string(forKey: "nodedeck.ios.appearance") ?? AppAppearance.system.rawValue
        self.appearance = AppAppearance(rawValue: rawApp) ?? .system
    }

    var isChinese: Bool { language.isChinese }

    func t(_ en: String, _ zh: String) -> String {
        isChinese ? zh : en
    }
}

@MainActor
func L(_ en: String, _ zh: String) -> String {
    LocalizationStore.shared.t(en, zh)
}

import Foundation
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case en

    var id: String { rawValue }

    @MainActor
    var menuTitle: String {
        switch self {
        case .system:
            return AppLocalization.shared.isChinese ? "跟随系统 (System)" : "System Default"
        case .zhHans:
            return "简体中文"
        case .en:
            return "English"
        }
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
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

    var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    @MainActor
    var menuTitle: String {
        switch self {
        case .system: return AppLocalization.shared.t("跟随系统", "System")
        case .light: return AppLocalization.shared.t("浅色模式", "Light")
        case .dark: return AppLocalization.shared.t("深色模式", "Dark")
        }
    }
}

@MainActor
final class AppLocalization: ObservableObject {
    static let shared = AppLocalization()
    private static let storageKey = "nodedeck.language"
    private static let appearanceKey = "nodedeck.appearance"

    @Published var language: AppLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: Self.storageKey)
        }
    }

    @Published var appearance: AppAppearance {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: Self.appearanceKey)
        }
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.storageKey) ?? AppLanguage.system.rawValue
        self.language = AppLanguage(rawValue: saved) ?? .system
        let savedApp = UserDefaults.standard.string(forKey: Self.appearanceKey) ?? AppAppearance.system.rawValue
        self.appearance = AppAppearance(rawValue: savedApp) ?? .system
    }

    func cycleAppearance() {
        switch appearance {
        case .system: appearance = .light
        case .light: appearance = .dark
        case .dark: appearance = .system
        }
    }

    var isChinese: Bool {
        switch language {
        case .zhHans:
            return true
        case .en:
            return false
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            return preferred.hasPrefix("zh")
        }
    }

    func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    func toggleChineseEnglish() {
        language = isChinese ? .en : .zhHans
    }
}

@MainActor
func L(_ zh: String, _ en: String) -> String {
    AppLocalization.shared.t(zh, en)
}

extension SidebarFilter {
    @MainActor
    var localizedTitle: String {
        switch self {
        case .all: return L("全部", "All")
        case .online: return L("在线", "Online")
        case .mounted: return L("已挂载", "Mounted")
        case .gpu: return L("GPU", "GPU")
        }
    }
}

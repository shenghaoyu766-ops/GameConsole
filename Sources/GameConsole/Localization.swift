import Foundation
import SwiftUI

/// UI language: system default, Simplified Chinese or English.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zh
    case en
    var id: String { rawValue }
    private static var systemIsChinese: Bool {
        (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("zh")
    }
    /// Picks the right string for this language setting.
    func pick(_ zh: String, _ en: String) -> String {
        switch self {
        case .zh: return zh
        case .en: return en
        case .system: return Self.systemIsChinese ? zh : en
        }
    }
    /// Label for the language picker (system uses the current UI language, native names otherwise).
    func pickerLabel(ui: AppLanguage) -> String {
        switch self {
        case .system: return ui.pick("跟随系统", "System")
        case .zh: return "简体中文"
        case .en: return "English"
        }
    }
}

private struct AppLanguageKey: EnvironmentKey {
    static let defaultValue: AppLanguage = .system
}

extension EnvironmentValues {
    var appLanguage: AppLanguage {
        get { self[AppLanguageKey.self] }
        set { self[AppLanguageKey.self] = newValue }
    }
}

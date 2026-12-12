import Foundation
import SwiftUI

/// The languages Reclip ships, matching Recordly's set.
enum AppLanguage: String, CaseIterable, Identifiable, Codable {
    case system
    case en, es, fr, it, ko, nl, ptBR = "pt-BR", ru, zhHans = "zh-Hans", zhHant = "zh-Hant"

    var id: String { rawValue }

    /// Shown in its own language — a reader looking for their language recognises it there,
    /// not under an English exonym they may not know.
    var label: String {
        switch self {
        case .system: return "System"
        case .en: return "English"
        case .es: return "Español"
        case .fr: return "Français"
        case .it: return "Italiano"
        case .ko: return "한국어"
        case .nl: return "Nederlands"
        case .ptBR: return "Português (BR)"
        case .ru: return "Русский"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        }
    }

    /// The table this language reads from. `.system` resolves against the user's preferred
    /// languages, falling back to English.
    var resolvedCode: String {
        guard self == .system else { return rawValue }
        let preferred = Locale.preferredLanguages.first ?? "en"
        for candidate in AppLanguage.allCases where candidate != .system {
            // "pt-BR-…" and "zh-Hans-…" both need prefix matching, not equality.
            if preferred.hasPrefix(candidate.rawValue) { return candidate.rawValue }
        }
        // Bare "pt" / "zh" map to the variants actually shipped.
        if preferred.hasPrefix("pt") { return AppLanguage.ptBR.rawValue }
        if preferred.hasPrefix("zh") {
            return preferred.contains("Hant") || preferred.contains("TW") || preferred.contains("HK")
                ? AppLanguage.zhHant.rawValue : AppLanguage.zhHans.rawValue
        }
        return "en"
    }
}

/// Runtime string lookup.
///
/// SwiftUI's own localization resolves `LocalizedStringKey` against a bundle chosen by the
/// system, which means switching language needs a relaunch and never reaches the AppKit
/// windows (the editor is `NSHostingView` in an `NSWindow`, and panels like the webcam
/// preview are pure AppKit). Owning the lookup makes switching instant and uniform, and it
/// lets a missing translation fall back to the English key rather than showing a raw
/// identifier — an untranslated string reads as English, never as `editor.export.title`.
@MainActor
final class Localization: ObservableObject {
    static let shared = Localization()
    private static let key = "reclip.language"

    @Published private(set) var table: [String: String] = [:]

    @Published var language: AppLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: Self.key)
            reload()
        }
    }

    private init() {
        language = AppLanguage(rawValue: UserDefaults.standard.string(forKey: Self.key) ?? "")
            ?? .system
        reload()
    }

    private func reload() {
        table = Self.loadTable(code: language.resolvedCode)
        // Views hold the string, not a key, so a change has to redraw everything.
        objectWillChange.send()
    }

    /// Reads `<code>.lproj/Localizable.strings` from the app bundle.
    static func loadTable(code: String) -> [String: String] {
        guard code != "en" else { return [:] }   // English *is* the key set
        guard let url = Bundle.main.url(forResource: "Localizable", withExtension: "strings",
                                        subdirectory: "\(code).lproj"),
              let dict = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
        return dict
    }

    /// The translation for `key`, or the key itself (English) when there isn't one.
    func string(_ key: String) -> String { table[key] ?? key }
}

/// Localized lookup. The key *is* the English copy, so an untranslated build reads
/// correctly and a missing entry degrades to English rather than to an identifier.
@MainActor
func L(_ key: String) -> String { Localization.shared.string(key) }

/// Interpolating form: `L("Saved %@", name)`. Placeholders keep their order across
/// languages via positional specifiers where a translator needs to reorder them.
@MainActor
func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: Localization.shared.string(key), arguments: args)
}

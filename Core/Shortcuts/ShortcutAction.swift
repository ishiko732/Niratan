import Foundation

enum ShortcutScope: String, Codable, CaseIterable, Hashable {
    case global
    case reader
    case dictionary
    case popup
    case sasayaki
    case video
    case manga
}

enum ShortcutCategory: String, Codable, CaseIterable, Hashable, Identifiable {
    case global
    case reader
    case dictionaryPopup
    case sasayaki
    case video
    case manga

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .global: "Global"
        case .reader: "Reader"
        case .dictionaryPopup: "Dictionary / Popup"
        case .sasayaki: "Sasayaki"
        case .video: "Video"
        case .manga: "Manga"
        }
    }
}

struct ShortcutAction: Identifiable, Hashable {
    private enum KeyboardBindingDefault: Hashable {
        case binding(KeyboardShortcutBinding)
        case userAssigned
    }

    let id: String
    let titleKey: String
    let category: ShortcutCategory
    let scopes: Set<ShortcutScope>
    private let keyboardBindingDefault: KeyboardBindingDefault

    var hasDefaultBinding: Bool {
        if case .binding = keyboardBindingDefault { true } else { false }
    }

    var defaultBinding: KeyboardShortcutBinding {
        guard case .binding(let binding) = keyboardBindingDefault else {
            preconditionFailure("Shortcut action \(id) has no default binding")
        }
        return binding
    }

    init(
        id: String,
        titleKey: String,
        category: ShortcutCategory,
        scopes: Set<ShortcutScope>,
        defaultBinding: KeyboardShortcutBinding
    ) {
        self.id = id
        self.titleKey = titleKey
        self.category = category
        self.scopes = scopes
        keyboardBindingDefault = .binding(defaultBinding)
    }

    init(
        id: String,
        titleKey: String,
        category: ShortcutCategory,
        scopes: Set<ShortcutScope>
    ) {
        self.id = id
        self.titleKey = titleKey
        self.category = category
        self.scopes = scopes
        keyboardBindingDefault = .userAssigned
    }
}

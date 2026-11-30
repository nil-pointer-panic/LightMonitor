import AppKit
import Combine

enum PanelAppearanceMode: String {
    case automatic, dark, light

    var next: Self {
        switch self {
        case .automatic: return .dark
        case .dark: return .light
        case .light: return .automatic
        }
    }

    var title: String {
        switch self {
        case .automatic: return "自动（跟随系统）"
        case .dark: return "深色"
        case .light: return "浅色"
        }
    }

    var symbol: String {
        switch self {
        case .automatic: return "circle.lefthalf.filled"
        case .dark: return "moon.fill"
        case .light: return "sun.max.fill"
        }
    }

    var nativeAppearance: NSAppearance? {
        switch self {
        case .automatic: return nil
        case .dark: return NSAppearance(named: .darkAqua)
        case .light: return NSAppearance(named: .aqua)
        }
    }
}

final class PanelAppearancePreference: ObservableObject {
    private static let key = "panelAppearanceMode"
    @Published private(set) var mode: PanelAppearanceMode
    private let apply: (NSAppearance?) -> Void

    init(apply: @escaping (NSAppearance?) -> Void) {
        self.apply = apply
        let saved = UserDefaults.standard.string(forKey: Self.key)
        mode = saved.flatMap(PanelAppearanceMode.init(rawValue:)) ?? .automatic
        apply(mode.nativeAppearance)
    }

    func cycle() {
        mode = mode.next
        UserDefaults.standard.set(mode.rawValue, forKey: Self.key)
        apply(mode.nativeAppearance)
    }
}

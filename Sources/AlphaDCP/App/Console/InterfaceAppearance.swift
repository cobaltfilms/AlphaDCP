import AppKit
import SwiftUI

/// Settings ▸ General ▸ Appearance: follow macOS, or keep AlphaDCP dark or
/// light whatever macOS does. The player and the reel timeline stay dark in
/// every case (the picture and the waveforms are judged on dark); the panes,
/// lists, inspectors, sheets and Settings follow this choice. The same
/// setting as AlphaSUB's, stored under AlphaDCP's own key.
enum InterfaceAppearance: String, CaseIterable, Identifiable {
    case system, dark, light

    static let key = "alphadcp.interfaceAppearance"

    var id: String { rawValue }

    /// The stored choice; macOS's when none is stored (as before the console
    /// look).
    static var stored: InterfaceAppearance {
        UserDefaults.standard.string(forKey: key).flatMap(InterfaceAppearance.init(rawValue:)) ?? .system
    }

    var title: String {
        switch self {
        case .system: return String(localized: "Follow System")
        case .dark:   return String(localized: "Dark")
        case .light:  return String(localized: "Light")
        }
    }

    /// Nil follows the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .dark:   return NSAppearance(named: .darkAqua)
        case .light:  return NSAppearance(named: .aqua)
        }
    }

    @MainActor
    func apply() {
        NSApp.appearance = nsAppearance
    }
}

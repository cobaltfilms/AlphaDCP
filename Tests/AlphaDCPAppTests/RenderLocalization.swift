import Foundation
import ObjectiveC
@testable import AlphaDCPApp

/// Off-screen renders in an interface language: the test runner's main
/// bundle has none of the app's strings, so its lookups are sent to the app
/// module's `<lang>.lproj` — the same compiled tables the app ships. For
/// renders only; `end()` puts the main bundle back.
enum RenderLocalization {
    private final class LocalizedMainBundle: Bundle, @unchecked Sendable {
        nonisolated(unsafe) static var table: Bundle?

        override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
            if let table = Self.table {
                let found = table.localizedString(forKey: key, value: "\u{0}", table: tableName)
                if found != "\u{0}" { return found }
            }
            return super.localizedString(forKey: key, value: value, table: tableName)
        }

        // What `String(localized:)` and SwiftUI's `Text` call, depending on
        // the path: all answered from the same table.
        @objc(localizedStringForKey:value:table:localization:)
        func viaLocalization(_ key: String, value: String?, table tableName: String?,
                             localization: String?) -> String {
            localizedString(forKey: key, value: value, table: tableName)
        }

        override func __localizedString(forKey key: String, value: String?, table tableName: String?,
                                        localizations: [String]) -> String {
            localizedString(forKey: key, value: value, table: tableName)
        }

        @objc(_localizedStringForKey:value:table:localizations:)
        func viaPrivateLocalizations(_ key: String, value: String?, table tableName: String?,
                                     localizations: [String]?) -> String {
            localizedString(forKey: key, value: value, table: tableName)
        }

        @objc(_localizedStringForKey:value:table:bundleLocalizations:localization:preventMarkdownParsing:)
        func viaPrivateBundle(_ key: String, value: String?, table tableName: String?,
                              bundleLocalizations: [String]?, localization: String?,
                              preventMarkdownParsing: Bool) -> String {
            localizedString(forKey: key, value: value, table: tableName)
        }
    }

    private nonisolated(unsafe) static var original: AnyClass?

    static func begin(_ language: String) {
        guard let path = Bundle.module.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return }
        LocalizedMainBundle.table = bundle
        if original == nil { original = object_getClass(Bundle.main) }
        object_setClass(Bundle.main, LocalizedMainBundle.self)
    }

    static func end() {
        if let original { object_setClass(Bundle.main, original) }
        LocalizedMainBundle.table = nil
    }
}

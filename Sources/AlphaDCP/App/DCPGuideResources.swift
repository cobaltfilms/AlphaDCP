import Foundation
import AlphaSubUI

/// Locates the bundled User Guide directory (`UserGuide/` containing
/// `index.html` and `guide.css`) at runtime.
///
/// `Bundle.module` fatalErrors on some tester Macs when the SPM resource bundle
/// can't be loaded (see the AlphaSubLanguage `ISDCFLanguageTable` resolver),
/// so we mirror its multi-strategy, never-crashing approach here — returning
/// `nil` instead of trapping when the guide is absent.
enum DCPGuideResources {

    /// Anchor for resolving the resource bundle relative to this module. When
    /// the executable is statically linked (SPM default) this is `Bundle.main`,
    /// so we also probe the SPM-generated resource bundle explicitly.
    private final class BundleToken {}

    // SPM names the resource bundle "<package>_<target>.bundle". This package
    // was AlphaSub until the three-repository split, and the old name
    // survived the rename: every packaged build from 1.0.x to 1.2.5 shipped
    // the whole guide in seven languages and showed "User Guide not
    // available", because nothing here looked in AlphaDCP_AlphaDCPApp.bundle.
    // `DCPGuideResourcesTests` now fails if the name and the build disagree.
    private static let bundleName = "AlphaDCP_AlphaDCPApp.bundle"
    private static let guideDirName = "UserGuide"
    private static let indexFile = "index.html"

    /// URL of the guide's index for `language`, or `nil` if none can be located.
    ///
    /// Translations live beside the English guide as `index.<lang>.html` rather
    /// than in per-language subdirectories, so every language shares one copy of
    /// `guide.css` and `img/` — the screenshots alone are several megabytes, and
    /// duplicating them per language would bloat the app for no benefit.
    ///
    /// Falls back to English when a language has no guide yet, so a partially
    /// translated release still opens something useful.
    ///
    /// The returned file sits inside `guideDirectoryURL`, so callers should
    /// grant WKWebView read access to that directory (for relative `img/…`).
    static func indexURL(language: String = InterfaceLanguage.resolvedLanguageCode) -> URL? {
        guard let dir = guideDirectoryURL() else { return nil }
        let fm = FileManager.default
        for name in ["index.\(language).html", indexFile] {
            let url = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Language codes that currently have a translated guide bundled.
    /// Used by the drift check in `scripts/check-guide-translations.py`.
    static func availableLanguages() -> [String] {
        guard let dir = guideDirectoryURL(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path)
        else { return ["en"] }
        let translated = names.compactMap { name -> String? in
            guard name.hasPrefix("index."), name.hasSuffix(".html"),
                  name != indexFile else { return nil }
            return String(name.dropFirst("index.".count).dropLast(".html".count))
        }
        return (["en"] + translated).sorted()
    }

    /// URL of the directory that contains `index.html` (and `img/`, `guide.css`).
    static func guideDirectoryURL() -> URL? {
        let fm = FileManager.default

        // Strategy 1: load the SPM resource bundle and ask it for the file,
        // then take its parent directory. Mirrors Bundle.module without the trap.
        let bundleDirs: [URL] = {
            var dirs: [URL] = []
            dirs.append(Bundle.main.bundleURL.appendingPathComponent(bundleName))
            if let resources = Bundle.main.resourceURL {
                dirs.append(resources.appendingPathComponent(bundleName))
            }
            let token = Bundle(for: BundleToken.self)
            dirs.append(token.bundleURL.appendingPathComponent(bundleName))
            if let tokenResources = token.resourceURL {
                dirs.append(tokenResources.appendingPathComponent(bundleName))
            }
            return dirs
        }()
        for dir in bundleDirs {
            if let bundle = Bundle(url: dir),
               let url = bundle.url(forResource: indexFile, withExtension: nil,
                                    subdirectory: guideDirName) {
                return url.deletingLastPathComponent()
            }
        }

        // Strategy 2: direct filesystem probe. `swift build` emits a shallow
        // bundle (resources at root); a packaged .app nests them under
        // Contents/Resources. Resources are also sometimes placed flat.
        let roots: [URL] = [
            Bundle.main.resourceURL,
            Bundle.main.bundleURL,
            Bundle(for: BundleToken.self).resourceURL,
            Bundle(for: BundleToken.self).bundleURL,
            Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent(),
        ].compactMap { $0 }
        let relativeDirs = [
            "\(bundleName)/\(guideDirName)",                     // shallow (swift build)
            "\(bundleName)/Contents/Resources/\(guideDirName)",  // nested (packaged .app)
            guideDirName,                                        // flat alongside binary
        ]
        for root in roots {
            for rel in relativeDirs {
                let dir = root.appendingPathComponent(rel)
                if fm.fileExists(atPath: dir.appendingPathComponent(indexFile).path) {
                    return dir
                }
            }
        }

        // Strategy 3: standard bundle lookup for the top-level case.
        for bundle in [Bundle(for: BundleToken.self), Bundle.main] {
            if let url = bundle.url(forResource: indexFile, withExtension: nil,
                                    subdirectory: guideDirName) {
                return url.deletingLastPathComponent()
            }
        }

        return nil
    }
}

import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubFormats
import AlphaDCPKit
@testable import AlphaDCPApp

// MARK: - Subtitle timing against real packages on this machine
//
// The subtitle path has been wrong twice in ways no synthetic fixture caught:
// once because nothing linked a parsed track to its composition, and once
// because reel-local tracks were treated as composition time and reel 2's
// subtitles played at the top of the film. Both were only visible against a
// real multi-reel DCP.
//
// So this walks whatever packages are on the machine and asserts the
// invariants that must hold for playback to be right. It SKIPS when there are
// none, so CI is unaffected — its value is that a developer with real material
// can run it and get an answer instead of squinting at the player.

final class RealPackageSubtitleTimingTests: XCTestCase {

    /// Where to look for material: `ALPHASUB_DCP_TEST_ROOTS` (colon-separated),
    /// which is how you point this at a mounted delivery volume without
    /// editing the test, or else `ALPHADCP_SAMPLES`. Nothing else is searched:
    /// with neither set, the test skips.
    private static var searchRoots: [String] {
        let env = ProcessInfo.processInfo.environment
        if let roots = env["ALPHASUB_DCP_TEST_ROOTS"], !roots.isEmpty {
            return roots.split(separator: ":").map {
                NSString(string: String($0)).expandingTildeInPath
            }
        }
        if let samples = env["ALPHADCP_SAMPLES"], !samples.isEmpty {
            return [NSString(string: samples).expandingTildeInPath]
        }
        return []
    }

    /// Every DCP root (a directory containing ASSETMAP) under the search paths,
    /// to a depth of two.
    ///
    /// It used to look only at a root's immediate children, and to stop at the
    /// first root that produced anything. Real deliveries are filed one level
    /// further down — `<Film>/DCP/<package>` — so the packages on this
    /// machine were invisible to it, and the multi-CPL ownership bug it was
    /// built to catch went out in a release with this test reporting green.
    private func packages() -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []

        func isPackage(_ dir: String) -> Bool {
            fm.fileExists(atPath: (dir as NSString).appendingPathComponent("ASSETMAP"))
                || fm.fileExists(atPath: (dir as NSString).appendingPathComponent("ASSETMAP.xml"))
        }

        for root in Self.searchRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for entry in entries {
                let dir = (root as NSString).appendingPathComponent(entry)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
                if isPackage(dir) {
                    found.append(URL(fileURLWithPath: dir))
                    continue
                }
                // One level deeper, for deliveries filed under a folder.
                guard let nested = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for child in nested {
                    let childDir = (dir as NSString).appendingPathComponent(child)
                    if isPackage(childDir) { found.append(URL(fileURLWithPath: childDir)) }
                }
            }
        }
        return found
    }

    /// Build the project exactly as `applyImported` does, so the test exercises
    /// the real binding decision rather than a reimplementation of it.
    @MainActor
    private func project(from result: DCPPackageReader.ImportResult) -> DCPProjectStore {
        let model = AlphaDCPModel()
        let compositions = result.compositions.isEmpty ? [result.composition] : result.compositions

        var sources: [DCPSubtitleSource] = []
        var tracks: [UUID: Track] = [:]
        for track in result.tracks {
            sources.append(DCPSubtitleSource(
                id: track.id,
                name: track.name,
                language: track.language.rawValue,
                origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: track.id)),
                binding: model.importedBinding(for: track, in: compositions),
                style: DCPSubtitleStyle.extract(from: track),
                cachedCueCount: track.subtitles.count,
                sourceFormat: track.formatOrigin,
                compositionID: model.compositionOwning(track, in: compositions)))
            tracks[track.id] = track
        }
        return DCPProjectStore(
            project: DCPProject(title: "t", compositions: compositions, subtitleSources: sources),
            tracks: tracks)
    }

    @MainActor
    func testEverySubtitledCompositionProducesLayers() throws {
        // The reader parses subtitle XML through FormatRegistry, which is empty
        // until the app registers it. Without this the tracks come back empty
        // and the test passes by finding nothing to check.
        registerAllFormats()

        let found = packages()
        print("[subtitle-timing] packages found: \(found.count)")
        for p in found { print("[subtitle-timing]   \(p.lastPathComponent)") }
        try XCTSkipIf(found.isEmpty, "no DCP packages on this machine to test against")

        var checkedSomethingSubtitled = false

        for package in found {
            let result: DCPPackageReader.ImportResult
            do { result = try DCPPackageReader.read(packageURL: package) }
            catch { continue }   // encrypted or unreadable: not this test's subject
            print("[subtitle-timing] \(package.lastPathComponent): "
                  + "\(result.compositions.count) CPL(s), \(result.tracks.count) track(s)")
            guard !result.tracks.isEmpty else { continue }
            checkedSomethingSubtitled = true

            let store = project(from: result)
            let name = package.lastPathComponent

            for composition in store.project.compositions {
                let hasSubtitleAsset = composition.reels.contains { $0.subtitle != nil }
                guard hasSubtitleAsset else { continue }

                let layers = SubtitleTimebase.layers(for: composition, store: store)
                print("[subtitle-timing]   “\(composition.title)” reels=\(composition.reels.count) "
                      + "layers=\(layers.count) offsets=\(layers.map { Int($0.timeOffset) })")
                XCTAssertFalse(
                    layers.isEmpty,
                    "\(name): “\(composition.title)” has subtitle assets on its reels but "
                        + "produced no layers — nothing will draw on the picture.")

                // Every cue must land inside the composition, and a reel-local
                // source must be shifted by its reel's start. A layer whose
                // cues run past the end is the signature of a missing offset.
                let rate = max(composition.editRate, 1)
                let total = Double(composition.reels.reduce(0) { $0 + $1.durationEditUnits }) / rate

                for layer in layers {
                    guard let last = layer.cues.map({ $0.endTime.seconds }).max() else { continue }
                    let end = last + layer.timeOffset
                    XCTAssertLessThanOrEqual(
                        end, total + 1.0,
                        "\(name): “\(composition.title)” has a subtitle ending at "
                            + "\(String(format: "%.1f", end))s in a \(String(format: "%.1f", total))s "
                            + "composition — the reel offset is wrong.")
                }
            }
        }

        try XCTSkipIf(!checkedSomethingSubtitled,
                      "packages found, but none carry subtitles")
    }
}

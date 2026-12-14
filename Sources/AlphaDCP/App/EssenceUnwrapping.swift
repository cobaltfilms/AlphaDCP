import Foundation
import AppKit
import AlphaSubCore
import AlphaSubDCPRead

// Unwrapping an MXF back into files.
//
// Not gated: AlphaDCP is the tool you buy to do this. (AlphaSUB gates its
// subtitle-only counterpart, because there the line is between reading a
// subtitle asset in order to edit it — ordinary subtitling, free — and
// producing essence as a deliverable.)

extension AlphaDCPModel {

    /// Unwraps an MXF asset beside the package, after asking where to put it.
    ///
    /// Runs off the main actor: a feature's picture reel is tens of gigabytes
    /// and hundreds of thousands of frames, and the app must stay usable while
    /// it lands.
    func unwrapEssence(ofAssetAt url: URL) {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose where to write the unwrapped essence of \(url.lastPathComponent).")
        panel.prompt = String(localized: "Unwrap Here")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let suggested = MXFEssenceUnwrapper.defaultDestination(for: url)
        panel.directoryURL = suggested.deletingLastPathComponent()
        panel.nameFieldStringValue = suggested.lastPathComponent

        panel.begin { [weak self] response in
            guard response == .OK, let chosen = panel.url, let self else { return }
            let destination = chosen.appendingPathComponent(suggested.lastPathComponent,
                                                            isDirectory: true)
            // A key only exists for an encrypted package that was opened with
            // one; passing nil for plaintext essence is correct, not a gap.
            let key = self.contentKey(forAssetAt: url)
            self.show(String(localized: "Unwrapping \(url.lastPathComponent)\u{2026}"), duration: 4)
            Task.detached(priority: .userInitiated) {
                do {
                    let written = try MXFEssenceUnwrapper.unwrap(mxf: url, into: destination,
                                                                 contentKey: key)
                    await MainActor.run {
                        self.show(String(localized: "Unwrapped \(written.count) file(s) to \(destination.lastPathComponent)."),
                                  duration: 8)
                        NSWorkspace.shared.activateFileViewerSelecting(Array(written.prefix(1)))
                    }
                } catch {
                    await MainActor.run {
                        self.show(error.localizedDescription, duration: 10)
                    }
                }
            }
        }
    }

    /// The content key for an asset of the open package, when it has one.
    ///
    /// Matched by file path through the composition's reels: the keys are held
    /// by key ID, and an asset on disk knows its path, not its KeyId.
    private func contentKey(forAssetAt url: URL) -> Data? {
        guard !contentKeys.isEmpty, let project = store?.project else { return nil }
        for composition in project.compositions {
            for reel in composition.reels {
                for ref in [reel.picture, reel.sound, reel.subtitle] {
                    guard let ref, let path = ref.filePath,
                          URL(fileURLWithPath: path).standardized == url.standardized,
                          let keyID = ref.keyID else { continue }
                    return contentKeys[keyID]
                }
            }
        }
        return nil
    }
}

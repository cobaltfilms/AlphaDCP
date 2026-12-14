// MARK: - Titlebar app name

import SwiftUI
import AppKit

/// Installs a leading titlebar accessory that draws the app name. The
/// system-drawn window title, freed of the app name, carries the open
/// project's name and its "Edited" state instead.
/// Drop the (zero-size) representable into the window's view tree.
struct TitlebarBadgeInstaller: NSViewRepresentable {
    /// The centred title: the open project's name, with "— Edited" while it
    /// has unsaved changes. Empty when nothing is open, which leaves the
    /// titlebar reading just the app name.
    var title: String = ""
    /// Unsaved changes: also drawn as the dot in the close button, the place
    /// macOS puts it for every document window.
    var isEdited: Bool = false

    func makeNSView(context: Context) -> NSView {
        let probe = NSView(frame: .zero)
        DispatchQueue.main.async { MainActor.assumeIsolated { Self.install(from: probe, attempt: 0) } }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Self.desiredTitle = title
        Self.desiredEdited = isEdited
        if let window = nsView.window { Self.apply(to: window) }
    }

    private static let accessoryID = NSUserInterfaceItemIdentifier("alphadcp.titlebar.badge")

    /// What the centred title should read. The accessory draws the app name
    /// itself, so the centre is free for the thing that
    /// actually changes: which project is open, and whether it is saved. For
    /// as long as this was blanked the window never said either — the name
    /// `.navigationTitle` computed was overwritten on every window update.
    /// SwiftUI resets `window.title` on every reconfigure, so the value is
    /// held here and re-applied from the window's own update notification.
    @MainActor private static var desiredTitle = ""
    @MainActor private static var desiredEdited = false

    @MainActor static func apply(to window: NSWindow) {
        if window.title != desiredTitle { window.title = desiredTitle }
        if window.isDocumentEdited != desiredEdited { window.isDocumentEdited = desiredEdited }
    }

    @MainActor private static func install(from probe: NSView, attempt: Int) {
        guard let window = probe.window else {
            if attempt < 30 {   // the window may not be attached on the first ticks
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    MainActor.assumeIsolated { install(from: probe, attempt: attempt + 1) }
                }
            }
            return
        }
        // Install exactly once per window.
        if window.titlebarAccessoryViewControllers.contains(where: {
            $0.view.identifier == accessoryID
        }) { return }

        // We render the app name ourselves in the leading accessory. We must NOT
        // hide the system title, because the centred title is what right-anchors
        // the trailing `.toolbar` group — hiding it collapses the buttons to the
        // left. So the title stays VISIBLE and carries the open project's name
        // (the same arrangement as AlphaSUB's title bar): the centre keeps
        // reserving space and draws the one thing the title bar was not saying,
        // instead of a second copy of the app name. With no project open it is
        // blank. SwiftUI resets window.title on every reconfigure, so re-apply
        // it on each window update (guarded, so it's a cheap no-op except right
        // after SwiftUI flips it back). The SwiftUI `Window(...)` value still
        // names the app in menus.
        window.titleVisibility = .visible
        apply(to: window)
        NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: window, queue: .main
        ) { note in
            guard let w = note.object as? NSWindow else { return }
            MainActor.assumeIsolated { apply(to: w) }
        }

        let host = NSHostingView(rootView: TitlebarAppName())
        host.identifier = accessoryID
        // FIXED generous width. Measuring `fittingSize` at install races
        // SwiftUI's layout (under Xcode's timing it came back short → clipped
        // "Al" as "phaSub", or zero → the name vanished). A fixed frame sized
        // to the titlebar height, with the content vertically centred and
        // leading-aligned, is race-free. Trailing slack is invisible.
        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        host.frame = NSRect(x: 0, y: 0, width: 240, height: max(titlebarHeight, 28))

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = host
        accessory.layoutAttribute = .leading   // right after the traffic lights
        window.addTitlebarAccessoryViewController(accessory)
    }
}

/// "AlphaDCP" — the app name, leading in the title bar.
private struct TitlebarAppName: View {

    /// Read from the bundle rather than hardcoded: this file is a port of
    /// AlphaSub's, and a literal there would have put the wrong app's name in
    /// AlphaDCP's title bar.
    private var productName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "AlphaDCP"
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(productName)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 0)
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        // Fill the accessory's fixed frame so the name sits vertically
        // centred in the titlebar (and left-aligned via the trailing Spacer).
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

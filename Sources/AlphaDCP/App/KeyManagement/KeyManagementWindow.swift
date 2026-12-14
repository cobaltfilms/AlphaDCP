import SwiftUI
import AlphaDCPKit

// MARK: - Key Management
//
// Its own window, not a sheet: issuing keys for a cinema is a batch job
// against a folder of certificates, done alongside the package rather than on
// top of it — and the address book, the DKDMs and the history are consulted
// while doing it.

struct KeyManagementWindow: View {
    @ObservedObject var model: AlphaDCPModel
    @StateObject private var keys = KeyManagementModel()

    var body: some View {
        TabView(selection: $keys.tab) {
            KeyIssueView(model: model, keys: keys)
                .tabItem { Text("Issue") }
                .tag(KeyManagementModel.Tab.issue)
            KeySitesView(keys: keys)
                .tabItem { Text("Cinemas") }
                .tag(KeyManagementModel.Tab.sites)
            KeyLibraryView(keys: keys)
                .tabItem { Text("Keys and DKDMs") }
                .tag(KeyManagementModel.Tab.keys)
            KeyHistoryView(keys: keys)
                .tabItem { Text("History") }
                .tag(KeyManagementModel.Tab.history)
        }
        .padding(.top, 6)
        .frame(minWidth: 860, minHeight: 640)
        // While the window is open, what other stations change shows up here
        // within a few seconds; closed, only local edits and app activation
        // trigger a pass.
        .onAppear {
            keys.sync.start()
            keys.sync.windowDidAppear()
        }
        .onDisappear { keys.sync.windowDidDisappear() }
    }
}

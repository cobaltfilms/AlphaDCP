import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubUI
import AlphaDCPKit

// MARK: - Issuing KDMs and DKDMs
//
// This was the whole KDM Generator, laid out the way easyDCP's KDM Generator+
// lays it out, because that is the tool every lab in this business already
// knows: one key source at the top, a list of recipients below it, a validity
// window, an output folder, and a log that says what was written and what was
// skipped. A cinema does not send a certificate — it sends a CERTS folder with
// a directory per screen — and a projectionist files KDMs by screen.
//
// It is now the issue page of Key Management, and it starts from the address
// book instead of from nothing: tick the screens, and each cinema's address
// and language come with them. A pile of certificate files and folders still
// works exactly as before, for the cinema that is not in the book yet.
//
// The same page issues DKDMs. A DKDM is a KDM addressed to a facility rather
// than a projector — a lab or distributor that issues the cinema KDMs itself —
// so the only differences are who it is for, how long it runs, and what it is
// called. Issuing one to this installation is the archive copy: the keys of a
// finished film, sealed to our own certificate, which File ▸ Import KDM… opens
// again years later.

struct KeyIssueView: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var keys: KeyManagementModel
    @ObservedObject var store: KeyLibraryStore

    /// `initialFilter` and `initialSelection` open the page as an operator
    /// would have left it — for the render test, which cannot type.
    init(model: AlphaDCPModel, keys: KeyManagementModel,
         initialFilter: KeyRecipientFilter = KeyRecipientFilter(),
         initialSelection: Set<UUID> = []) {
        self.model = model
        self.keys = keys
        self.store = keys.store
        _recipientFilter = State(initialValue: initialFilter)
        _selectedDevices = State(initialValue: initialSelection)
    }

    @State private var kind: IssuedKeyRecord.Kind = .kdm
    @State private var requestAwaitingKind: KeyManagementModel.IssueRequest?

    // Key source.
    @State private var sourceRef: KeyManagementModel.KeySourceRef?
    @State private var source: KeyManagementModel.LoadedSource?
    @State private var digestItems: [KeyManagementModel.KeySourceItem] = []
    @State private var digestRefresh: Task<Void, Never>?
    @State private var dkdmItems: [KeyManagementModel.KeySourceItem] = []

    // Recipients: the address book, plus anything not in it yet.
    @State private var selectedDevices: Set<UUID> = []
    /// What the address-book list is narrowed by. It hides rows, never
    /// unticks them: `selectedDevices` is what receives a key.
    @State private var recipientFilter = KeyRecipientFilter()
    @State private var includeThisInstallation = false
    @State private var certificateSources: [URL] = []
    @State private var recursive = true
    @State private var resolution = DCPKDMTargets.Resolution()

    // Validity.
    @State private var notBefore = Date()
    /// The zone the two validity dates are typed and read in. Not persisted:
    /// a zone remembered from last week's booking and not noticed today would
    /// move a window by hours without a word.
    @State private var timeZoneID = TimeZone.current.identifier
    @State private var notAfter = Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()
    @State private var annotation = ""

    @State private var outputFolder: URL?
    @State private var log: [LogLine] = []
    @State private var working = false

    // Delivery — what gets sent once the files exist.
    @State private var deliveries: [Delivery] = []
    @AppStorage("kdmDeliverySenderName") private var senderName = ""
    @AppStorage("kdmLastOutputFolder") private var lastOutputFolderPath = ""
    @State private var showOtherCertificates = false

    private struct LogLine: Identifiable {
        let id = UUID()
        let text: String
        let kind: Kind
        enum Kind { case plain, good, warn, bad }
    }

    /// One email: a cinema's screens, or one folder of a CERTS delivery.
    struct Delivery: Identifiable {
        let id = UUID()
        var label: String
        var kdms: [URL]
        var email: String
        var language: KDMDelivery.Language
        var recordIDs: [UUID]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            modeBar
            Form {
                keySourceSection
                recipientsSection
                validitySection
                outputSection
                deliverySection
            }
            .formStyle(.grouped)

            // The log takes room only once there is something in it: an
            // empty black panel under the form read as a broken window.
            if !log.isEmpty {
                Divider()
                logView
            }
            Divider()
            footer
        }
        .onAppear {
            refreshSources()
            restoreOutputFolder()
            showOtherCertificates = recipientSites.isEmpty
            seedFromOpenProject()
            applyPendingRequest()
        }
        .onChange(of: keys.pendingRequest) { _, _ in applyPendingRequest() }
        .onChange(of: store.library.receivedDKDMs) { _, _ in refreshSources() }
        // Which DKDMs open here, and which digests they stand in for, both
        // follow the signer: one imported or regenerated in the signer sheet
        // changes the list while this page is showing.
        .onReceive(NotificationCenter.default.publisher(for: .dcpSignerDidChange)) { _ in
            refreshSources()
        }
    }

    // MARK: Mode

    /// KDM or DKDM, above the form: it decides what every section below
    /// lists, so it is not one more row among them. No label — the tab is
    /// already called Issue.
    private var modeBar: some View {
        HStack {
            Spacer()
            Picker("", selection: $kind) {
                Text("KDM — for cinemas").tag(IssuedKeyRecord.Kind.kdm)
                Text("DKDM — for labs and distributors").tag(IssuedKeyRecord.Kind.dkdm)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 520)
            .help(String(localized: "A KDM unlocks the film on one projector for a run. A DKDM carries the same keys to a facility — a lab or distributor — that issues the cinema KDMs itself, usually for months or years."))
            .onChange(of: kind) { _, newKind in
                // A request that switched the kind fills in what it carries
                // here, after the switch — not before it, where this reset
                // would wipe it again.
                if let request = requestAwaitingKind {
                    requestAwaitingKind = nil
                    apply(request)
                    return
                }
                selectedDevices = []
                // Folders belong to one category, and a word typed for a
                // cinema finds no lab.
                recipientFilter = KeyRecipientFilter()
                let days = newKind == .dkdm ? 365 : 7
                notAfter = Calendar.current.date(byAdding: .day, value: days, to: notBefore) ?? notAfter
                fitToSource()
                showOtherCertificates = recipientSites.isEmpty
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 2)
    }

    // MARK: Key source

    private var keySourceSection: some View {
        Section {
            LabeledContent {
                HStack(spacing: 8) {
                    Picker("", selection: $sourceRef) {
                        Text("None chosen").tag(KeyManagementModel.KeySourceRef?.none)
                        if !dkdmItems.isEmpty {
                            Section(String(localized: "Received DKDMs")) {
                                ForEach(dkdmItems) { item in
                                    Text(verbatim: "\(item.title) — \(item.detail)")
                                        .tag(KeyManagementModel.KeySourceRef?.some(item.ref))
                                }
                            }
                        }
                        if !digestItems.isEmpty {
                            Section(String(localized: "Keys on this Mac")) {
                                ForEach(digestItems) { item in
                                    Text(verbatim: item.title)
                                        .tag(KeyManagementModel.KeySourceRef?.some(item.ref))
                                }
                            }
                        }
                        if case .digest(let url)? = sourceRef,
                           !digestItems.contains(where: { $0.ref == .digest(url) }) {
                            Text(verbatim: url.lastPathComponent)
                                .tag(KeyManagementModel.KeySourceRef?.some(.digest(url)))
                        }
                    }
                    .labelsHidden()
                    Button(String(localized: "Choose…")) { chooseKeySource() }
                }
            } label: {
                FieldLabel(String(localized: "Key source"),
                           help: String(localized: "The key file written beside an encrypted package — a .dcpdig or .keys.json — the package folder itself, or a DKDM addressed to this installation. Every key it holds is used; there is nothing to pick, because a KDM has to carry all of a composition's keys to unlock it."))
            }
            .onChange(of: sourceRef) { _, ref in loadSource(ref) }

            if let source {
                let cplText = "\(Set(source.bundle.keys.map(\.cplID)).count)"
                let keyText = "\(source.bundle.keys.count)"
                Text("\(source.bundle.contentTitle)\n\(cplText) composition(s) · \(keyText) key(s)")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let window = source.window {
                    let windowText = KeyManagementModel.windowText(window.lowerBound, window.upperBound)
                    Text("From a DKDM: every key issued must fit inside \(windowText).")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else {
                Text("Choose the .dcpdig written beside the encrypted package, the package folder, or a received DKDM.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            StepHeader(number: 1, title: String(localized: "Encrypted DCP"))
        }
    }

    // MARK: Recipients

    private var recipientKind: KeySite.Kind { kind == .kdm ? .cinema : .facility }

    /// Every site that can receive a key, filter or no filter: this is what
    /// issuing walks, so a ticked screen the filter hides still gets its key.
    private var recipientSites: [KeySite] {
        store.library.recipientSites(kind: recipientKind)
    }

    /// The filter as it applies now: a folder deleted (here or on another
    /// station) since it was chosen narrows nothing.
    private var activeFilter: KeyRecipientFilter {
        var filter = recipientFilter
        if let id = filter.folderID, store.library.folder(id: id)?.kind != recipientKind {
            filter.folderID = nil
        }
        return filter
    }

    /// The sites and devices the list shows.
    private var shownRecipients: [KeyRecipientGroup] {
        store.library.recipients(kind: recipientKind, filter: activeFilter, selected: selectedDevices)
    }

    private var recipientsSection: some View {
        Section {
            addressBookList
            if kind == .dkdm {
                Toggle(isOn: $includeThisInstallation) {
                    FieldLabel(String(localized: "Also issue one to this installation (archive copy)"),
                               help: String(localized: "A DKDM addressed to AlphaDCP's own signer certificate. Kept with the film's archive, it is the keys in a form that File ▸ Import KDM… opens again, long after the key file beside the package is gone."))
                }
            }
            DisclosureGroup(String(localized: "Other certificates — files or folders"),
                            isExpanded: $showOtherCertificates) {
                HStack(alignment: .top, spacing: 10) {
                    sourceList
                    VStack(spacing: 6) {
                        Button(String(localized: "Add File…")) { addCertificates(directories: false) }
                        Button(String(localized: "Add Folder…")) { addCertificates(directories: true) }
                        Button(String(localized: "Remove All")) {
                            certificateSources.removeAll(); refreshTargets()
                        }
                        .disabled(certificateSources.isEmpty)
                        Toggle(String(localized: "Recursive"), isOn: $recursive)
                            .onChange(of: recursive) { _, _ in refreshTargets() }
                            .help(String(localized: "Look inside every subfolder. A cinema's CERTS delivery is one folder per screen, so this is normally on."))
                    }
                    .frame(width: 150)
                }
                resolutionSummary
            }
        } header: {
            StepHeader(number: 2, title: kind == .kdm ? String(localized: "Screens")
                                                      : String(localized: "Facilities"))
        }
    }

    @ViewBuilder
    private var addressBookList: some View {
        if recipientSites.isEmpty {
            HStack(alignment: .firstTextBaseline) {
                Text(kind == .kdm
                     ? String(localized: "No cinemas in the address book yet. Add them in the Cinemas tab, or use the certificates below.")
                     : String(localized: "No facilities in the address book yet. Add a lab or distributor in the Cinemas tab, with its certificate."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(String(localized: "Open Cinemas Tab")) { keys.tab = .sites }
            }
        } else {
            let shown = shownRecipients
            recipientFilterBar
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if shown.isEmpty {
                        Text(recipientFilter.selectedOnly && activeFilter.words.isEmpty && activeFilter.folderID == nil
                             ? String(localized: "Nothing is ticked yet.")
                             : (kind == .kdm ? String(localized: "No screen matches the filter.")
                                             : String(localized: "No facility matches the filter.")))
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(6)
                    }
                    ForEach(shown) { group in
                        siteBlock(group)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 220)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            recipientSelectionBar(shown)
        }
    }

    /// Search field, folder menu, "ticked only" — above the list they narrow.
    private var recipientFilterBar: some View {
        let folders = store.library.recipientFolders(kind: recipientKind)
        return HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                // A prompt, not a title: inside a Form a titled field is laid
                // out as a row, title on the left and the text at the far right.
                TextField("", text: $recipientFilter.query,
                          prompt: Text(kind == .kdm
                                       ? String(localized: "Filter by cinema, town, screen or serial")
                                       : String(localized: "Filter by facility, town or certificate")))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                if !recipientFilter.query.isEmpty {
                    Button { recipientFilter.query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help(String(localized: "Clear the filter"))
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
            .help(String(localized: "Several words narrow further, in any order: a cinema or its town, the folder it is filed in, a screen, or the make and serial on a certificate. Accents and capitals do not matter."))

            if !folders.isEmpty {
                Picker("", selection: $recipientFilter.folderID) {
                    Text("All folders").tag(UUID?.none)
                    Divider()
                    ForEach(folders, id: \.folder.id) { entry in
                        Text(verbatim: entry.path.joined(separator: " ▸ ")).tag(UUID?.some(entry.folder.id))
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help(String(localized: "Only what is filed in this folder of the Cinemas tab, or in a folder inside it."))
            }

            Toggle(String(localized: "Ticked only"), isOn: $recipientFilter.selectedOnly)
                .toggleStyle(.checkbox)
                .fixedSize()
                .help(String(localized: "Show only the recipients already ticked — to read the list over before issuing."))
        }
    }

    /// Under the list: tick or untick everything shown, and how much of the
    /// selection the filter is hiding.
    private func recipientSelectionBar(_ shown: [KeyRecipientGroup]) -> some View {
        let shownIDs = Set(shown.flatMap(\.devices).map(\.id))
        let allIDs = Set(recipientSites.flatMap(\.devices).map(\.id))
        let ticked = selectedDevices.intersection(allIDs)
        let hidden = ticked.subtracting(shownIDs).count
        let shownText = "\(shownIDs.count)", totalText = "\(allIDs.count)"
        let tickedText = "\(ticked.count)", hiddenText = "\(hidden)"
        return HStack(spacing: 10) {
            Button(String(localized: "Tick All Shown")) { selectedDevices.formUnion(shownIDs) }
                .disabled(shownIDs.isSubset(of: selectedDevices))
            Button(String(localized: "Untick All Shown")) { selectedDevices.subtract(shownIDs) }
                .disabled(shownIDs.isDisjoint(with: selectedDevices))
            Spacer()
            Group {
                if activeFilter.isActive {
                    Text("\(shownText) of \(totalText) shown")
                }
                if hidden > 0 {
                    // Said in orange: these receive a key without being on screen.
                    Text("\(tickedText) ticked, \(hiddenText) not shown")
                        .foregroundStyle(.orange)
                } else {
                    Text("\(tickedText) ticked")
                }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .controlSize(.small)
    }

    private func siteBlock(_ group: KeyRecipientGroup) -> some View {
        let site = group.site
        // The box ticks what is shown: with the filter on "screen 3", ticking
        // a cinema ticks its screen 3, not the screens out of sight.
        let ids = Set(group.devices.map(\.id))
        let all = ids.isSubset(of: selectedDevices)
        return VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: Binding(
                get: { all },
                set: { on in
                    if on { selectedDevices.formUnion(ids) } else { selectedDevices.subtract(ids) }
                })) {
                HStack(spacing: 6) {
                    Text(verbatim: site.name).font(.callout.weight(.medium))
                    if !site.city.isEmpty {
                        Text(verbatim: site.city).font(.caption).foregroundStyle(.secondary)
                    }
                    if activeFilter.isActive, !group.path.isEmpty {
                        Text(verbatim: group.path.joined(separator: " ▸ "))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    if site.email.isEmpty {
                        Text("no email address").font(.caption2).foregroundStyle(.orange)
                    }
                    if group.devices.count < site.devices.count {
                        let shownText = "\(group.devices.count)", allText = "\(site.devices.count)"
                        Text(kind == .kdm ? String(localized: "\(shownText) of \(allText) screens")
                                          : String(localized: "\(shownText) of \(allText) certificates"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(group.devices) { device in
                deviceRow(device)
                    .padding(.leading, 22)
            }
        }
    }

    private func deviceRow(_ device: KeyDevice) -> some View {
        let findings = KeyIssueCheck.recipient(device.certificate,
                                               notBefore: notBefore, notAfter: notAfter)
        let (expiry, colour) = KeyManagementModel.expiryText(device.certificate)
        return VStack(alignment: .leading, spacing: 1) {
            Toggle(isOn: Binding(
                get: { selectedDevices.contains(device.id) },
                set: { on in
                    if on { selectedDevices.insert(device.id) } else { selectedDevices.remove(device.id) }
                })) {
                HStack(spacing: 6) {
                    Text(verbatim: device.name).font(.callout)
                    Text(verbatim: device.certificate.commonName)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(verbatim: expiry).font(.caption.monospacedDigit()).foregroundStyle(colour)
                }
            }
            if selectedDevices.contains(device.id) {
                ForEach(Array(findings.enumerated()), id: \.offset) { _, finding in
                    Text(verbatim: KeyManagementModel.describe(finding))
                        .font(.caption2)
                        .foregroundStyle(finding.severity == .blocking ? Color.red : Color.orange)
                        .padding(.leading, 22)
                }
            }
        }
    }

    private var sourceList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if certificateSources.isEmpty {
                    Text("Add the cinema's certificate files, or the folder they came in.")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(6)
                } else {
                    ForEach(certificateSources, id: \.self) { url in
                        HStack {
                            Image(systemName: KeyManagementModel.isDirectory(url) ? "folder" : "doc.text")
                                .foregroundStyle(.secondary)
                            Text(url.path).font(.caption).lineLimit(1).truncationMode(.head)
                            Spacer()
                            Button {
                                certificateSources.removeAll { $0 == url }
                                refreshTargets()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .help(String(localized: "Remove this source"))
                        }
                        .padding(.horizontal, 6).padding(.vertical, 2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 90)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var resolutionSummary: some View {
        if !certificateSources.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                // Every omission, with its reason. Silence here is what makes a
                // missing screen a phone call three days later.
                ForEach(Array(resolution.skipped.enumerated()), id: \.offset) { _, skip in
                    Text("· \(skip.file.lastPathComponent) — \(skip.reason)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var recipientTotal: Int {
        let fromBook = recipientSites.flatMap(\.devices).filter { selectedDevices.contains($0.id) }.count
        return fromBook + resolution.targets.count
            + (kind == .dkdm && includeThisInstallation ? 1 : 0)
    }

    private var readyText: String {
        let countText = "\(recipientTotal)"
        return recipientTotal == 1
            ? String(localized: "1 recipient will receive a key set.")
            : String(localized: "\(countText) recipients will receive a key set.")
    }

    // MARK: Validity

    private var validitySection: some View {
        Section {
            Picker(selection: $timeZoneID) {
                Text("This Mac — \(Self.zoneLabel(TimeZone.current.identifier, at: notBefore))")
                    .tag(TimeZone.current.identifier)
                if TimeZone.current.identifier != "UTC" {
                    Text(verbatim: Self.zoneLabel("UTC", at: notBefore)).tag("UTC")
                }
                Divider()
                ForEach(Self.otherZoneIDs, id: \.self) { id in
                    Text(verbatim: Self.zoneLabel(id, at: notBefore)).tag(id)
                }
            } label: {
                FieldLabel(String(localized: "Time zone"),
                           help: String(localized: "The zone the two dates below are entered in — normally the cinema's. A booking that starts at midnight in Montréal is typed as midnight with Montréal chosen here, instead of being worked out in this Mac's time. The KDM itself always states the instants in UTC, as servers expect."))
            }
            // Choosing a zone says where the times ALREADY typed are meant:
            // 00:00 stays 00:00, in the new zone, and the instant moves. It was
            // the other way round — the instant stayed and the typed time
            // jumped — so typing the window and then picking the cinema's zone
            // issued a KDM for the wrong hours.
            .onChange(of: timeZoneID) { old, new in
                guard let from = TimeZone(identifier: old), let to = TimeZone(identifier: new) else { return }
                notBefore = Self.sameWallClock(notBefore, from: from, to: to)
                notAfter = Self.sameWallClock(notAfter, from: from, to: to)
            }
            DatePicker(selection: $notBefore) {
                FieldLabel(String(localized: "Valid from"),
                           help: String(localized: "When the keys start working, in the time zone chosen above. A booth in another zone sees the same instant."))
            }
            .environment(\.timeZone, validityZone)
            .environment(\.calendar, validityCalendar)
            DatePicker(selection: $notAfter) {
                FieldLabel(String(localized: "Valid to"),
                           help: String(localized: "When the keys stop working. Most distributors give a run plus a few days; a KDM cannot be extended, only reissued."))
            }
            .environment(\.timeZone, validityZone)
            .environment(\.calendar, validityCalendar)
            // What goes into the file, so the conversion is never taken on
            // trust — and so a window read back from a KDM can be compared.
            LabeledContent(String(localized: "Written to the KDM (UTC)")) {
                Text(verbatim: "\(DCPIssueDate.string(from: notBefore))  →  \(DCPIssueDate.string(from: notAfter))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            LabeledContent(String(localized: "Duration")) {
                HStack(spacing: 6) {
                    ForEach(durationPresets, id: \.label) { preset in
                        Button(preset.label) { setDuration(preset.components) }
                            .controlSize(.small)
                    }
                    Text(durationText)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(notAfter > notBefore ? Color.secondary : Color.red)
                        .frame(minWidth: 110, alignment: .trailing)
                }
            }
            ForEach(Array(windowFindings.enumerated()), id: \.offset) { _, finding in
                HStack {
                    Text(verbatim: KeyManagementModel.describe(finding))
                        .font(.caption).foregroundStyle(.red)
                    Spacer()
                    if source?.window != nil {
                        Button(String(localized: "Fit to the DKDM")) { fitToSource() }
                            .controlSize(.small)
                    }
                }
            }
            HelpTextField(String(localized: "Annotation (optional)"), text: $annotation,
                          prompt: String(localized: "e.g. Prisma — September run"),
                          help: String(localized: "Free text carried inside the KDM. Some servers show it in their ingest list, which makes a batch easier to identify."))
        } header: {
            StepHeader(number: 3, title: String(localized: "Validity"))
        }
    }

    // MARK: Time zone

    private var validityZone: TimeZone {
        TimeZone(identifier: timeZoneID) ?? .current
    }

    /// The calendar the dates are edited with: the user's own, moved to the
    /// chosen zone, so "one week later" lands on the same wall-clock time
    /// there even across a daylight-saving change.
    private var validityCalendar: Calendar {
        var calendar = Calendar.current
        calendar.timeZone = validityZone
        return calendar
    }

    /// The instant that reads, in `to`, as `date` reads in `from`.
    static func sameWallClock(_ date: Date, from: TimeZone, to: TimeZone) -> Date {
        var source = Calendar(identifier: .gregorian)
        source.timeZone = from
        var target = Calendar(identifier: .gregorian)
        target.timeZone = to
        let parts = source.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return target.date(from: parts) ?? date
    }

    /// Every zone the system knows except the two offered first.
    private static let otherZoneIDs: [String] = TimeZone.knownTimeZoneIdentifiers
        .filter { $0 != TimeZone.current.identifier && $0 != "UTC" && $0 != "GMT" }
        .sorted()

    /// "Europe/Brussels (UTC+01:00)" — the offset is the one in force on
    /// `date`, because a window in July and one in December differ by an hour.
    static func zoneLabel(_ identifier: String, at date: Date) -> String {
        guard let zone = TimeZone(identifier: identifier) else { return identifier }
        let seconds = zone.secondsFromGMT(for: date)
        let sign = seconds < 0 ? "−" : "+"
        let minutes = abs(seconds) / 60
        let offset = String(format: "%@%02d:%02d", sign, minutes / 60, minutes % 60)
        return "\(identifier.replacingOccurrences(of: "_", with: " ")) (UTC\(offset))"
    }

    private var windowFindings: [KeyIssueCheck.Finding] {
        KeyIssueCheck.window(notBefore: notBefore, notAfter: notAfter, sourceWindow: source?.window)
    }

    private var durationText: String {
        guard notAfter > notBefore else { return String(localized: "ends before it starts") }
        let seconds = Int(notAfter.timeIntervalSince(notBefore))
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3600
        let minutes = (seconds % 3600) / 60
        // Strings, so the catalog key is "%@ days %@" whatever the counts are.
        let dayText = "\(days)"
        let clock = String(format: "%02d:%02d", hours, minutes)
        return days == 1
            ? String(localized: "1 day \(clock)")
            : String(localized: "\(dayText) days \(clock)")
    }

    /// One click for the windows people actually issue: a run is days or
    /// weeks, a DKDM months or years.
    private var durationPresets: [(label: String, components: DateComponents)] {
        kind == .kdm
            ? [(String(localized: "1 day"), DateComponents(day: 1)),
               (String(localized: "1 week"), DateComponents(day: 7)),
               (String(localized: "2 weeks"), DateComponents(day: 14)),
               (String(localized: "1 month"), DateComponents(month: 1))]
            : [(String(localized: "3 months"), DateComponents(month: 3)),
               (String(localized: "1 year"), DateComponents(year: 1)),
               (String(localized: "5 years"), DateComponents(year: 5))]
    }

    private func setDuration(_ components: DateComponents) {
        notAfter = validityCalendar.date(byAdding: components, to: notBefore) ?? notAfter
        fitToSource()
    }

    /// Pulls the window inside a DKDM's, when the keys came from one.
    private func fitToSource() {
        guard let window = source?.window else { return }
        (notBefore, notAfter) = KeyIssueCheck.clamp(notBefore: notBefore, notAfter: notAfter, into: window)
    }

    // MARK: Output

    private var outputSection: some View {
        Section {
            LabeledContent {
                HStack(spacing: 8) {
                    Text(outputFolder?.path ?? String(localized: "None chosen"))
                        .font(.callout)
                        .foregroundStyle(outputFolder == nil ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.head)
                    Spacer()
                    Button(String(localized: "Choose…")) { chooseOutputFolder() }
                    if let outputFolder {
                        Button(String(localized: "Reveal")) {
                            NSWorkspace.shared.activateFileViewerSelecting([outputFolder])
                        }
                    }
                }
            } label: {
                FieldLabel(String(localized: "KDM output folder"),
                           help: String(localized: "Each screen gets its own subfolder, named as the cinema named it, holding one KDM per composition — the layout a projectionist already files by."))
            }
        } header: {
            StepHeader(number: 4, title: String(localized: "Output"))
        }
    }

    // MARK: Delivery
    //
    // One email per cinema, carrying that cinema's keys and nothing else. A KDM
    // is self-contained — it embeds the signer's whole certificate chain, and a
    // conformant server anchors no trust to it (SMPTE ST 430-1 §5.1; ISDCF
    // Doc 5 Annex A, rule 19 is N/A for the signing chain) — so there is no
    // certificate to install and no procedure to explain. What the booth needs
    // is the film, the screen, the window, and the files, in the
    // projectionist's language rather than the operator's.

    @ViewBuilder
    private var deliverySection: some View {
        Section {
            if deliveries.isEmpty {
                Text("Generate the KDMs first — the deliveries appear here, one per cinema.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HelpTextField(String(localized: "Sign off as"), text: $senderName,
                              prompt: String(localized: "e.g. Your name — Your facility"),
                              help: String(localized: "Put on the last line of the email. Remembered between runs."))
                ForEach($deliveries) { $delivery in
                    deliveryRow($delivery)
                }
            }
        } header: {
            Text("Delivery").font(.headline)
        }
    }

    private func deliveryRow(_ delivery: Binding<Delivery>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "envelope")
                    .foregroundStyle(.secondary)
                Text(verbatim: delivery.wrappedValue.label)
                    .font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                let count = delivery.wrappedValue.kdms.count
                Text(count == 1 ? String(localized: "1 KDM") : String(localized: "\(count) KDMs"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                TextField(String(localized: "To"), text: delivery.email,
                          prompt: Text(verbatim: "projection@cinema.example"))
                    .textFieldStyle(.roundedBorder)
                Picker("", selection: delivery.language) {
                    ForEach(KDMDelivery.Language.allCases) { language in
                        Text(verbatim: language.endonym).tag(language)
                    }
                }
                .labelsHidden()
                .frame(width: 120)
                .help(String(localized: "The language the covering email is written in. This is the projectionist's language, not the one AlphaDCP's own interface is set to."))
                Button(String(localized: "Compose Email…")) { compose(delivery.wrappedValue) }
                Button(String(localized: "Reveal")) {
                    NSWorkspace.shared.activateFileViewerSelecting(delivery.wrappedValue.kdms)
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Log + footer

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(log) { line in
                        Text(line.text)
                            .font(.caption.monospaced())
                            .foregroundStyle(colour(for: line.kind))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .padding(8)
            }
            .frame(height: 96)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
            .onChange(of: log.count) { _, _ in
                if let last = log.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private func colour(for kind: LogLine.Kind) -> Color {
        switch kind {
        case .plain: return .secondary
        case .good:  return .green
        case .warn:  return .orange
        case .bad:   return .red
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            // The reason the button is off, in words on screen — a greyed
            // button with its explanation in a tooltip is a dead end.
            Image(systemName: canGenerate ? "checkmark.circle.fill" : "info.circle")
                .foregroundStyle(canGenerate ? Color.green : Color.secondary)
            Text(verbatim: canGenerate ? readyText : blockingReason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            if working { ProgressView().controlSize(.small) }
            Button(kind == .kdm ? String(localized: "Generate KDMs") : String(localized: "Generate DKDMs")) {
                generate()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canGenerate)
            .help(canGenerate
                  ? String(localized: "Issue one KDM per projector, per composition.")
                  : blockingReason)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var canGenerate: Bool {
        !working && source != nil && recipientTotal > 0
            && outputFolder != nil && !KeyIssueCheck.isBlocking(windowFindings)
    }

    /// Why the button is off — in the tooltip, so it is answerable without
    /// guessing which of four fields is the empty one.
    private var blockingReason: String {
        if source == nil { return String(localized: "Choose the encrypted DCP's key file first.") }
        if recipientTotal == 0 { return String(localized: "Tick at least one recipient, or add a certificate.") }
        if outputFolder == nil { return String(localized: "Choose where the KDMs go.") }
        if let finding = windowFindings.first { return KeyManagementModel.describe(finding) }
        return ""
    }

    // MARK: Sources

    private func refreshSources() {
        digestItems = keys.storedDigests()
        dkdmItems = keys.dkdmSources()
        // The key files folder follows when it has been read: it can be a
        // cloud drive, and the page must not wait for it.
        digestRefresh?.cancel()
        digestRefresh = Task {
            let all = await keys.storedDigestsWithKeyFilesFolder()
            guard !Task.isCancelled else { return }
            digestItems = all
        }
    }

    private func loadSource(_ ref: KeyManagementModel.KeySourceRef?) {
        guard let ref else { source = nil; return }
        do {
            let loaded = try keys.load(ref)
            source = loaded
            let keyText = "\(loaded.bundle.keys.count)"
            append(String(localized: "Key source: \(loaded.name) — \(keyText) key(s)."), .plain)
            // A KeyId is public, so a key file can name a title's keys with
            // other values (security review 2026-12-02, M-1). KDMs carry the
            // values of the file chosen here; say so when the keystore
            // disagrees, before anything is issued with a wrong key.
            let disputed = loaded.bundle.conflictsWithKeystore().count
            if disputed > 0 {
                let disputedText = "\(disputed)"
                append(String(localized: "\(disputedText) key(s) in this source have a different value in another key file on this Mac. Check that this is the package's own key file before issuing: a KDM with a wrong key will not open the DCP."), .warn)
            }
            // A KDM chosen as a file has just been kept as a DKDM: select it
            // as one, so the picker shows what is actually in use.
            if case .digest = ref, loaded.window != nil,
               let dkdm = store.library.receivedDKDMs.first(where: { store.fileURL(for: $0).path == loaded.path }) {
                refreshSources()
                sourceRef = .dkdm(dkdm.id)
            }
            fitToSource()
        } catch {
            source = nil
            append(String(localized: "Could not read the key source: \(error.localizedDescription)"), .bad)
        }
    }

    /// Start from the package that is already open, when there is one — the
    /// common case is issuing keys for the DCP on screen.
    private func seedFromOpenProject() {
        guard sourceRef == nil, keys.pendingRequest == nil,
              let path = model.store?.project.sourcePackagePath else { return }
        let packageURL = URL(fileURLWithPath: path)
        let sibling = packageURL.deletingLastPathComponent()
            .appendingPathComponent(DCPKeyBundle.digestFilename(for: packageURL.lastPathComponent))
        if FileManager.default.fileExists(atPath: sibling.path) {
            sourceRef = .digest(sibling)
        }
    }

    private func applyPendingRequest() {
        guard let request = keys.pendingRequest else { return }
        keys.pendingRequest = nil
        if let notice = request.notice { append(notice, .bad) }
        if let ref = request.source {
            // A request built elsewhere may still name a DKDM this station
            // cannot open; it is refused here with the reason, not left to
            // fail as a decryption error.
            if let refusal = keys.refusal(for: ref) {
                append(refusal, .bad)
            } else {
                sourceRef = ref
            }
        }
        if request.kind != kind {
            requestAwaitingKind = request
            kind = request.kind
        } else {
            apply(request)
        }
    }

    private func apply(_ request: KeyManagementModel.IssueRequest) {
        selectedDevices = request.deviceIDs
        // What was asked for has to be in sight.
        recipientFilter = KeyRecipientFilter()
        if let duration = request.duration {
            notBefore = Date()
            notAfter = notBefore.addingTimeInterval(duration)
        } else {
            let days = request.kind == .dkdm ? 365 : 7
            notAfter = Calendar.current.date(byAdding: .day, value: days, to: notBefore) ?? notAfter
        }
        fitToSource()
    }

    private func chooseKeySource() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsOtherFileTypes = true
        panel.prompt = String(localized: "Use")
        panel.message = String(localized: "Choose the key file (.dcpdig / .keys.json), the encrypted DCP folder, or a DKDM")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sourceRef = .digest(url)
    }

    // MARK: Ad-hoc certificates

    private func addCertificates(directories: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = true
        panel.allowsOtherFileTypes = true
        panel.prompt = String(localized: "Add")
        panel.message = directories
            ? String(localized: "Choose the cinema's certificate folder(s)")
            : String(localized: "Choose projector certificate file(s)")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        for url in panel.urls where !certificateSources.contains(url) {
            certificateSources.append(url)
        }
        refreshTargets()
    }

    private func refreshTargets() {
        resolution = DCPKDMTargets.resolve(selection: certificateSources, recursive: recursive)
    }

    private func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Write KDMs Here")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        outputFolder = url
        lastOutputFolderPath = url.path
    }

    /// The last output folder, when it still exists — KDMs for one
    /// distributor go to the same place run after run.
    private func restoreOutputFolder() {
        guard outputFolder == nil, !lastOutputFolderPath.isEmpty,
              KeyManagementModel.isDirectory(URL(fileURLWithPath: lastOutputFolderPath)) else { return }
        outputFolder = URL(fileURLWithPath: lastOutputFolderPath)
    }

    private func append(_ text: String, _ kind: LogLine.Kind) {
        log.append(LogLine(text: text, kind: kind))
    }

    // MARK: Generating

    /// Who a target was, for the history and the deliveries.
    private struct Origin {
        var site: KeySite?
        var device: KeyDevice?
        var siteName: String
        var deviceName: String
        var thumbprint: String?
        /// The archive DKDM addressed to our own signer: filed, never emailed.
        var isThisInstallation = false
    }

    private func generate() {
        guard let source, let outputFolder else { return }
        let signer: DCPSigner
        do {
            signer = try DCPSigner.shared()
        } catch {
            append(String(localized: "No signing certificate: \(error.localizedDescription)"), .bad)
            return
        }

        // Gather every recipient, checking each against the window. A
        // blocking finding drops that recipient and says why; the rest go.
        var targets: [DCPKDMTargets.Target] = []
        var origins: [String: Origin] = [:]
        func admit(_ target: DCPKDMTargets.Target, _ origin: Origin, _ info: CertificateInfo?) {
            if let info {
                let findings = KeyIssueCheck.recipient(info, notBefore: notBefore, notAfter: notAfter)
                if KeyIssueCheck.isBlocking(findings) {
                    let reasons = findings.filter { $0.severity == .blocking }
                        .map(KeyManagementModel.describe).joined(separator: " ")
                    append("✗ \(origin.siteName) — \(origin.deviceName): \(reasons)", .bad)
                    return
                }
                for finding in findings {
                    append("! \(origin.siteName) — \(origin.deviceName): \(KeyManagementModel.describe(finding))", .warn)
                }
            }
            targets.append(target)
            origins[target.certificate.path] = origin
        }

        for site in recipientSites {
            for device in site.devices where selectedDevices.contains(device.id) {
                admit(store.target(for: device, in: site),
                      Origin(site: site, device: device, siteName: site.name,
                             deviceName: device.name, thumbprint: device.certificate.thumbprint),
                      device.certificate)
            }
        }
        for target in resolution.targets {
            let info = CertificateInfo.read(target.certificate)
            admit(target,
                  Origin(siteName: target.sourceFolder?.lastPathComponent ?? "—",
                         deviceName: target.sourceFile.deletingPathExtension().lastPathComponent,
                         thumbprint: info?.thumbprint),
                  info)
        }
        if kind == .dkdm && includeThisInstallation {
            let me = String(localized: "This installation")
            let folder = store.root.appendingPathComponent(me, isDirectory: true)
            let commonName = DCPSigner.currentIdentity()?.commonName ?? "AlphaDCP"
            let info = CertificateInfo.read(signer.leafCert)
            let target = DCPKDMTargets.Target(
                sourceFile: folder.appendingPathComponent(DCPKDMTargets.sanitisedName(commonName) + ".pem"),
                certificate: signer.leafCert, sourceFolder: folder)
            admit(target, Origin(siteName: me, deviceName: commonName,
                                 thumbprint: info?.thumbprint, isThisInstallation: true),
                  info)
        }
        guard !targets.isEmpty else {
            append(String(localized: "Nothing to issue: every recipient was refused."), .bad)
            return
        }

        working = true
        deliveries = []
        let bundle = source.bundle
        let kind = kind
        let (from, to) = (notBefore, notAfter)
        let note: String? = annotation.isEmpty
            ? (kind == .dkdm ? "DKDM — \(bundle.packageName)" : nil)
            : annotation
        let targetText = "\(targets.count)"
        append(String(localized: "Issuing \(targetText) KDM set(s) from \(bundle.contentTitle)…"), .plain)

        Task {
            let batch = await Task.detached(priority: .userInitiated) {
                DCPKDMGenerator.generateBatch(
                    bundle: bundle, targets: targets,
                    notBefore: from, notAfter: to, annotation: note,
                    signer: signer, intoDirectory: outputFolder)
            }.value
            let outcomes = batch.map { outcome in
                Outcome(target: outcome.target,
                        written: kind == .dkdm ? Self.renamedAsDKDM(outcome.written) : outcome.written,
                        failure: outcome.failure)
            }
            finish(outcomes, origins: origins, source: source, kind: kind,
                   notBefore: from, notAfter: to, outputFolder: outputFolder)
            working = false
        }
    }

    /// A DKDM is a KDM by format; by name it should say what it is, so the
    /// facility receiving it does not file it with cinema keys.
    private static func renamedAsDKDM(_ written: [URL]) -> [URL] {
        written.map { url -> URL in
            let name = url.lastPathComponent
            guard name.hasPrefix("KDM_") else { return url }
            let target = url.deletingLastPathComponent().appendingPathComponent("D" + name)
            try? FileManager.default.removeItem(at: target)
            return (try? FileManager.default.moveItem(at: url, to: target)) != nil ? target : url
        }
    }

    /// One recipient's result, with its files under their final names.
    private struct Outcome {
        var target: DCPKDMTargets.Target
        var written: [URL]
        var failure: String?
    }

    private func finish(_ outcomes: [Outcome],
                        origins: [String: Origin],
                        source: KeyManagementModel.LoadedSource,
                        kind: IssuedKeyRecord.Kind,
                        notBefore: Date, notAfter: Date, outputFolder: URL) {
        var written = 0
        var failed = 0
        var records: [IssuedKeyRecord] = []
        var deliveryOrder: [String] = []
        var deliveryByKey: [String: Delivery] = [:]

        for outcome in outcomes {
            let origin = origins[outcome.target.certificate.path]
                ?? Origin(siteName: "—", deviceName: outcome.target.label)
            if let failure = outcome.failure {
                failed += 1
                append("✗ \(outcome.target.label) — \(failure)", .bad)
                continue
            }
            written += outcome.written.count
            for url in outcome.written { append("✓ \(url.lastPathComponent)", .good) }

            let record = IssuedKeyRecord(
                kind: kind, contentTitle: source.bundle.contentTitle,
                sourceName: source.name, sourcePath: source.path,
                siteID: origin.site?.id, deviceID: origin.device?.id,
                siteName: origin.siteName, deviceName: origin.deviceName,
                thumbprint: origin.thumbprint,
                notBefore: notBefore, notAfter: notAfter,
                files: outcome.written.map(\.path))
            records.append(record)

            guard !origin.isThisInstallation else { continue }

            // One email per address-book site; per output folder otherwise,
            // which is one folder of the CERTS delivery the cinema sent.
            let key = origin.site.map { "site:\($0.id)" }
                ?? "folder:\(outcome.written.first?.deletingLastPathComponent().path ?? "")"
            if deliveryByKey[key] == nil {
                deliveryOrder.append(key)
                deliveryByKey[key] = Delivery(
                    label: origin.site?.name ?? origin.siteName, kdms: [],
                    email: origin.site?.email ?? "",
                    language: origin.site.map { KDMDelivery.Language.matching($0.languageCode) }
                        ?? .matching(Locale.current.language.languageCode?.identifier ?? "en"),
                    recordIDs: [])
            }
            deliveryByKey[key]?.kdms += outcome.written
            deliveryByKey[key]?.recordIDs.append(record.id)
        }

        for skip in resolution.skipped {
            append("· \(skip.file.lastPathComponent) — \(skip.reason)", .warn)
        }
        let writtenText = "\(written)"
        let projectorText = "\(outcomes.count - failed)"
        let skippedText = "\(resolution.skipped.count)"
        let failedText = "\(failed)"
        append(String(localized: "\(writtenText) KDM(s) written for \(projectorText) projector(s). Skipped: \(skippedText). Failed: \(failedText)."),
               failed == 0 ? .good : .warn)

        do {
            try store.record(records)
        } catch {
            append(String(localized: "The history could not be saved: \(error.localizedDescription)"), .warn)
        }
        deliveries = deliveryOrder.compactMap { deliveryByKey[$0] }
        if written > 0 {
            NSWorkspace.shared.activateFileViewerSelecting([outputFolder])
        }
    }

    // MARK: Composing the delivery

    /// Builds the covering email for one cinema and hands it, with that
    /// cinema's keys and nothing else, to the mail client.
    private func compose(_ delivery: Delivery) {
        guard let source else { return }
        let draft = KDMDelivery.draft(deliveryContext(for: delivery, bundle: source.bundle))
        // Every file by name, before the mail client gets a say. A message
        // that reaches a booth missing its keys is worth one line in the
        // log: it tells an operator whether the KDM was handed over and
        // dropped, or never gathered in the first place.
        let attachments = delivery.kdms.filter { url in
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                append(String(localized: "Missing, not attached: \(url.lastPathComponent)"), .bad)
                return false
            }
            append(String(localized: "Attaching \(url.lastPathComponent)"), .plain)
            return true
        }
        guard let service = NSSharingService(named: .composeEmail) else {
            mailUnavailable(draft: draft, attachments: attachments)
            return
        }
        service.subject = draft.subject
        let addresses = delivery.email
            .split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !addresses.isEmpty { service.recipients = addresses }
        let items: [Any] = [draft.body] + attachments
        guard service.canPerform(withItems: items) else {
            mailUnavailable(draft: draft, attachments: attachments)
            return
        }
        service.perform(withItems: items)
        try? store.markEmailed(Set(delivery.recordIDs))
        append(String(localized: "Composed an email for \(delivery.label) — \(attachments.count) attachment(s)."), .good)
    }

    /// Everything the email states, taken from the run that just happened —
    /// never retyped, because a validity window transcribed by hand is a
    /// validity window that disagrees with the KDM.
    private func deliveryContext(for delivery: Delivery,
                                 bundle: DCPKeyBundle) -> KDMDelivery.Context {
        var compositions = [String]()
        for key in bundle.keys where !compositions.contains(key.cplID) {
            compositions.append(key.cplID)
        }
        return KDMDelivery.Context(
            contentTitle: bundle.contentTitle,
            screenLabel: delivery.label,
            kdmFilenames: delivery.kdms.map(\.lastPathComponent),
            compositionIDs: compositions,
            notBefore: notBefore,
            notAfter: notAfter,
            language: delivery.language,
            senderName: senderName.isEmpty ? nil : senderName)
    }

    /// No mail account, or a client that will not take attachments. The files
    /// are already on disk, so the answer is the text plus a Finder window —
    /// not a dead end.
    private func mailUnavailable(draft: KDMDelivery.Draft, attachments: [URL]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(draft.subject + "\n\n" + draft.body, forType: .string)
        let alert = NSAlert()
        alert.messageText = String(localized: "No email account is configured")
        alert.informativeText = String(localized: "The message has been copied to the clipboard, and the files are in the output folder ready to attach.")
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "Show the Files"))
        alert.addButton(withTitle: String(localized: "OK"))
        if alert.runModal() == .alertFirstButtonReturn, !attachments.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(attachments)
        }
        append(String(localized: "No mail client — the message was copied to the clipboard."), .warn)
    }
}

/// A numbered section header: the issue page is four steps in order, and
/// saying so is what tells an operator where they are.
private struct StepHeader: View {
    let number: Int
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(number)")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.accentColor))
            Text(verbatim: title).font(.headline)
        }
    }
}

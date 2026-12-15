import SwiftUI
import AlphaSubDCPNaming

// MARK: - New project sheet (design: profile-first project creation)
//
// The DCP profile is the first decision a project makes, and it is asked
// here — before anything else. It is not a dropdown buried in a form: the
// three profiles are presented as radio-style rows, each with its `summary`
// visible, because the choice has consequences the operator should see at
// the moment they make it (most visibly: markers exist only under Bv2.1).
//
// The sheet itself is dumb. It collects (title, profile, edit rate) and
// hands them to the host through `onCreate`; it never touches the store.
// The host is expected to:
//   - store the profile on the project (e.g. `DCPProject.profile`),
//   - derive the schema from `profile.standard` (never add a case to
//     `DCPStandard` — see the comment in DCPProfile.swift),
//   - gate the marker track on `profile.allowsMarkers`.

struct NewProjectSheet: View {

    /// Called with (title, profile, editRateFPS) when the user confirms.
    let onCreate: (String, DCPProfile, Int) -> Void
    let onCancel: () -> Void

    @State private var title: String = ""
    @State private var profile: DCPProfile = .smpteBv21
    @State private var editRate: Int = 24

    private static let editRates: [Int] = [24, 25, 48]

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("New Project")
                .font(.title2)
                .fontWeight(.semibold)

            profileSection

            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("Title") {
                    TextField("Project title", text: $title)
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent("Edit rate") {
                    Picker("Edit rate", selection: $editRate) {
                        ForEach(Self.editRates, id: \.self) { fps in
                            Text(verbatim: "\(fps) " + String(localized: "fps")).tag(fps)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 240)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Create") {
                    onCreate(trimmedTitle, profile, editRate)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedTitle.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Profile picker

    /// The first and most prominent control on the sheet: one row per
    /// profile, title plus the profile's own one-line summary, so the
    /// trade-off is on screen rather than behind a menu.
    private var profileSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("DCP Profile")
                .font(.headline)

            VStack(spacing: 6) {
                ForEach(Array(DCPProfile.allCases), id: \.self) { option in
                    profileRow(option)
                }
            }

            if !profile.allowsMarkers {
                Text("Marker tracks are available only with SMPTE Bv2.1.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func profileRow(_ option: DCPProfile) -> some View {
        let selected = profile == option
        return Button {
            profile = option
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .imageScale(.large)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.displayName)
                        .font(.body)
                        .fontWeight(.medium)
                    // DCPProfile.summary is a plain String in AlphaShared; as a
                    // key it finds the translation this app's catalog carries.
                    Text(LocalizedStringKey(option.summary))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? DCPPalette.wash(.accentColor) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? Color.accentColor : Color.secondary.opacity(0.3),
                            lineWidth: selected ? 1.5 : 1)
            )
            // The whole row is the control. A plain button answers only where
            // something is drawn, and an unselected row is clear between its
            // text and its border — so only the words took the click (#31).
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Profile badge (toolbar)

/// Compact profile indicator + switcher for the toolbar. Shows the current
/// profile's `displayName`; opening the menu offers all three profiles and
/// states plainly that markers are Bv2.1-only, so switching away from Bv2.1
/// never comes as a surprise later in the reel editor.
///
/// The badge only reports the user's choice through `onChange` — applying
/// it (store discipline: `model.markDirty(); store.snapshotForUndo();`
/// then the mutation) is the host's job.
struct DCPProfileBadge: View {

    let profile: DCPProfile

    /// Called when the user picks a different profile. When `nil`, the
    /// badge is read-only (menu disabled).
    var onChange: ((DCPProfile) -> Void)? = nil

    @Environment(\.consoleAccent) private var accent

    @State private var choosing = false

    var body: some View {
        // A button and a popover, not a Menu: in the window toolbar macOS
        // draws a Menu's label its own way and dropped the accent chip.
        if onChange == nil {
            chip
                .help(Text("DCP profile: \(profile.displayName)"))
        } else {
            Button { choosing = true } label: { chip }
                .buttonStyle(.plain)
                .help(Text("DCP profile: \(profile.displayName)"))
                .popover(isPresented: $choosing, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("DCP Profile", selection: selection) {
                            ForEach(Array(DCPProfile.allCases), id: \.self) { option in
                                Text(option.displayName).tag(option)
                            }
                        }
                        .pickerStyle(.radioGroup)
                        Text("Marker tracks are available only with SMPTE Bv2.1.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                }
        }
    }

    /// The standard the package is built to, in the accent: it is what every
    /// check of the package is measured against. A book of rules rather than
    /// a film strip, which reads as picture.
    private var chip: some View {
        HStack(spacing: 5) {
            Image(systemName: "text.book.closed")
                .imageScale(.small)
            Text(profile.displayName)
                .font(.callout.weight(.medium))
            if onChange != nil {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
        }
        .foregroundStyle(accent.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(accent.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(accent.color.opacity(0.45), lineWidth: 1))
        .fixedSize()
        .contentShape(Rectangle())
    }

    private var selection: Binding<DCPProfile> {
        Binding(get: { profile },
                set: { newValue in
                    guard newValue != profile else { return }
                    onChange?(newValue)
                })
    }
}

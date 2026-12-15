import Foundation

// MARK: - The package's name
//
// What the package folder is called, decided in one place. The export panel,
// the main window's Package row, the findings strip and Update DCP all ask
// `resolve`, each handing it the names of the CPLs it is about to write, so
// the name shown before an export is the name the export writes.
//
// The rule (#10, #39):
//   - A name the operator gave the package (`DCPProject.naming.manualOverride`,
//     the field that has always meant "the package's name, entire") wins.
//   - Otherwise a package of ONE CPL is named after that CPL, and follows it
//     when it is renamed — the case of nearly every feature.
//   - Otherwise (several CPLs) the package has a name of its own, which the
//     caller supplies: the naming helper's name, as it always was.
//
// Nothing here writes anything. Whether and when a value is stored is the
// app's business (`AlphaDCPModel+PackageName`).

public enum DCPPackageName {

    /// Where the name came from — said beside it, so following and set read
    /// differently.
    public enum Origin: Equatable, Sendable {
        /// Typed, or written by the naming helper, for the package.
        case explicit
        /// The package's one CPL's name.
        case followsCPL
        /// Several CPLs and no name of its own yet: the naming helper's.
        case combined
    }

    public struct Resolution: Equatable, Sendable {
        public var name: String
        public var origin: Origin
        public init(name: String, origin: Origin) {
            self.name = name
            self.origin = origin
        }
    }

    /// The package folder's name.
    ///
    /// - Parameters:
    ///   - explicit: the stored name, if any (`naming.manualOverride`).
    ///   - cplNames: the names of the CPLs this package will hold, as written.
    ///   - combined: the name of a package of several CPLs with none stored.
    ///
    /// Always a folder name (`cleanedFolderName`): a CPL is written under its
    /// title as typed, but "Film 16/9" cannot be a folder — it wrote "Film 16"
    /// holding a folder "9". What is shown is this, and so is what is written.
    public static func resolve(explicit: String?,
                               cplNames: [String],
                               combined: @autoclosure () -> String) -> Resolution {
        if let name = explicitName(explicit) {
            return Resolution(name: folderName(name), origin: .explicit)
        }
        if cplNames.count == 1 {
            return Resolution(name: folderName(cplNames[0]), origin: .followsCPL)
        }
        return Resolution(name: folderName(combined()), origin: .combined)
    }

    /// `cleanedFolderName`, never empty: "Untitled" when nothing is left.
    public static func folderName(_ name: String) -> String {
        cleanedFolderName(name) ?? "Untitled"
    }

    /// The name a package of one CPL showed before a second CPL arrived, when
    /// that changed it — or nil.
    ///
    /// Nothing is stored for the operator here: `manualOverride` holds only a
    /// name someone typed in the Package row or sent there from the naming
    /// helper. A package of several CPLs simply takes the computed name, and
    /// the Package row says what it was called a moment before, so the change
    /// is seen rather than made silently or prevented silently.
    public static func nameBeforeSecondCPL(was before: Resolution?,
                                           now after: Resolution?) -> String? {
        guard let before, let after,
              before.origin == .followsCPL, after.origin == .combined,
              before.name != after.name else { return nil }
        return before.name
    }

    /// A stored name worth using: trimmed, and nil when that leaves nothing —
    /// an empty override means "no override", which is how a project that
    /// never had one reads.
    public static func explicitName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A name made into one folder name. Nil when nothing is left, which for
    /// a typed package name means "no name of its own".
    ///
    /// - path separators ("/", "\\"), the colon (a slash in the Finder) and
    ///   `? * " < > |` become "-" (`unusableInFolderNames`): a slash wrote
    ///   the package one level down, the others are refused off this Mac;
    /// - control characters (a pasted newline, a tab) are removed;
    /// - no leading dot: the folder would be hidden;
    /// - no spaces at either end, and no dot at the end;
    /// - at most 255 bytes of UTF-8, the file system's limit, cut on a
    ///   character boundary.
    public static func cleanedFolderName(_ typed: String) -> String? {
        guard var text = folderNameBeingTyped(typed) else { return nil }
        text = text.trimmingCharacters(in: .whitespaces)
        while text.hasPrefix(".") {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        while text.utf8.count > 255 { text.removeLast() }
        // No dot or space at the end either: exFAT and SMB drop them or
        // refuse the name, and the folder then is not the one that was shown.
        while let last = text.last, last == "." || last == " " { text.removeLast() }
        return text.isEmpty ? nil : text
    }

    /// A CPL title as committed: one line. A pasted newline or tab becomes a
    /// space — a title is one line in every CPL viewer, and a newline in it
    /// reached the folder's name.
    public static func flattenedTitle(_ title: String) -> String {
        let scalars = title.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : Character($0)
        }
        return String(scalars).trimmingCharacters(in: .whitespaces)
    }

    /// Characters a folder cannot carry everywhere a package goes: the path
    /// separators and the colon (macOS), and `? * " < > |`, which exFAT and
    /// SMB volumes refuse — a package is delivered on a drive or over a
    /// share, and a name that is fine on this Mac failed there, or arrived
    /// with other characters in their place.
    public static let unusableInFolderNames: [Character] = ["/", "\\", ":", "?", "*", "\"", "<", ">", "|"]

    /// The same, for a name still being typed: nothing is trimmed, so a space
    /// typed before the next word stays where it was typed. Nil when only
    /// spaces are left. Trimmed when the typing ends (`cleanedFolderName`).
    public static func folderNameBeingTyped(_ typed: String) -> String? {
        let scalars = typed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        var text = String(String.UnicodeScalarView(scalars))
        for character in unusableInFolderNames {
            text = text.replacingOccurrences(of: String(character), with: "-")
        }
        return explicitName(text) == nil ? nil : text
    }

    // MARK: A CPL that has not been named

    /// The label a CPL is given when it is made — "CPL 2" for the second —
    /// until it is named. The one place it is spelled: `isUnnamedCPLTitle`
    /// recognises exactly this.
    public static func unnamedCPLTitle(_ ordinal: Int) -> String {
        "CPL \(ordinal)"
    }

    /// True for the label a CPL is given when it is made
    /// (`unnamedCPLTitle`), and for no name at all.
    ///
    /// Such a title is a label, not a statement about the content: it is shown
    /// as "not named yet", the naming helper does not read it as the film's
    /// title, and an ISDCF name is proposed in its place — and the export
    /// waits for one, so the test is exactly what the app writes and nothing
    /// wider: "CPL", one space, the ordinal as `unnamedCPLTitle` prints it
    /// (no leading zero, at most three digits), nothing before or after.
    /// "CPL 2023", "CPL 02", "cpl 2" and "CPL 2 (festival)" are names
    /// somebody typed, and are written as typed.
    ///
    /// The ordinal is not compared with the CPL's place in the project: a
    /// CPL keeps the label it was made with when another is deleted or
    /// moved, and "CPL 3" standing second is still not a name.
    public static func isUnnamedCPLTitle(_ title: String) -> Bool {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        let prefix = unnamedCPLTitle(1).dropLast()
        guard title.hasPrefix(prefix) else { return false }
        let digits = title.dropFirst(prefix.count)
        guard (1...3).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let ordinal = Int(digits), ordinal >= 1 else { return false }
        return title == unnamedCPLTitle(ordinal)
    }

    // MARK: The film's title in a DCNC name

    /// A project's name written the way the naming convention wants a title:
    /// letters and digits only, words run together in CamelCase, accents
    /// folded — "A Quiet Sea" → "AQuietSea", "Café crème" → "CafeCreme".
    ///
    /// A word already holding capitals after its first letter keeps them
    /// ("AQuietSea" stays "AQuietSea"), the rule `ISDCFNameBuilder` applies
    /// when it builds the name, so the title reads the same in the helper's
    /// field and in the name. Not shortened: the builder does that, and the
    /// operator should see the whole title they are editing.
    ///
    /// Empty for a project with no name ("", "Untitled"): nothing is better
    /// than a title that says "Untitled".
    public static func filmTitle(fromProjectName name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "Untitled" else { return "" }
        // Any script to Latin, then to ASCII: é → e, œ → oe, ß → ss.
        let latin = trimmed.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"),
                                              reverse: false) ?? trimmed
        let folded = latin.folding(options: [.diacriticInsensitive, .widthInsensitive],
                                   locale: Locale(identifier: "en_US_POSIX"))
        let asciiAlphanumerics = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        let words = folded.components(separatedBy: asciiAlphanumerics.inverted)
            .filter { !$0.isEmpty }
        return words.map { word -> String in
            let hasInteriorCapitals = word.dropFirst().contains(where: \.isUppercase)
            return hasInteriorCapitals
                ? word.prefix(1).uppercased() + word.dropFirst()
                : word.prefix(1).uppercased() + word.dropFirst().lowercased()
        }.joined()
    }
}

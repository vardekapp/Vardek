/// The one rule set for identifiers that cross a trust seam (widget ids, action ids, approval
/// keys, installation ids, secret keys, background file names, media paths). Pure and Foundation-free so the
/// shell and the daemon enforce byte-identical rules; every check scans unicode scalars, never a
/// regex (`$` would accept a trailing newline) and never normalizes or case-folds.
public enum Identifier {
    public enum Kind: Sendable {
        /// `[A-Za-z0-9_.-]`, 1...128, not `.`/`..`, no leading `.`.
        case widgetID, actionID, approvalKey
        /// Exactly 64 lowercase hex characters (the installation digest).
        case installationID
        /// `[A-Za-z0-9_]`, 1...128 (what `{{secret:KEY}}` can name).
        case secretKey
        /// One plain file name, png/jpg/jpeg/webp, no leading `.`, no `/`, `\`, or control characters.
        case backgroundFilename
        /// A free-form label that travels in a URL path segment: non-empty, no `/`, `\`, or
        /// control characters. Spaces, `%` and non-ASCII are legal.
        case profileName
        /// A widget file a media element may play, as a path relative to the installation:
        /// `[A-Za-z0-9_.-]` components joined by `/`, 1...128 in all, no empty component, none
        /// with a leading `.`, and a last component ending in `.mp3`. The path is written into
        /// the widget's Content-Security-Policy, so nothing that could end a source or need
        /// percent-encoding is legal.
        case mediaPath
    }

    public enum Rejection: Error, Equatable, Sendable {
        case empty, tooLong, badCharacter, dotName, leadingDot, wrongShape, badExtension
    }

    public static let maxLength = 128

    public static func check(_ value: String, as kind: Kind) -> Result<String, Rejection> {
        // A widget may carry very long file paths and this kind is checked on every response,
        // so its length is judged before the path is copied. A legal media path is ASCII, so
        // bytes bound scalars.
        if kind == .mediaPath, value.utf8.count > maxLength { return .failure(.tooLong) }
        let scalars = Array(value.unicodeScalars)
        if scalars.isEmpty { return .failure(.empty) }
        switch kind {
        case .widgetID, .actionID, .approvalKey:
            if scalars.count > maxLength { return .failure(.tooLong) }
            guard scalars.allSatisfy({ isIdentifierScalar($0) || $0 == "." || $0 == "-" }) else { return .failure(.badCharacter) }
            if value == "." || value == ".." { return .failure(.dotName) }
            if scalars[0] == "." { return .failure(.leadingDot) }
        case .secretKey:
            if scalars.count > maxLength { return .failure(.tooLong) }
            guard scalars.allSatisfy(isIdentifierScalar) else { return .failure(.badCharacter) }
        case .installationID:
            guard scalars.count == 64, scalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) })
            else { return .failure(.wrongShape) }
        case .profileName:
            guard !scalars.contains(where: isUnsafeNameScalar) else { return .failure(.badCharacter) }
        case .backgroundFilename:
            guard !scalars.contains(where: isUnsafeNameScalar) else { return .failure(.badCharacter) }
            if scalars[0] == "." { return .failure(.leadingDot) }
            guard let dot = scalars.lastIndex(of: "."),
                  ["png", "jpg", "jpeg", "webp"].contains(String(String.UnicodeScalarView(scalars[(dot + 1)...])).lowercased())
            else { return .failure(.badExtension) }
        case .mediaPath:
            guard scalars.allSatisfy({ isIdentifierScalar($0) || $0 == "." || $0 == "-" || $0 == "/" }) else { return .failure(.badCharacter) }
            let components = scalars.split(separator: "/", omittingEmptySubsequences: false)
            if components.contains(where: \.isEmpty) { return .failure(.wrongShape) }
            if components.contains(where: { $0.first == "." }) { return .failure(.leadingDot) }
            guard let name = components.last, let dot = name.lastIndex(of: "."),
                  String(String.UnicodeScalarView(name[(dot + 1)...])).lowercased() == "mp3"
            else { return .failure(.badExtension) }
        }
        return .success(value)
    }

    public static func isValid(_ value: String, as kind: Kind) -> Bool {
        if case .success = check(value, as: kind) { return true }
        return false
    }

    /// Ids a user-supplied widget may not take: `com.vardek.` belongs to bundled widgets and
    /// `installation.` prefixes installation-scoped secret namespaces. Case-insensitive so
    /// `Com.Vardek.x` cannot alias a bundled id on a case-insensitive store.
    public static func isReserved(widgetID: String) -> Bool {
        let folded = widgetID.lowercased()
        return folded.hasPrefix("com.vardek.") || folded.hasPrefix("installation.")
    }

    /// A scalar that would split or smuggle a path segment: `/`, `\`, or a control character.
    public static func isUnsafeNameScalar(_ s: Unicode.Scalar) -> Bool {
        s == "/" || s == "\\" || s.properties.generalCategory == .control
    }

    private static func isIdentifierScalar(_ s: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(s) || ("A"..."Z").contains(s) || ("0"..."9").contains(s) || s == "_"
    }
}

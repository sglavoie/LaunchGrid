import Foundation

/// A user-defined grid item that does something other than open an app: open a URL or a
/// file, run a Shortcut, a shell command or a user script. Not an `AppRef`, so the reconciler,
/// bookmarks and icon scanning, which deal in bundles on disk, never see one.
public struct Action: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    /// Exact-match search keywords, kept trimmed, lowercased and without repeats or blanks.
    public var keywords: [String] { didSet { keywords = Action.normalizedKeywords(keywords) } }
    public var icon: ActionIcon
    public var kind: ActionKind
    /// False for a search-only action, which lives in `Grid.hiddenActions` instead of on a page.
    public var showsOnGrid: Bool
    /// True for an action that came from a grid file someone opened: it doesn't run until it
    /// has been looked at, and saved, in the editor.
    public var needsReview: Bool

    public init(id: UUID = UUID(), name: String, keywords: [String] = [], icon: ActionIcon? = nil,
                kind: ActionKind, showsOnGrid: Bool = true, needsReview: Bool = false) {
        self.id = id
        self.name = name
        self.keywords = Action.normalizedKeywords(keywords)
        self.icon = icon ?? kind.defaultIcon
        self.kind = kind
        self.showsOnGrid = showsOnGrid
        self.needsReview = needsReview
    }

    public var title: String { name }

    static func normalizedKeywords(_ keywords: [String]) -> [String] {
        var seen = Set<String>()
        return keywords.compactMap { word in
            let w = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !w.isEmpty && seen.insert(w).inserted ? w : nil
        }
    }
}

public enum ActionIcon: Codable, Equatable, Sendable {
    /// An SF Symbol name.
    case symbol(String)
    case emoji(String)
    case image(path: String)

    private enum CodingKeys: String, CodingKey { case type, name, value, path }
    private enum Kind: String, Codable { case symbol, emoji, image }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .symbol: self = .symbol(try c.decode(String.self, forKey: .name))
        case .emoji: self = .emoji(try c.decode(String.self, forKey: .value))
        case .image: self = .image(path: try c.decode(String.self, forKey: .path))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .symbol(let name):
            try c.encode(Kind.symbol, forKey: .type)
            try c.encode(name, forKey: .name)
        case .emoji(let value):
            try c.encode(Kind.emoji, forKey: .type)
            try c.encode(value, forKey: .value)
        case .image(let path):
            try c.encode(Kind.image, forKey: .type)
            try c.encode(path, forKey: .path)
        }
    }
}

public enum RunMode: String, Codable, CaseIterable, Sendable {
    case background, terminal
}

public enum ActionKind: Equatable, Sendable {
    /// `template` may contain `{query}`, replaced by the search argument.
    case openURL(template: String)
    /// `appPath` nil opens the file with its default app.
    case openFile(path: String, appPath: String?)
    case shortcut(name: String, input: String?)
    case shell(command: String, runMode: RunMode, workingDirectory: String?, timeoutSeconds: Int?)
    /// A script in the app's Application Scripts folder.
    case userScript(fileName: String, arguments: [String], runMode: RunMode)

    /// The placeholder replaced by the argument typed after a keyword in search.
    public static let argumentPlaceholder = "{query}"

    /// The environment variable commands and scripts get the argument in.
    public static let argumentVariable = "LAUNCHGRID_QUERY"

    /// Whether `{query}` appears where it is substituted, a command reads `$LAUNCHGRID_QUERY`
    /// (where the editor asks for it instead of `{query}`), or a Shortcut has no input of its
    /// own (what's typed is its input), so search hands this action the text typed after its
    /// keyword.
    public var takesArgument: Bool {
        let p = Self.argumentPlaceholder
        return switch self {
        case .openURL(let template): template.contains(p)
        case .openFile: false
        case .shortcut(_, let input): input?.contains(p) ?? true
        case .shell(let command, _, _, _): command.contains(p) || command.contains(Self.argumentVariable)
        case .userScript(_, let arguments, _): arguments.contains { $0.contains(p) }
        }
    }

    public var defaultIcon: ActionIcon {
        switch self {
        case .openURL: .symbol("link")
        case .openFile: .symbol("doc")
        case .shortcut: .symbol("square.stack.3d.up")
        case .shell: .symbol("terminal")
        case .userScript: .symbol("scroll")
        }
    }
}

extension ActionKind: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, template, path, appPath, name, input, command, runMode, workingDirectory, timeoutSeconds, fileName, arguments
    }
    private enum Kind: String, Codable { case openURL, openFile, shortcut, shell, userScript }

    /// An unknown `type` fails the kind, and with it only its action, which is skipped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let runMode = { (try? c.decodeIfPresent(RunMode.self, forKey: .runMode)) ?? .background }
        switch try c.decode(Kind.self, forKey: .type) {
        case .openURL:
            self = .openURL(template: try c.decode(String.self, forKey: .template))
        case .openFile:
            self = .openFile(path: try c.decode(String.self, forKey: .path),
                             appPath: try? c.decodeIfPresent(String.self, forKey: .appPath))
        case .shortcut:
            self = .shortcut(name: try c.decode(String.self, forKey: .name),
                             input: try? c.decodeIfPresent(String.self, forKey: .input))
        case .shell:
            self = .shell(command: try c.decode(String.self, forKey: .command), runMode: runMode(),
                          workingDirectory: try? c.decodeIfPresent(String.self, forKey: .workingDirectory),
                          timeoutSeconds: try? c.decodeIfPresent(Int.self, forKey: .timeoutSeconds))
        case .userScript:
            self = .userScript(fileName: try c.decode(String.self, forKey: .fileName),
                               arguments: (try? c.decodeIfPresent([String].self, forKey: .arguments)) ?? [],
                               runMode: runMode())
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .openURL(let template):
            try c.encode(Kind.openURL, forKey: .type)
            try c.encode(template, forKey: .template)
        case .openFile(let path, let appPath):
            try c.encode(Kind.openFile, forKey: .type)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(appPath, forKey: .appPath)
        case .shortcut(let name, let input):
            try c.encode(Kind.shortcut, forKey: .type)
            try c.encode(name, forKey: .name)
            try c.encodeIfPresent(input, forKey: .input)
        case .shell(let command, let runMode, let workingDirectory, let timeoutSeconds):
            try c.encode(Kind.shell, forKey: .type)
            try c.encode(command, forKey: .command)
            try c.encode(runMode, forKey: .runMode)
            try c.encodeIfPresent(workingDirectory, forKey: .workingDirectory)
            try c.encodeIfPresent(timeoutSeconds, forKey: .timeoutSeconds)
        case .userScript(let fileName, let arguments, let runMode):
            try c.encode(Kind.userScript, forKey: .type)
            try c.encode(fileName, forKey: .fileName)
            try c.encode(arguments, forKey: .arguments)
            try c.encode(runMode, forKey: .runMode)
        }
    }
}

extension Action {
    private enum CodingKeys: String, CodingKey { case id, name, keywords, icon, kind, showsOnGrid, needsReview }

    /// Only `kind` is required; a kind this build doesn't know fails the action alone.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(ActionKind.self, forKey: .kind)
        self.init(
            id: (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID(),
            name: (try? c.decodeIfPresent(String.self, forKey: .name)) ?? String(localized: "Action"),
            keywords: ((try? c.decodeIfPresent([String?].self, forKey: .keywords)) ?? []).compactMap { $0 },
            icon: try? c.decodeIfPresent(ActionIcon.self, forKey: .icon),
            kind: kind,
            showsOnGrid: (try? c.decodeIfPresent(Bool.self, forKey: .showsOnGrid)) ?? true,
            needsReview: (try? c.decodeIfPresent(Bool.self, forKey: .needsReview)) ?? false
        )
    }

    /// `needsReview` is written only when set, so layouts without it stay as they were.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(keywords, forKey: .keywords)
        try c.encode(icon, forKey: .icon)
        try c.encode(kind, forKey: .kind)
        try c.encode(showsOnGrid, forKey: .showsOnGrid)
        if needsReview { try c.encode(true, forKey: .needsReview) }
    }
}

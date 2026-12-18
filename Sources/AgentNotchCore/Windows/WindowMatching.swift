import Foundation

/// Pure matching between a session and a window title or document. The
/// Accessibility reads themselves live in the app, where AppKit is.
public enum WindowMatching {
    public static func matches(_ window: HostWindow, session: AgentSession) -> Bool {
        Matcher(windows: [window]).window(for: session) != nil
    }

    /// The windows of one scan, prepared once for every session matched against
    /// them. A scan matches about a hundred sessions against every open window, on
    /// the main thread; done pair by pair, each pair parsed the window's document
    /// URL, split and folded its title, and standardised the session's folder and
    /// the home folder again, which asks the file system each time. That was a
    /// third of the main thread's time while agents were writing.
    public struct Matcher: Sendable {
        private struct Prepared: Sendable {
            let window: HostWindow
            let documentPath: String?
            let titleSegments: [String]
        }

        private let prepared: [Prepared]
        private let homePath: String

        public init(windows: [HostWindow], home: URL = FileManager.default.homeDirectoryForCurrentUser) {
            homePath = home.standardizedFileURL.path
            prepared = windows.map { window in
                Prepared(
                    window: window,
                    documentPath: window.documentURL.map { URL(string: $0)?.path ?? URL(fileURLWithPath: $0).path },
                    titleSegments: WindowMatching.titleSegments(window.title)
                )
            }
        }

        /// The first window showing the session's folder: by its document, or else by its title.
        public func window(for session: AgentSession) -> HostWindow? {
            let cwd = session.standardizedCWD
            guard WindowMatching.isWorkspacePath(cwd, homePath: homePath) else { return nil }

            let workspace = WindowMatching.workspaceName(cwd)
            let below = cwd + "/"

            return prepared.first { candidate in
                // Compare on a path boundary so `/a/bc` cannot be claimed by `/a/b`.
                if let path = candidate.documentPath, path == cwd || path.hasPrefix(below) { return true }
                return !workspace.isEmpty && candidate.titleSegments.contains(workspace)
            }?.window
        }
    }

    /// The home directory and the filesystem root are ancestors of nearly every open
    /// document, so a session started in one would claim every window. Agents run
    /// from a project folder; anything shallower is not a workspace.
    public static func isWorkspacePath(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        isWorkspacePath(path, homePath: home.standardizedFileURL.path)
    }

    /// For a caller asking about many paths, which standardises the home folder once.
    public static func isWorkspacePath(_ path: String, homePath: String) -> Bool {
        path != "/" && path != homePath && !path.isEmpty
    }

    public static func matchesWindowTitle(_ title: String, cwd: String) -> Bool {
        let workspace = workspaceName(cwd)
        guard !workspace.isEmpty else { return false }
        return titleSegments(title).contains(workspace)
    }

    private static func workspaceName(_ cwd: String) -> String {
        folded(URL(fileURLWithPath: cwd).lastPathComponent)
    }

    /// Editor titles read "file — folder — app". Whole segments are compared: a plain
    /// `contains` lets a short workspace name match a fragment of another word.
    private static func titleSegments(_ title: String) -> [String] {
        title
            // Not "-": workspace names contain hyphens (`agent-tracker`).
            .components(separatedBy: CharacterSet(charactersIn: "—–|"))
            .map { folded($0.trimmingCharacters(in: .whitespaces)) }
    }

    private static func folded(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

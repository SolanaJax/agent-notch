import Foundation

/// Pure matching between a session and a window title or document. The
/// Accessibility reads themselves live in the app, where AppKit is.
public enum WindowMatching {
    public static func matches(_ window: HostWindow, session: AgentSession) -> Bool {
        let standardizedCWD = session.standardizedCWD
        guard isWorkspacePath(standardizedCWD) else { return false }
        if let documentURL = window.documentURL {
            let documentPath = URL(string: documentURL)?.path ?? URL(fileURLWithPath: documentURL).path
            // Compare on a path boundary so `/a/bc` cannot be claimed by `/a/b`.
            if documentPath == standardizedCWD || documentPath.hasPrefix(standardizedCWD + "/") {
                return true
            }
        }
        return matchesWindowTitle(window.title, cwd: standardizedCWD)
    }

    /// The home directory and the filesystem root are ancestors of nearly every open
    /// document, so a session started in one would claim every window. Agents run
    /// from a project folder; anything shallower is not a workspace.
    public static func isWorkspacePath(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let home = home.standardizedFileURL.path
        return path != "/" && path != home && !path.isEmpty
    }

    public static func matchesWindowTitle(_ title: String, cwd: String) -> Bool {
        let workspace = folded(URL(fileURLWithPath: cwd).lastPathComponent)
        guard !workspace.isEmpty else { return false }
        // Editor titles read "file — folder — app". Compare whole segments: a plain
        // `contains` lets a short workspace name match a fragment of another word.
        return title
            // Not "-": workspace names contain hyphens (`agent-tracker`).
            .components(separatedBy: CharacterSet(charactersIn: "—–|"))
            .contains { folded($0.trimmingCharacters(in: .whitespaces)) == workspace }
    }

    private static func folded(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

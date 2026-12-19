import Foundation

public enum AppKind: String, Codable, Sendable, Hashable {
    case editor
    case terminal
}

/// How to pick the right window inside an application once it is known.
public enum WindowStrategy: String, Codable, Sendable, Hashable {
    /// Match the window's document URL, then its title segments (VS Code family).
    case documentAndTitle
    /// Match title segments only.
    case title
    /// Select the tab whose tty matches the agent process (Terminal.app, iTerm2).
    case tty
    /// Bring the application forward; no per-window selection is possible.
    case activateOnly
}

public struct KnownApp: Codable, Sendable, Hashable, Identifiable {
    public let bundleID: String
    public let name: String
    public let kind: AppKind
    public let strategy: WindowStrategy
    /// URL scheme that opens a folder, `scheme://file/<path>`, for the fallback when
    /// neither a window nor a process can be found. Optional.
    public let urlScheme: String?

    public var id: String { bundleID }

    public init(bundleID: String, name: String, kind: AppKind, strategy: WindowStrategy, urlScheme: String? = nil) {
        self.bundleID = bundleID
        self.name = name
        self.kind = kind
        self.strategy = strategy
        self.urlScheme = urlScheme
    }
}

/// Applications the app knows how to pick a window in. Anything not listed still
/// works: the owning application is found through the process tree and activated.
/// A list entry only improves the result from "right app" to "right window".
public enum KnownApps {
    public static let defaults: [KnownApp] = [
        KnownApp(bundleID: "com.microsoft.VSCode", name: "Visual Studio Code", kind: .editor, strategy: .documentAndTitle, urlScheme: "vscode"),
        KnownApp(bundleID: "com.microsoft.VSCodeInsiders", name: "Visual Studio Code Insiders", kind: .editor, strategy: .documentAndTitle, urlScheme: "vscode-insiders"),
        KnownApp(bundleID: "com.vscodium", name: "VSCodium", kind: .editor, strategy: .documentAndTitle),
        KnownApp(bundleID: "com.todesktop.230313mzl4w4u92", name: "Grok Build", kind: .editor, strategy: .documentAndTitle, urlScheme: "cursor"),
        KnownApp(bundleID: "com.exafunction.windsurf", name: "Windsurf", kind: .editor, strategy: .documentAndTitle, urlScheme: "windsurf"),
        KnownApp(bundleID: "com.codeium.windsurf", name: "Windsurf", kind: .editor, strategy: .documentAndTitle),
        KnownApp(bundleID: "co.posit.positron", name: "Positron", kind: .editor, strategy: .documentAndTitle),
        KnownApp(bundleID: "dev.zed.Zed", name: "Zed", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.sublimetext.4", name: "Sublime Text", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.panic.Nova", name: "Nova", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.jetbrains.intellij", name: "IntelliJ IDEA", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.jetbrains.pycharm", name: "PyCharm", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.jetbrains.WebStorm", name: "WebStorm", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.jetbrains.goland", name: "GoLand", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.jetbrains.rustrover", name: "RustRover", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.apple.dt.Xcode", name: "Xcode", kind: .editor, strategy: .title),
        KnownApp(bundleID: "com.apple.Terminal", name: "Terminal", kind: .terminal, strategy: .tty),
        KnownApp(bundleID: "com.googlecode.iterm2", name: "iTerm2", kind: .terminal, strategy: .tty),
        KnownApp(bundleID: "com.mitchellh.ghostty", name: "Ghostty", kind: .terminal, strategy: .activateOnly),
        KnownApp(bundleID: "dev.warp.Warp-Stable", name: "Warp", kind: .terminal, strategy: .activateOnly),
        KnownApp(bundleID: "net.kovidgoyal.kitty", name: "kitty", kind: .terminal, strategy: .activateOnly),
        KnownApp(bundleID: "com.github.wez.wezterm", name: "WezTerm", kind: .terminal, strategy: .activateOnly),
        KnownApp(bundleID: "org.alacritty", name: "Alacritty", kind: .terminal, strategy: .activateOnly),
        KnownApp(bundleID: "co.zeit.hyper", name: "Hyper", kind: .terminal, strategy: .activateOnly),
        KnownApp(bundleID: "org.tabby", name: "Tabby", kind: .terminal, strategy: .activateOnly)
    ]

    /// Later entries replace earlier ones with the same bundle id.
    public static func merge(_ base: [KnownApp], _ overrides: [KnownApp]) -> [KnownApp] {
        var result = base.filter { app in !overrides.contains { $0.bundleID == app.bundleID } }
        result.append(contentsOf: overrides)
        return result
    }

    public static func app(for bundleID: String, in apps: [KnownApp]) -> KnownApp? {
        apps.first { $0.bundleID == bundleID }
    }
}

import os

/// What the app writes to the system log about sessions and the processes it ends.
/// `NSLog` text is stored as `<private>`, so nothing it wrote could be read back;
/// these lines are public on purpose and are listed in SECURITY.md.
/// `log show --predicate 'subsystem == "local.agentnotch.app"'` reads them.
public enum Log {
    public static let sessions = Logger(subsystem: "local.agentnotch.app", category: "sessions")
}

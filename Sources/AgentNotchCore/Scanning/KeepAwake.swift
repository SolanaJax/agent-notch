import Foundation

/// When the opt-in "keep the Mac awake" setting holds off idle sleep: while it is on
/// and some session is working. The app holds one idle-sleep assertion for exactly
/// that long; the display can still sleep, and closing the lid still sleeps the Mac.
public enum KeepAwake {
    public static func wanted(enabled: Bool, sessions: [AgentSession]) -> Bool {
        enabled && sessions.contains { $0.state == .working && !$0.isClosed }
    }
}

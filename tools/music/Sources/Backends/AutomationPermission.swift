import Foundation

/// macOS refused to let this terminal send Apple Events (error -1743): the
/// person chose "Don't Allow", or turned it off in System Settings later.
/// macOS asks only once, so the message has to say where the switch is.
enum AutomationPermission {
    static let deniedCode = -1743
    static let settingsPath = "System Settings > Privacy & Security > Automation"

    /// The person-facing sentence for a refusal in osascript's stderr, or nil
    /// for any other failure. Keyed on the number: the words are localised.
    static func deniedMessage(fromAppleScriptError stderr: String) -> String? {
        guard stderr.contains("(\(deniedCode))") else { return nil }
        let app = stderr.contains("System Events") ? "System Events" : "Music"
        return deniedMessage(app: app)
    }

    static func deniedMessage(app: String = "Music") -> String {
        "macOS isn't letting this terminal control \(app). Turn on \(app) under your terminal in "
            + "\(settingsPath), then try again."
    }

    /// For a script whose own `try` would otherwise swallow the refusal and
    /// report "stopped": goes just before that `end try`.
    static let rethrowClause = """
        on error errText number errCode
            if errCode is \(deniedCode) then error errText number errCode
    """
}

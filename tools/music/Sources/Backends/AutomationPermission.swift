import Foundation

/// macOS refused to let this terminal send Apple Events (error -1743): the
/// person chose "Don't Allow", or turned it off in System Settings later.
/// macOS asks only once, so the message has to say where the switch is.
enum AutomationPermission {
    static let deniedCode = -1743
    static let settingsPath = "System Settings > Privacy & Security > Automation"

    /// The person-facing sentence for a refusal in osascript's stderr, or nil
    /// for any other failure. Keyed on the error's own code, which ends the
    /// line: the words are localised, and a song's name can hold any number.
    static func deniedMessage(fromAppleScriptError stderr: String) -> String? {
        let line = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasSuffix("(\(deniedCode))") else { return nil }
        // Messages and Mail are asked by `playlist share`. A localised name we
        // don't know is not guessed at.
        guard let app = ["System Events", "Messages", "Mail", "Music"].first(where: line.contains) else {
            return "macOS isn't letting this terminal control another app. Turn that app on under your terminal in "
                + "\(settingsPath), then try again."
        }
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

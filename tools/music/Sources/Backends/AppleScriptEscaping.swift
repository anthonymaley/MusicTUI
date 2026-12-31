import Foundation

/// Escapes a string for safe interpolation inside an AppleScript double-quoted
/// string literal. Backslash must be escaped first, then the double-quote —
/// otherwise the backslashes introduced for quotes would themselves be doubled.
///
/// Names containing `\` (e.g. a playlist named `AC\DC`) or `"` previously
/// corrupted the generated script or mis-targeted the query; route every
/// user/catalog-supplied value through here before interpolation.
func escapeAppleScriptString(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}

/// Internal source marker for app-owned queues rooted in Music's main library.
/// This is deliberately distinct from `"Library"`, which remains a valid user
/// playlist name, and from `persistentIDQueueSource`. The `__musictui_` prefix
/// is reserved for internal markers and must not be used for a user playlist.
let mainLibraryQueueSource = "__musictui_main_library__"

/// AppleScript object specifier for Music's main library. Unlike
/// `playlist "Library"`, this does not depend on Music's display language.
let mainLibraryAppleScriptReference = "library playlist 1"

/// Address a queue source in AppleScript. Only the explicit main-library
/// marker uses the class reference; ordinary playlist names stay quoted and
/// escaped, including an ordinary playlist actually named `Library`.
func appleScriptPlaylistReference(for source: String) -> String {
    source == mainLibraryQueueSource
        ? mainLibraryAppleScriptReference
        : "playlist \"\(escapeAppleScriptString(source))\""
}

/// Field delimiter for multi-field AppleScript output. Track titles can
/// legally contain `|` (the old delimiter — "Intro | Outro" shifted every
/// field after it); the ASCII unit separator cannot appear in real names.
/// Script side: `set fs to (ASCII character 31)`.
let asFieldSep: Character = "\u{001F}"

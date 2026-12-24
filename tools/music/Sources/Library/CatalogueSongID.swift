// tools/music/Sources/Library/CatalogueSongID.swift
//
// What counts as an Apple Music catalogue SONG id on the paths that can add a
// song (review round 2, B2): a song link (including an album link's `?i=`
// item), the web API's song read, the membership read, the consent and the
// retry a refusal prints. One rule everywhere: a non-empty string of ASCII
// decimal digits, at most `catalogueSongIDMaxDigits` long. Anything else is
// refused rather than guessed: it is never put in a request path, never
// counted as a membership answer and never printed as a retry.
import Foundation

/// The longest catalogue song id accepted. Today's ids are ten digits; this
/// leaves room for growth and still fits a signed 64-bit integer.
let catalogueSongIDMaxDigits = 18

/// Whether `value` is a well-formed catalogue song id (pure).
func isCatalogueSongID(_ value: String) -> Bool {
    let scalars = value.unicodeScalars
    return !scalars.isEmpty && scalars.count <= catalogueSongIDMaxDigits
        && scalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
}

/// `value` when it is a well-formed catalogue song id, else nil (pure).
func validCatalogueSongID(_ value: String?) -> String? {
    guard let value, isCatalogueSongID(value) else { return nil }
    return value
}

/// Why a catalogue song read was refused.
enum CatalogueSongIDError: Error, LocalizedError, Equatable {
    /// The id asked for is not a catalogue song id; nothing was requested.
    case malformed(String)
    /// Apple Music answered with a different song than the one asked for.
    case mismatched(requested: String, returned: String)

    var errorDescription: String? {
        switch self {
        case .malformed:
            return "That isn't an Apple Music song id, so nothing was looked up."
        case .mismatched(let requested, _):
            return "Apple Music answered with a different song than \(requested), so nothing was played or added."
        }
    }
}

/// The web API write boundary's check (review round 3, B2): every id must be
/// a well-formed catalogue song id BEFORE the consent is spent or a query or
/// body is built. A comma inside one "id" ("123,456") would otherwise become
/// two songs in `ids[songs]=…` while the consent counted one, getting past
/// `maxAddCount`. Throws `.malformed` naming the first bad id; nothing is
/// spent and nothing is sent.
func requireCatalogueSongIDs(_ ids: [String]) throws {
    if let bad = ids.first(where: { !isCatalogueSongID($0) }) {
        throw CatalogueSongIDError.malformed(bad)
    }
}

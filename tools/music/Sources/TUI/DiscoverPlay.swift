// Discover's names and its "play from here" slice.
//
// Discover makes no library playlist any more (Option B). The `__discover__ `
// name stays so the ones an earlier version made are recognised, titled and
// hidden, and are removed only by what the journal proves or on the person's
// yes (`music playlist cleanup`), never by name alone. The songs they added stay,
// because Apple exposes no authorship for a library row.
import Foundation

let discoverPlaylistPrefix = "__discover__ "

/// The separator between the transaction uuid and the display title in a
/// Discover playlist's name: "__discover__ <uuid> — <title>". Without a
/// ledger there is no title mapping stored elsewhere, so the title has to
/// live in the name itself for Now Playing to show it.
let discoverPlaylistNameSeparator = " — "

// MARK: - Play from here

/// The id list for "play from here": the container sliced from the selected
/// row to its end.
///
/// An out-of-range index returns an empty slice rather than clamping. Clamping
/// would play position 1, i.e. a DIFFERENT song than the one chosen, which is
/// the single failure the design doc refuses outright ("report and play
/// nothing"). The caller's non-empty guard turns the empty slice into a toast.
func discoverPlaySlice(catalogIDs: [String], from index: Int) -> [String] {
    guard index >= 0, index < catalogIDs.count else { return [] }
    return Array(catalogIDs[index...])
}

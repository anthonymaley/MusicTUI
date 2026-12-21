import ArgumentParser

@main
struct Music: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "music",
        abstract: "Control Apple Music from the terminal.",
        version: "3.30.0",
        subcommands: [
            // Playback
            Play.self,
            Pause.self,
            Skip.self,
            Back.self,
            Stop.self,
            Now.self,
            Seek.self,
            Shuffle.self,
            Repeat_.self,
            Love.self,
            Unlove.self,
            SyncPlays.self,
            // Speakers & Volume
            OutputCommand.self,
            Speaker.self,
            Vol.self,
            EQ.self,
            // Auth & Integrations
            Auth.self,
            Scrobble.self,
            // Catalog
            Search.self,
            Add.self,
            Remove.self,
            Playlist.self,
            Radio.self,
            // Discovery
            Discover.self,
            Similar.self,
            Suggest.self,
            NewReleases.self,
            Mix.self,
            Recent.self,
            Rotation.self,
            // Internal
            WatchContainer.self,
            RunQueue.self,
        ],
        defaultSubcommand: Now.self
    )

    // Global config — set once at process start, read-only thereafter
    static var verbose: Bool = false
    static var isJSON: Bool = false
}

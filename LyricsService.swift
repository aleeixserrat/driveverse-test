import Foundation

/// Cache-first lyrics lookup: user import → cache → LRCLIB → cache.
final class LyricsService {
    private let client: LRCLIBClient
    private let cache: LyricsCache
    private let localStore: LocalLyricsStore

    init(
        client: LRCLIBClient = LRCLIBClient(),
        cache: LyricsCache = LyricsCache(),
        localStore: LocalLyricsStore = LocalLyricsStore()
    ) {
        self.client = client
        self.cache = cache
        self.localStore = localStore
    }

    private func signature(for state: NowPlayingState) -> String {
        LyricsMatcher.signature(title: state.title, artist: state.artist, durationMs: state.durationMs)
    }

    func lyrics(for state: NowPlayingState) async throws -> LyricsFetchResult {
        let signature = signature(for: state)
        if let local = localStore.lookup(signature: signature) {
            return local
        }
        if let hit = cache.lookup(signature: signature) {
            return hit
        }
        let result = try await client.fetchLyrics(
            title: state.title, artist: state.artist,
            album: state.album, durationMs: state.durationMs
        )
        cache.store(result, signature: signature)
        return result
    }

    /// Imports (or replaces) a local lyrics file for the given track.
    func importLyrics(from url: URL, for state: NowPlayingState) throws -> LyricsFetchResult {
        try localStore.importFile(at: url, signature: signature(for: state))
    }

    func hasLocalLyrics(for state: NowPlayingState) -> Bool {
        localStore.has(signature: signature(for: state))
    }

    func removeLocalLyrics(for state: NowPlayingState) {
        localStore.remove(signature: signature(for: state))
    }

    func clearCache() {
        cache.clear()
    }
}

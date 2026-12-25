import Foundation
import Combine
import os
#if canImport(ActivityKit)
import ActivityKit
#endif

enum LyricsDisplayState: Equatable {
    case idle       // nothing playing yet
    case loading
    case synced([LRCLine])
    case plain(String)
    case instrumental
    case notFound
    case failed
}

/// Central wiring: sources → coordinator → sync engine → lyrics → UI
/// and Live Activity. (Drive Mode keep-alive is added in Phase 7.)
@MainActor
final class AppModel: ObservableObject {
    /// Single shared instance: the SwiftUI scene and the Drive Mode App
    /// Intents (which can launch the process in the background) must drive
    /// the same pipeline.
    static let shared = AppModel()

    static let pollIntervalKey = "spotifyPollInterval"
    static let sourcePinKey = "sourcePin"
    static let wordByWordKey = "wordByWordHighlighting"
    static let lyricOffsetMsKey = "lyricOffsetMs"
    static let carPlayOffsetMsKey = "carPlayOffsetMs"

    private static let log = Logger(subsystem: "com.praveetgupta.driveverse", category: "pipeline")

    // MARK: UI state

    @Published private(set) var nowPlaying: NowPlayingState?
    @Published private(set) var lyricsState: LyricsDisplayState = .idle
    @Published private(set) var position: LyricsPosition?
    @Published private(set) var appleMusicAuth: MediaAuthStatus = .unknown
    @Published private(set) var spotifyConnected = false
    @Published private(set) var spotifyNeedsReconnect = false
    @Published var errorMessage: String?
    /// ActivityKit toggles in Settings, mirrored so the Home setup card can
    /// point at anything that would freeze the lyric tile in the background.
    @Published private(set) var liveActivitiesEnabled = true
    @Published private(set) var frequentUpdatesEnabled = true
    /// True while the active audio route is the car (CarPlay / CarPlay Ultra).
    @Published private(set) var carPlayConnected = false
    /// True when the current track is being displayed from a user-imported file.
    @Published private(set) var usingImportedLyrics = false
    /// Karaoke-style word highlighting in the full-screen view, Home card and
    /// the Live Activity. When off, the Live Activity reverts to line updates.
    @Published var wordByWord = true {
        didSet {
            UserDefaults.standard.set(wordByWord, forKey: Self.wordByWordKey)
            syncLiveActivity()
        }
    }
    /// Positive values show lyrics later. CarPlay's extra delay is additive
    /// and only applied while the car audio route is connected.
    @Published var lyricOffsetMs = 0 {
        didSet {
            UserDefaults.standard.set(lyricOffsetMs, forKey: Self.lyricOffsetMsKey)
            applyTimingOffsets()
        }
    }
    @Published var carPlayOffsetMs = 0 {
        didSet {
            UserDefaults.standard.set(carPlayOffsetMs, forKey: Self.carPlayOffsetMsKey)
            applyTimingOffsets()
        }
    }
    @Published var driveMode = false {
        didSet {
#if os(iOS)
            liveActivity.holdWhilePaused = driveMode
#endif
            syncLiveActivity()
        }
    }

    var sourcePin: SourcePin {
        get { coordinator.pin }
        set {
            objectWillChange.send()
            coordinator.pin = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.sourcePinKey)
        }
    }

    // MARK: Pipeline

    let spotifyAuth: SpotifyAuth
    private let spotifySource: SpotifySource
#if os(iOS)
    private let appleSource: AppleMusicSource
    private let liveActivity = LiveActivityController()
    private let backgroundKeeper = BackgroundKeeper()
    private let carPlayMonitor = CarPlayMonitor()
#endif
    private let coordinator: NowPlayingCoordinator
    private let syncEngine = SyncEngine()
    private let lyricsService = LyricsService()

    private var cancellables: Set<AnyCancellable> = []
    private var lyricsTask: Task<Void, Never>?
    private var currentSignature: String?
    private var started = false

    init() {
        let auth = SpotifyAuth()
        spotifyAuth = auth
        let spotify = SpotifySource(tokenProvider: auth)
        spotify.activeInterval = {
            let value = UserDefaults.standard.double(forKey: Self.pollIntervalKey)
            return (3...10).contains(value) ? value : SpotifySource.defaultActiveInterval
        }
        spotifySource = spotify

        let applePublisher: AnyPublisher<NowPlayingState?, Never>
#if os(iOS)
        let apple = AppleMusicSource()
        appleSource = apple
#if DEBUG
        if DemoMode.isEnabled {
            applePublisher = Just(DemoMode.state(now: Date())).eraseToAnyPublisher()
            appleMusicAuth = .authorized
        } else {
            applePublisher = apple.statePublisher
        }
#else
        applePublisher = apple.statePublisher
#endif
#else
        applePublisher = Just<NowPlayingState?>(nil).eraseToAnyPublisher()
#endif

        let savedPin = UserDefaults.standard.string(forKey: Self.sourcePinKey)
        coordinator = NowPlayingCoordinator(
            applePublisher: applePublisher,
            spotifyPublisher: spotify.statePublisher,
            pin: savedPin.flatMap(SourcePin.init(rawValue:)) ?? .auto
        )

        wire()

#if os(iOS)
        backgroundKeeper.onIssue = { [weak self] message in
            Task { @MainActor in
                self?.errorMessage = message
                self?.driveMode = false
            }
        }
#endif

        // Property observers don't fire during init, so load persisted
        // appearance/timing preferences explicitly, then push them into the
        // pipeline once the object is fully initialized.
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.wordByWordKey) != nil {
            wordByWord = defaults.bool(forKey: Self.wordByWordKey)
        }
        lyricOffsetMs = min(3000, max(-3000, (defaults.object(forKey: Self.lyricOffsetMsKey) as? Int) ?? 0))
        carPlayOffsetMs = min(3000, max(-3000, (defaults.object(forKey: Self.carPlayOffsetMsKey) as? Int) ?? 0))
        applyTimingOffsets()
    }

    func start() {
        guard !started else { return }
        started = true
        refreshLiveActivityFlags()
#if DEBUG
        guard !DemoMode.isEnabled else {
            // Demo mode never touches the real sources — no media prompt, no
            // Spotify polling — but the sync engine still runs on the fixed track.
            syncEngine.startTicking()
            return
        }
#endif
#if os(iOS)
        appleSource.start()
#endif
        spotifySource.start()
        syncEngine.startTicking()
    }

    /// Called when the scene returns to .active: any background stretch may
    /// have left the lyric index stale (missed notifications, old anchors),
    /// so force-fresh reads from both sources; the sync engine's seek
    /// detection snaps the line immediately.
    func foregroundResync() {
        guard started else { return }
        refreshLiveActivityFlags()
#if DEBUG
        guard !DemoMode.isEnabled else { return }
#endif
#if os(iOS)
        appleSource.refresh()
#endif
        spotifySource.pollNow()
    }

    /// Settings → DriveVerse → Live Activities gates updates outside the app;
    /// read it on every foreground return so the setup card stays truthful.
    private func refreshLiveActivityFlags() {
#if os(iOS) && canImport(ActivityKit)
        let info = ActivityAuthorizationInfo()
        liveActivitiesEnabled = info.areActivitiesEnabled
        frequentUpdatesEnabled = info.frequentPushesEnabled
#endif
    }

    /// Entry point for the Start Drive Mode intent. May run with the app
    /// launched straight into the background, where the LiveActivityIntent
    /// grant is the only legal way to request an activity — so one is started
    /// immediately (a placeholder until music plays); everything after that
    /// is a plain background update.
    func startDriveSession() {
#if os(iOS)
        start()
        liveActivity.beginSession(state: nowPlaying, position: position, wordByWord: wordByWord)
        driveMode = true
        foregroundResync()
#endif
    }

    /// Entry point for the Stop Drive Mode intent (leaving the car): stop
    /// holding the session and take the tile down right away.
    func stopDriveSession() {
        driveMode = false
#if os(iOS)
        Task { await liveActivity.endNow() }
#endif
    }

    // MARK: Actions

#if os(iOS)
    func connectSpotify() async {
        do {
            try await spotifyAuth.connect()
            errorMessage = nil
        } catch SpotifyAuthError.missingClientID {
            errorMessage = "No Spotify client ID. Copy Secrets.example.plist to Secrets.plist and fill in your ID."
        } catch {
            errorMessage = "Spotify connection failed. Try again."
        }
    }
#endif

    func disconnectSpotify() {
        spotifyAuth.disconnect()
    }

    func retryLyrics() {
        guard let state = nowPlaying else { return }
        currentSignature = LyricsMatcher.signature(
            title: state.title, artist: state.artist, durationMs: state.durationMs
        )
        fetchLyrics(for: state)
    }

    /// Imports an .lrc / .ttml / .txt file from Files for the current track.
    /// Returns a user-facing error message, or nil on success. A successful
    /// import overrides LRCLIB for this track (including across launches).
    func importLyrics(from url: URL) -> String? {
        guard let state = nowPlaying else {
            return "Play a song first, then import lyrics for that track."
        }
        do {
            let result = try lyricsService.importLyrics(from: url, for: state)
            currentSignature = LyricsMatcher.signature(
                title: state.title, artist: state.artist, durationMs: state.durationMs
            )
            lyricsTask?.cancel()
            usingImportedLyrics = true
            applyLyrics(result)
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "Couldn't import that lyrics file."
        }
    }

    /// Removes the imported override for the current track and falls back to
    /// the cached/LRCLIB lookup.
    func removeImportedLyrics() {
        guard let state = nowPlaying else { return }
        lyricsService.removeLocalLyrics(for: state)
        usingImportedLyrics = false
        retryLyrics()
    }

    func clearLyricsCache() {
        lyricsService.clearCache()
    }

    // MARK: Wiring

    private func wire() {
        coordinator.statePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in self?.handle(state) }
            .store(in: &cancellables)

        syncEngine.positionSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] position in
                self?.position = position
                self?.syncLiveActivity()
            }
            .store(in: &cancellables)

        spotifyAuth.$isConnected
            .sink { [weak self] in self?.spotifyConnected = $0 }
            .store(in: &cancellables)
        spotifyAuth.$needsReconnect
            .sink { [weak self] in self?.spotifyNeedsReconnect = $0 }
            .store(in: &cancellables)

#if os(iOS)
        carPlayMonitor.$isConnected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self else { return }
                self.carPlayConnected = connected
                self.applyTimingOffsets()
            }
            .store(in: &cancellables)

#if DEBUG
        if !DemoMode.isEnabled {
            appleSource.authStatusSubject
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.appleMusicAuth = $0 }
                .store(in: &cancellables)
        }
#else
        appleSource.authStatusSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.appleMusicAuth = $0 }
            .store(in: &cancellables)
#endif
#endif
    }

    private func handle(_ state: NowPlayingState?) {
        nowPlaying = state
        syncEngine.apply(state)

        guard let state else {
            currentSignature = nil
            lyricsTask?.cancel()
            syncEngine.setLyrics([])
            lyricsState = .idle
            usingImportedLyrics = false
            return
        }

        let signature = LyricsMatcher.signature(
            title: state.title, artist: state.artist, durationMs: state.durationMs
        )
        if signature != currentSignature {
            currentSignature = signature
            fetchLyrics(for: state)
        }
        syncLiveActivity()
    }

    /// The controller's update policy dedupes the 500 ms ticks — only line
    /// changes, highlighted-word changes (when enabled), track changes and
    /// play/pause flips reach ActivityKit.
    private func syncLiveActivity() {
#if os(iOS)
        var hasSyncedLyrics = false
        if case .synced = lyricsState { hasSyncedLyrics = true }
        liveActivity.sync(
            state: nowPlaying,
            position: position,
            hasSyncedLyrics: hasSyncedLyrics,
            wordByWord: wordByWord
        )
        updateKeepAlive()
#endif
    }

    /// Recomputes the lyric offset whenever a timing preference or CarPlay's
    /// route changes, and immediately repositions the current line.
    private func applyTimingOffsets() {
        let combined = lyricOffsetMs + (carPlayConnected ? carPlayOffsetMs : 0)
        syncEngine.lyricOffsetMs = combined
        syncEngine.tick()
    }

    /// Deviation from CLAUDE.md §6 (owner's decision): Drive Mode now means
    /// "stay awake until toggled off", not "awake only while an activity is
    /// up" — pauses of any length (parking, calls, coffee stops) must survive
    /// without reopening the app, because a suspended app can neither detect
    /// the resume nor re-request the activity from the background. Battery
    /// cost stays opt-in; the CarPlay automation (README) turns Drive Mode
    /// off when leaving the car.
    private func updateKeepAlive() {
#if os(iOS)
        let shouldRun = driveMode
        if shouldRun && !backgroundKeeper.isRunning {
            do {
                try backgroundKeeper.start()
            } catch {
                driveMode = false
                errorMessage = "Drive Mode needs location access to stay alive in the background. Allow it for DriveVerse in Settings → Privacy → Location Services."
            }
        } else if !shouldRun && backgroundKeeper.isRunning {
            backgroundKeeper.stop()
        }
#endif
    }

    private func fetchLyrics(for state: NowPlayingState) {
        lyricsTask?.cancel()
        syncEngine.setLyrics([])
        lyricsState = .loading
        usingImportedLyrics = false

#if DEBUG
        if DemoMode.isEnabled {
            let lines = LRCParser.parse(DemoMode.lrc).map {
                LRCLine(timeMs: $0.timeMs, text: Transliterator.latinized($0.text))
            }
            lyricsState = .synced(lines)
            syncEngine.setLyrics(lines)
            return
        }
#endif

        let hadLocalOverride = lyricsService.hasLocalLyrics(for: state)
        lyricsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.lyricsService.lyrics(for: state)
                guard !Task.isCancelled else { return }
                self.usingImportedLyrics = hadLocalOverride
                self.applyLyrics(result)
            } catch is CancellationError {
                // superseded by a newer track — nothing to do
            } catch {
                guard !Task.isCancelled else { return }
                self.lyricsState = .failed
                Self.log.warning("lyrics fetch failed for \(state.title.prefix(12), privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Turns a fetch result into display state, parsing timed formats and
    /// romanizing without losing word-level timestamps.
    private func applyLyrics(_ result: LyricsFetchResult) {
        switch result {
        case .synced(let raw):
            let lines = latinized(LRCParser.parse(raw))
            if lines.isEmpty {
                syncEngine.setLyrics([])
                lyricsState = .notFound
            } else {
                lyricsState = .synced(lines)
                syncEngine.setLyrics(lines)
            }
        case .ttml(let raw):
            let lines = latinized(TTMLParser.parse(raw))
            if lines.isEmpty {
                syncEngine.setLyrics([])
                lyricsState = .notFound
            } else {
                lyricsState = .synced(lines)
                syncEngine.setLyrics(lines)
            }
        case .plain(let text):
            // Drop any previous track's synced lines so the Live Activity
            // doesn't keep showing timed lyrics that no longer match the UI.
            syncEngine.setLyrics([])
            lyricsState = .plain(Transliterator.latinized(text))
        case .instrumental:
            syncEngine.setLyrics([])
            lyricsState = .instrumental
        case .notFound:
            syncEngine.setLyrics([])
            lyricsState = .notFound
        }
    }

    /// Romanizes timed lines while keeping each word's timestamp. Untimed
    /// lines pass through the whole-line transform as before.
    private func latinized(_ lines: [LRCLine]) -> [LRCLine] {
        lines.map { line in
            guard !line.words.isEmpty else {
                return LRCLine(
                    timeMs: line.timeMs,
                    text: Transliterator.latinized(line.text),
                    endMs: line.endMs
                )
            }
            let timedWords = line.words.enumerated().map { index, word -> LRCWord in
                let original = word.text
                var text = Transliterator.latinized(original)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let next = index + 1 < line.words.count ? line.words[index + 1].text : ""
                if let nextFirst = next.first, !nextFirst.isWhitespace,
                   !",.!?;:%)]}…，。！？；：、）」』】》".contains(nextFirst) {
                    let last = original.last ?? " "
                    let separated = original.last?.isWhitespace == true
                        || LyricTokenizer.isCJK(last)
                        || LyricTokenizer.isCJK(nextFirst)
                        || LyricTokenizer.needsSpace(between: last, and: nextFirst)
                    if separated && !text.isEmpty { text += " " }
                }
                return LRCWord(timeMs: word.timeMs, text: text)
            }
            return LRCLine(
                timeMs: line.timeMs,
                text: timedWords.map(\.text).joined(),
                words: timedWords,
                endMs: line.endMs
            )
        }
    }
}

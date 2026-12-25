import Foundation
import Combine
#if os(iOS)
import AVFoundation
#endif

enum MusicSource: String, Codable, Equatable, CaseIterable {
    case appleMusic
    case spotify

    var displayName: String {
        switch self {
        case .appleMusic: return "Apple Music"
        case .spotify: return "Spotify"
        }
    }
}

struct NowPlayingState: Equatable {
    let title: String
    let artist: String
    let album: String?
    let durationMs: Int?
    let positionMs: Int
    let isPlaying: Bool
    let source: MusicSource
    /// When `positionMs` was observed — the sync engine extrapolates from here.
    let capturedAt: Date

    func with(isPlaying: Bool) -> NowPlayingState {
        NowPlayingState(
            title: title, artist: artist, album: album,
            durationMs: durationMs, positionMs: positionMs,
            isPlaying: isPlaying, source: source, capturedAt: capturedAt
        )
    }

    /// Same logical track (ignoring position/playback flags).
    func isSameTrack(as other: NowPlayingState) -> Bool {
        title == other.title && artist == other.artist && source == other.source
    }
}

protocol NowPlayingSource {
    var statePublisher: AnyPublisher<NowPlayingState?, Never> { get }
    func start()
    func stop()
}

#if os(iOS)
/// Observes the audio route so Settings can apply the extra CarPlay delay
/// only while the car's audio output is actually active (wireless CarPlay
/// adds a noticeable lag between the phone's clock and what passengers hear).
/// Read-only: it never changes the audio session category or interrupts
/// whatever app is playing.
final class CarPlayMonitor: ObservableObject {
    @Published private(set) var isConnected = false
    private var observer: NSObjectProtocol?

    init() {
        refresh()
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func refresh() {
        let connected = AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .carAudio
        }
        if connected != isConnected {
            isConnected = connected
        }
    }
}
#endif

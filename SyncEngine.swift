import Foundation
import Combine

struct LyricsPosition: Equatable {
    let positionMs: Int
    let lineIndex: Int?
    let currentLine: String?
    let nextLine: String?
    /// 0–1 through the current line's time window.
    let lineProgress: Double
    /// 0–1 through the whole track.
    let trackProgress: Double
    /// Word tokens for the current line, ready for karaoke rendering.
    let words: [String]
    /// Index into `words` for the word currently being sung.
    let activeWordIndex: Int?
    let isPlaying: Bool
}

/// Extrapolates playback position between source reports (Spotify only polls
/// every ~5 s) and maps the position to the current LRC line index.
/// The clock is injected so every code path is unit-testable.
final class SyncEngine {
    static let seekThresholdMs = 2000
    static let tickInterval: TimeInterval = 0.5

    var now: () -> Date
    private(set) var anchor: NowPlayingState?
    private(set) var lines: [LRCLine] = []
    let positionSubject = CurrentValueSubject<LyricsPosition?, Never>(nil)
    private var timer: AnyCancellable?
    /// Positive values show lyrics later (delay the highlight). Includes the
    /// optional CarPlay-only calibration chosen in Settings.
    var lyricOffsetMs: Int = 0

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    func setLyrics(_ lines: [LRCLine]) {
        self.lines = lines
        tick()
    }

    /// Adopts a new source report. Small deviations from the extrapolated
    /// position (≤ 2 s) are treated as polling jitter and ignored so the
    /// display doesn't stutter; anything larger is a seek and snaps.
    func apply(_ state: NowPlayingState?) {
        defer { tick() }
        guard let new = state else {
            anchor = nil
            return
        }
        if let current = anchor,
           current.isSameTrack(as: new),
           current.isPlaying == new.isPlaying,
           new.isPlaying {
            let expected = Self.extrapolatedPositionMs(anchor: current, at: new.capturedAt)
            if abs(expected - new.positionMs) <= Self.seekThresholdMs {
                return // within jitter tolerance — keep the smoother existing anchor
            }
        }
        anchor = new // new track, play/pause flip, or a real seek: snap
    }

    func startTicking() {
        timer = Timer.publish(every: Self.tickInterval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.tick() }
    }

    func stopTicking() {
        timer = nil
    }

    func tick() {
        guard let anchor else {
            positionSubject.send(nil)
            return
        }
        let raw = Self.extrapolatedPositionMs(anchor: anchor, at: now())
        let pos = max(0, raw - lyricOffsetMs)
        positionSubject.send(Self.position(
            atMs: pos, lines: lines,
            durationMs: anchor.durationMs, isPlaying: anchor.isPlaying
        ))
    }

    // MARK: - Pure helpers

    static func extrapolatedPositionMs(anchor: NowPlayingState, at date: Date) -> Int {
        guard anchor.isPlaying else { return anchor.positionMs }
        let elapsedMs = Int((date.timeIntervalSince(anchor.capturedAt) * 1000).rounded())
        let pos = max(0, anchor.positionMs + elapsedMs)
        if let duration = anchor.durationMs {
            return min(pos, duration)
        }
        return pos
    }

    /// Index of the last line with timestamp ≤ position (binary search);
    /// nil before the first line or when there are no lines.
    static func lineIndex(forPositionMs pos: Int, in lines: [LRCLine]) -> Int? {
        guard let first = lines.first, pos >= first.timeMs else { return nil }
        var lo = 0
        var hi = lines.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lines[mid].timeMs <= pos {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    static func position(atMs pos: Int, lines: [LRCLine], durationMs: Int?, isPlaying: Bool) -> LyricsPosition {
        let index = lineIndex(forPositionMs: pos, in: lines)
        let currentLine = index.map { lines[$0].text }
        let nextLine: String?
        if let index {
            nextLine = index + 1 < lines.count ? lines[index + 1].text : nil
        } else {
            nextLine = lines.first?.text
        }

        var lineProgress = 0.0
        var words: [String] = []
        var activeWordIndex: Int?
        if let index {
            let line = lines[index]
            let start = line.timeMs
            let nextStart = index + 1 < lines.count ? lines[index + 1].timeMs : nil
            let end = max(start + 1, nextStart ?? line.endMs ?? durationMs ?? (start + 5000))
            if end > start {
                lineProgress = min(1, max(0, Double(pos - start) / Double(end - start)))
            }
            let karaoke = karaoke(for: line, positionMs: pos, lineEndMs: end)
            words = karaoke.words
            activeWordIndex = karaoke.activeWordIndex
        }
        let trackProgress = durationMs.flatMap { dur in
            dur > 0 ? min(1, max(0, Double(pos) / Double(dur))) : nil
        } ?? 0

        return LyricsPosition(
            positionMs: pos, lineIndex: index,
            currentLine: currentLine, nextLine: nextLine,
            lineProgress: lineProgress, trackProgress: trackProgress,
            words: words, activeWordIndex: activeWordIndex,
            isPlaying: isPlaying
        )
    }

    /// Karaoke state for one line. Sources with real word timings (enhanced
    /// LRC / TTML) use them directly; plain LRC lines distribute the line's
    /// duration over its tokens by visible character count.
    static func karaoke(for line: LRCLine, positionMs pos: Int, lineEndMs: Int) -> (words: [String], activeWordIndex: Int?) {
        if !line.words.isEmpty {
            let words = line.words.map(\.text)
            var active: Int?
            for (index, word) in line.words.enumerated() where word.timeMs <= pos {
                active = index
            }
            return (words, active)
        }

        let tokens = LyricTokenizer.tokens(from: line.text)
        guard !tokens.isEmpty else { return ([], nil) }
        guard pos >= line.timeMs else { return (tokens, nil) }

        let start = line.timeMs
        let end = max(start + 1, lineEndMs)
        let weights = tokens.map { max(1, LyricTokenizer.visibleLength($0)) }
        let total = weights.reduce(0, +)
        let clamped = min(max(pos, start), end)
        let fraction = Double(clamped - start) / Double(end - start)
        let target = fraction * Double(total)
        var cumulative = 0.0
        var active = tokens.count - 1
        for (index, weight) in weights.enumerated() {
            if target < cumulative + Double(weight) {
                active = index
                break
            }
            cumulative += Double(weight)
        }
        if pos >= end {
            active = tokens.count - 1
        }
        return (tokens, active)
    }
}

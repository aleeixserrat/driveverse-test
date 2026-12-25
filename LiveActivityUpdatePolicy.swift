import Foundation

/// Gate for Activity.update calls: update when the current line index, the
/// highlighted word (word-by-word mode), play/pause, or the track changes —
/// never on a bare 500 ms tick with nothing new to show.
/// Pure value type so the policy is unit-testable without ActivityKit.
struct LiveActivityUpdatePolicy {
    private struct Snapshot: Equatable {
        var trackKey: String
        var lineIndex: Int?
        var wordIndex: Int?
        var isPlaying: Bool
    }

    private var last: Snapshot?

    mutating func shouldUpdate(trackKey: String, lineIndex: Int?, wordIndex: Int? = nil, isPlaying: Bool) -> Bool {
        let snapshot = Snapshot(trackKey: trackKey, lineIndex: lineIndex, wordIndex: wordIndex, isPlaying: isPlaying)
        guard snapshot != last else { return false }
        last = snapshot
        return true
    }

    /// Call after starting a fresh activity whose initial content already
    /// reflects the given state, or after ending one.
    mutating func seed(trackKey: String, lineIndex: Int?, wordIndex: Int? = nil, isPlaying: Bool) {
        last = Snapshot(trackKey: trackKey, lineIndex: lineIndex, wordIndex: wordIndex, isPlaying: isPlaying)
    }

    mutating func reset() {
        last = nil
    }
}

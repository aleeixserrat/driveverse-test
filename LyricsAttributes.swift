import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(ActivityKit) && os(iOS)
import ActivityKit

/// Shared between the app target and the widget extension.
/// Keep ContentState tiny — it is serialized on every Activity.update.
///
/// There are deliberately no fixed attributes: one activity spans a whole
/// listening session (iOS refuses Activity.request from a backgrounded app,
/// so per-track activities would vanish on every backgrounded song change).
/// Everything, including the track metadata, must be updatable.
struct LyricsAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var sourceName: String
        var currentLine: String
        var nextLine: String
        /// 0–1 progress through the whole track.
        var progress: Double
        var isPlaying: Bool
        /// Word tokens for the current line when word-by-word mode is on;
        /// empty means render `currentLine` as a plain line.
        var words: [String]
        /// Index into `words` currently being sung, if any.
        var activeWordIndex: Int?
    }
}
#endif

#if canImport(SwiftUI)
/// Karaoke-style line renderer shared by the app and the widget extension.
/// Sung words use `sungColor`, the current word uses `activeColor`, and the
/// rest use `upcomingColor`. Pass an empty `words` to fall back to plain text.
struct KaraokeText: View {
    let words: [String]
    let activeWordIndex: Int?
    var font: Font = .body
    var sungColor: Color = .white
    var activeColor: Color = Color(red: 0xA7 / 255, green: 0x8B / 255, blue: 0xFA / 255)
    var upcomingColor: Color = .white.opacity(0.45)

    init(
        words: [String],
        activeWordIndex: Int?,
        font: Font = .body,
        sungColor: Color = .white,
        activeColor: Color = Color(red: 0xA7 / 255, green: 0x8B / 255, blue: 0xFA / 255),
        upcomingColor: Color = .white.opacity(0.45)
    ) {
        self.words = words
        self.activeWordIndex = activeWordIndex
        self.font = font
        self.sungColor = sungColor
        self.activeColor = activeColor
        self.upcomingColor = upcomingColor
    }

    private var concatenated: Text {
        var result = Text("")
        for (index, word) in words.enumerated() {
            let color: Color
            if let active = activeWordIndex {
                if index < active {
                    color = sungColor
                } else if index == active {
                    color = activeColor
                } else {
                    color = upcomingColor
                }
            } else {
                color = upcomingColor
            }
            result = result + Text(word).foregroundColor(color)
        }
        return result
    }

    var body: some View {
        concatenated
            .font(font)
            .accessibilityLabel(words.joined())
    }
}
#endif

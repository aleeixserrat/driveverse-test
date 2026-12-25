import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Full-screen lyrics for passengers / parked use.
/// Display-only by design: DriveVerse observes another app's playback and
/// cannot seek, so there is no tap-to-scrub.
struct LyricsScreen: View {
    @EnvironmentObject private var model: AppModel
    @State private var showImporter = false
    @State private var importError: String?

    var body: some View {
        ZStack {
            NightBackground()
            VStack(spacing: 0) {
                // Header under the nav bar: who is playing + where it's coming
                // from. It sits outside the scroll area so lyric lines never
                // slide behind it, even at the largest text sizes.
                if let state = model.nowPlaying {
                    HStack(spacing: 8) {
                        Text(state.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        if model.usingImportedLyrics {
                            Text("Imported")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.12), in: Capsule())
                                .accessibilityLabel("Using imported lyrics")
                        }
                        SourceBadge(source: state.source)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                }
                Group {
                    switch model.lyricsState {
                    case .idle:
                        placeholder(symbol: "music.note", title: "Nothing playing",
                                    detail: "Start a song in Apple Music or Spotify.")
                    case .loading:
                        ProgressView("Finding lyrics…")
                    case .synced(let lines):
                        SyncedLyricsView(
                            lines: lines,
                            currentIndex: model.position?.lineIndex,
                            words: model.wordByWord ? (model.position?.words ?? []) : [],
                            activeWordIndex: model.wordByWord ? model.position?.activeWordIndex : nil
                        )
                    case .plain(let text):
                        PlainLyricsView(text: text)
                    case .instrumental:
                        placeholder(symbol: "pianokeys", title: "Instrumental",
                                    detail: "Sit back and enjoy.")
                    case .notFound:
                        VStack(spacing: 12) {
                            placeholder(symbol: "text.magnifyingglass", title: "No lyrics found",
                                        detail: "LRCLIB has nothing for this track. You can import an .lrc or .ttml file from the ••• menu.")
                            Button("Import Lyrics File…") { showImporter = true }
                                .buttonStyle(.borderedProminent)
                        }
                    case .failed:
                        VStack(spacing: 12) {
                            placeholder(symbol: "wifi.exclamationmark", title: "Couldn't load lyrics",
                                        detail: "Check your connection, or import a local file.")
                            Button("Try Again") { model.retryLyrics() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(model.nowPlaying?.title ?? "Lyrics")
#if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import lyrics file…", systemImage: "doc.badge.plus")
                    }
                    if model.usingImportedLyrics {
                        Button(role: .destructive) {
                            model.removeImportedLyrics()
                        } label: {
                            Label("Remove imported lyrics", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Lyrics options")
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: importTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                importError = model.importLyrics(from: url)
            case .failure:
                importError = "Couldn't open that file."
            }
        }
        .alert(
            "Couldn't import lyrics",
            isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        // The passenger view is read for minutes at a stretch.
        .onAppear {
#if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = true
#endif
        }
        .onDisappear {
#if os(iOS)
            UIApplication.shared.isIdleTimerDisabled = false
#endif
        }
    }

    /// .lrc and .ttml are dynamic types on most devices; .xml and .plainText
    /// keep the picker useful even if the system doesn't know those extensions.
    private var importTypes: [UTType] {
        var types: [UTType] = [.plainText, .xml]
        if let lrc = UTType(filenameExtension: "lrc") { types.append(lrc) }
        if let ttml = UTType(filenameExtension: "ttml") { types.append(ttml) }
        return types
    }

    private func placeholder(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title).font(.title3.bold())
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }
}

struct SyncedLyricsView: View {
    let lines: [LRCLine]
    let currentIndex: Int?
    let words: [String]
    let activeWordIndex: Int?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        lyricLine(index: index, line: line)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 160) // headroom so the current line can center
            }
            .scrollIndicators(.hidden)
            // Fade the ends into the background so clipped lines read as
            // "more song above/below", not a hard edge.
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.06),
                        .init(color: .black, location: 0.94),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .ignoresSafeArea()
            }
            .onAppear {
                // Opening mid-song must land on the current line — the
                // onChange below only fires on the NEXT change.
                if let currentIndex {
                    proxy.scrollTo(currentIndex, anchor: .center)
                }
            }
            .onChange(of: currentIndex) { _, newIndex in
                guard let newIndex else { return }
                if reduceMotion {
                    proxy.scrollTo(newIndex, anchor: .center)
                } else {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo(newIndex, anchor: .center)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func lyricLine(index: Int, line: LRCLine) -> some View {
        if index == currentIndex, !words.isEmpty {
            // Karaoke rendering: sung words are solid, the active word is
            // violet, and upcoming words stay dim. Font metrics match the
            // plain line below so layout never jumps at a line change.
            KaraokeText(
                words: words,
                activeWordIndex: activeWordIndex,
                font: .system(.title, design: .rounded, weight: .bold),
                sungColor: .white,
                activeColor: Night.softViolet,
                upcomingColor: .white.opacity(0.35)
            )
        } else {
            // Same font on every line — layout never jumps when the current
            // marker moves.
            Text(line.text)
                .font(.title.bold())
                .fontDesign(.rounded)
                .foregroundStyle(.white.opacity(index == currentIndex ? 1 : 0.35))
        }
    }
}

private struct PlainLyricsView: View {
    let text: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Label("Lyrics aren't time-synced for this track", systemImage: "clock.badge.questionmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(text)
                    .font(.title3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .scrollIndicators(.hidden)
    }
}

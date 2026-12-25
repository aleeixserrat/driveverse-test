import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct LRCWord: Equatable, Hashable {
    let timeMs: Int
    let text: String
}

struct LRCLine: Equatable, Hashable {
    let timeMs: Int
    let text: String
    /// Word-level timings when the source provides them (enhanced LRC inline
    /// tags or TTML spans). Empty means the view falls back to proportional
    /// word timing across the line.
    let words: [LRCWord]
    let endMs: Int?

    init(timeMs: Int, text: String, words: [LRCWord] = [], endMs: Int? = nil) {
        self.timeMs = timeMs
        self.text = text
        self.words = words
        self.endMs = endMs
    }
}

/// Shared word tokenization for karaoke-style highlighting.
/// Tokens contain their trailing space where one is needed, so joining the
/// tokens reproduces the displayed line. CJK text is split per character.
enum LyricTokenizer {
    static func tokens(from text: String) -> [String] {
        var tokens: [String] = []
        var buffer = ""

        func flush() {
            guard !buffer.isEmpty else { return }
            tokens.append(buffer)
            buffer = ""
        }

        for character in text {
            if character.isWhitespace {
                if !buffer.isEmpty {
                    buffer.append(" ")
                    flush()
                } else if let last = tokens.last, last.last?.isWhitespace == false {
                    tokens[tokens.count - 1].append(" ")
                }
            } else if isCJK(character) {
                flush()
                tokens.append(String(character))
            } else {
                buffer.append(character)
            }
        }
        flush()
        return tokens
    }

    /// Count of visible characters, used to distribute an untimed line's
    /// duration across its words. Whitespace doesn't steal time.
    static func visibleLength(_ token: String) -> Int {
        token.reduce(0) { $0 + ($1.isWhitespace ? 0 : 1) }
    }

    static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x30FF,   // Hiragana + Katakana
             0x3400...0x4DBF,   // CJK Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xAC00...0xD7AF,   // Hangul syllables
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0x20000...0x2FA1F: // CJK Extensions B–F + Compatibility Supplement
            return true
        default:
            return false
        }
    }

    /// Whether a space should be inserted between two adjacent timed chunks.
    static func needsSpace(between left: Character, and right: Character) -> Bool {
        if left.isWhitespace || right.isWhitespace { return false }
        if isCJK(left) || isCJK(right) { return false }
        if ",.!?;:%)]}…，。！？；：、）」』】》".contains(right) { return false }
        if "([{“‘（「『【《".contains(left) { return false }
        if right == "'" || right == "’" { return false }
        return true
    }

    /// Trims chunks, drops empties, and makes sure the joined tokens read
    /// naturally. Timestamps are left untouched.
    static func spaced(_ tokens: [(timeMs: Int?, text: String)]) -> [(timeMs: Int?, text: String)] {
        var result: [(timeMs: Int?, text: String)] = []
        for token in tokens {
            let trimmed = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            result.append((token.timeMs, trimmed))
        }
        guard result.count > 1 else { return result }
        for index in 0..<(result.count - 1) {
            guard let left = result[index].text.last,
                  let right = result[index + 1].text.first else { continue }
            if needsSpace(between: left, and: right) {
                result[index].text.append(" ")
            }
        }
        return result
    }
}

/// Pure LRC parser. No I/O, no state — heavily unit-tested.
enum LRCParser {
    /// Parses LRC text into time-sorted, non-empty lyric lines.
    ///
    /// Supports multiple timestamp tags per line (`[00:10.00][00:45.00]Chorus`),
    /// `[mm:ss]`, `[mm:ss.x]`–`[mm:ss.xxx]`, and `[mm:ss:xx]` timestamps, and the
    /// `[offset:±ms]` tag (positive offset shifts lyrics earlier, per LRC
    /// convention). Metadata tags (`[ar:]`, `[ti:]`, `[al:]`, …) are ignored.
    ///
    /// Enhanced LRC inline word tags (`<mm:ss.xx>`) are extracted into
    /// `LRCLine.words`; plain lines keep `words == []`.
    static func parse(_ raw: String) -> [LRCLine] {
        var offsetMs = 0
        var entries: [LRCLine] = []

        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[") else { continue }

            var times: [Int] = []
            var rest = Substring(line)
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                rest = rest[rest.index(after: close)...]
                if let ms = timestampMs(tag) {
                    times.append(ms)
                } else if let offset = offsetValue(tag) {
                    offsetMs = offset
                }
                // else: metadata tag — ignore
            }

            let body = rest.trimmingCharacters(in: .whitespaces)
            guard !times.isEmpty, !body.isEmpty else { continue }
            let baseLineTime = times[0]
            let parsedWords = inlineWords(in: body, defaultStartMs: baseLineTime)

            if parsedWords.isEmpty {
                for time in times {
                    entries.append(LRCLine(timeMs: max(0, time - offsetMs), text: body))
                }
            } else {
                for time in times {
                    let shift = time - baseLineTime
                    let words = parsedWords.map {
                        LRCWord(timeMs: max(0, $0.timeMs + shift - offsetMs), text: $0.text)
                    }
                    let text = words.map(\.text).joined().trimmingCharacters(in: .whitespaces)
                    guard !text.isEmpty else { continue }
                    entries.append(LRCLine(
                        timeMs: max(0, time - offsetMs),
                        text: text,
                        words: words
                    ))
                }
            }
        }

        return entries.sorted { $0.timeMs < $1.timeMs }
    }

    /// Extracts `<mm:ss.xx>` word timestamps from an enhanced LRC line.
    /// Non-timestamp angle-bracket tags (for example `<b>`) are ignored.
    private static func inlineWords(in body: String, defaultStartMs: Int) -> [LRCWord] {
        guard body.contains("<") else { return [] }

        var raw: [(timeMs: Int?, text: String)] = []
        var currentTime: Int?
        var buffer = ""

        func finishChunk() {
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = ""
            guard !trimmed.isEmpty else { return }
            raw.append((timeMs: Optional(currentTime ?? defaultStartMs), text: trimmed))
        }

        var index = body.startIndex
        while index < body.endIndex {
            if body[index] == "<", let close = body[index...].firstIndex(of: ">") {
                if let time = timestampMs(body[body.index(after: index)..<close]) {
                    finishChunk()
                    currentTime = time
                }
                // Unknown inline markup is dropped without breaking the text.
                index = body.index(after: close)
            } else {
                buffer.append(body[index])
                index = body.index(after: index)
            }
        }
        finishChunk()

        guard !raw.isEmpty else { return [] }
        return LyricTokenizer.spaced(raw).map {
            LRCWord(timeMs: $0.timeMs ?? defaultStartMs, text: $0.text)
        }
    }

    /// `mm:ss`, `mm:ss.frac` (1–3 digits), or `mm:ss:frac`. Returns nil for
    /// anything else, which is how metadata tags are filtered out.
    private static func timestampMs(_ tag: Substring) -> Int? {
        let comps = tag.split(separator: ":")
        guard comps.count == 2 || comps.count == 3, let minutes = Int(comps[0]) else { return nil }

        var secondsPart = comps[1]
        var fracPart: Substring? = comps.count == 3 ? comps[2] : nil
        if fracPart == nil, let dot = secondsPart.firstIndex(of: ".") {
            fracPart = secondsPart[secondsPart.index(after: dot)...]
            secondsPart = secondsPart[..<dot]
        }
        guard let seconds = Int(secondsPart), minutes >= 0, (0..<60).contains(seconds) else { return nil }

        var fracMs = 0
        if let frac = fracPart, !frac.isEmpty {
            let digits = frac.prefix(3)
            guard let value = Int(digits) else { return nil }
            switch digits.count {
            case 1: fracMs = value * 100
            case 2: fracMs = value * 10
            default: fracMs = value
            }
        }
        return (minutes * 60 + seconds) * 1000 + fracMs
    }

    private static func offsetValue(_ tag: Substring) -> Int? {
        let lower = tag.lowercased()
        guard lower.hasPrefix("offset:") else { return nil }
        return Int(lower.dropFirst("offset:".count).trimmingCharacters(in: .whitespaces))
    }
}

/// Small TTML subset parser for local lyric files and providers that expose
/// word-timed lyrics:
///
///     <p begin="00:00:10.000" end="00:00:13.000">
///       <span begin="00:00:10.000">Hello</span>
///       <span begin="00:00:11.000">world</span>
///     </p>
///
/// Paragraphs without spans become line-timed lyrics; spans with `begin`
/// become word-timed lyrics. Clock values may be seconds (`13.5`, `13.5s`),
/// `mm:ss(.fff)`, or `hh:mm:ss(.fff)`.
enum TTMLParser {
    static func parse(_ xml: String) -> [LRCLine] {
        parse(Data(xml.utf8))
    }

    static func parse(_ data: Data) -> [LRCLine] {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.parse()
        // A failed parse never calls parserDidEndDocument, so an unterminated
        // paragraph is dropped instead of being shown as a bogus line.
        return delegate.lines.sorted { $0.timeMs < $1.timeMs }
    }

    static func clockMs(_ raw: String) -> Int? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        value = value.replacingOccurrences(of: ",", with: ".")
        if value.hasSuffix("ms") {
            value.removeLast(2)
            guard let ms = Double(value), ms >= 0 else { return nil }
            return Int(ms.rounded())
        }
        if value.hasSuffix("s") {
            value.removeLast()
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        func seconds(_ part: Substring) -> Double? {
            guard let number = Double(part), number >= 0 else { return nil }
            return number
        }
        switch parts.count {
        case 1:
            guard let sec = seconds(parts[0]) else { return nil }
            return Int((sec * 1000).rounded())
        case 2:
            guard let minutes = seconds(parts[0]), let sec = seconds(parts[1]) else { return nil }
            return Int(((minutes * 60 + sec) * 1000).rounded())
        case 3:
            guard let hours = seconds(parts[0]),
                  let minutes = seconds(parts[1]),
                  let sec = seconds(parts[2]) else { return nil }
            return Int(((hours * 3600 + minutes * 60 + sec) * 1000).rounded())
        default:
            return nil
        }
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var lines: [LRCLine] = []

        private var inParagraph = false
        private var lineStart: Int?
        private var lineEnd: Int?
        private var lineText = ""
        private var words: [(timeMs: Int?, text: String)] = []
        private var wordStack: [(timeMs: Int?, text: String)] = []

        func parserDidEndDocument(_ parser: XMLParser) {
            flushPendingParagraph()
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            switch elementName.lowercased() {
            case "p":
                flushPendingParagraph()
                inParagraph = true
                let begin = attributeDict["begin"].flatMap(TTMLParser.clockMs)
                lineStart = begin
                if let end = attributeDict["end"].flatMap(TTMLParser.clockMs) {
                    lineEnd = end
                } else if let duration = attributeDict["dur"].flatMap(TTMLParser.clockMs) {
                    // TTML `dur` is relative to the paragraph's begin.
                    lineEnd = begin.map { $0 + duration } ?? duration
                } else {
                    lineEnd = nil
                }
                lineText = ""
                words = []
                wordStack = []
            case "span" where inParagraph:
                let time = attributeDict["begin"].flatMap(TTMLParser.clockMs)
                wordStack.append((time, ""))
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            appendText(string)
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if let string = String(data: CDATABlock, encoding: .utf8) {
                appendText(string)
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            switch elementName.lowercased() {
            case "span" where inParagraph:
                guard let completed = wordStack.popLast() else { return }
                let trimmed = completed.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    words.append((completed.timeMs, trimmed))
                }
            case "p" where inParagraph:
                flushPendingParagraph()
            default:
                break
            }
        }

        private func appendText(_ string: String) {
            guard inParagraph else { return }
            lineText += string
            if !wordStack.isEmpty {
                wordStack[wordStack.count - 1].text += string
            } else if !words.isEmpty, words[words.count - 1].timeMs == nil {
                // Plain text immediately after an untimed chunk stays part of
                // that chunk so words split across parser callbacks rejoin.
                words[words.count - 1].text += string
            } else if string.contains(where: { !$0.isWhitespace }) {
                // Mixed TTML: plain text outside a timed <span> becomes an
                // untimed word (it inherits the paragraph start or the
                // previous word's timestamp).
                words.append((nil, string))
            }
        }

        func flushPendingParagraph() {
            guard inParagraph else { return }
            defer {
                inParagraph = false
                lineStart = nil
                lineEnd = nil
                lineText = ""
                words = []
                wordStack = []
            }
            guard let start = lineStart else { return }
            let startMs = max(0, start)

            if !words.isEmpty {
                let fallbackEnd = max(start + 1, lineEnd ?? (start + 5000))
                var resolved = words
                var previous: Int?
                for index in resolved.indices {
                    if let time = resolved[index].timeMs {
                        resolved[index].timeMs = max(0, time)
                        previous = resolved[index].timeMs
                    } else if let previous {
                        resolved[index].timeMs = previous
                    } else {
                        resolved[index].timeMs = startMs
                        previous = startMs
                    }
                }
                let spaced = LyricTokenizer.spaced(resolved)
                let timed = spaced.map {
                    LRCWord(timeMs: min(max(0, $0.timeMs ?? startMs), max(startMs, fallbackEnd)), text: $0.text)
                }
                let text = timed.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    lines.append(LRCLine(
                        timeMs: startMs,
                        text: text,
                        words: timed,
                        endMs: lineEnd.map { max(startMs, $0) }
                    ))
                }
            } else {
                let collapsed = lineText
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !collapsed.isEmpty {
                    lines.append(LRCLine(
                        timeMs: startMs,
                        text: collapsed,
                        endMs: lineEnd.map { max(startMs, $0) }
                    ))
                }
            }
        }
    }
}

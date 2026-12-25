import Testing
@testable import DriveVerse

@Suite struct LRCParserTests {
    @Test func basicLine() {
        let lines = LRCParser.parse("[00:12.34]Hello world")
        #expect(lines == [LRCLine(timeMs: 12_340, text: "Hello world")])
    }

    @Test func multipleTagsPerLine() {
        let lines = LRCParser.parse("""
        [00:10.00][00:45.00]Chorus line
        [00:20.00]Verse line
        """)
        #expect(lines == [
            LRCLine(timeMs: 10_000, text: "Chorus line"),
            LRCLine(timeMs: 20_000, text: "Verse line"),
            LRCLine(timeMs: 45_000, text: "Chorus line"),
        ])
    }

    @Test func positiveOffsetShiftsEarlier() {
        let lines = LRCParser.parse("""
        [offset:+1000]
        [00:10.00]Line
        """)
        #expect(lines == [LRCLine(timeMs: 9_000, text: "Line")])
    }

    @Test func negativeOffsetShiftsLater() {
        let lines = LRCParser.parse("""
        [offset:-500]
        [00:10.00]Line
        """)
        #expect(lines == [LRCLine(timeMs: 10_500, text: "Line")])
    }

    @Test func offsetClampsAtZero() {
        let lines = LRCParser.parse("""
        [offset:+5000]
        [00:03.00]Early line
        """)
        #expect(lines == [LRCLine(timeMs: 0, text: "Early line")])
    }

    @Test func outOfOrderTimestampsAreSorted() {
        let lines = LRCParser.parse("""
        [00:30.00]Third
        [00:10.00]First
        [00:20.00]Second
        """)
        #expect(lines.map(\.text) == ["First", "Second", "Third"])
        #expect(lines.map(\.timeMs) == [10_000, 20_000, 30_000])
    }

    @Test func metadataTagsIgnored() {
        let lines = LRCParser.parse("""
        [ar:Queen]
        [ti:Bohemian Rhapsody]
        [al:A Night at the Opera]
        [length:05:55]
        [by:someone]
        [00:01.00]Is this the real life
        """)
        #expect(lines == [LRCLine(timeMs: 1_000, text: "Is this the real life")])
    }

    @Test func emptyTextLinesStripped() {
        let lines = LRCParser.parse("""
        [00:05.00]
        [00:06.00]
        [00:07.00]Real text
        """)
        #expect(lines == [LRCLine(timeMs: 7_000, text: "Real text")])
    }

    @Test func fractionalDigitVariants() {
        #expect(LRCParser.parse("[01:02.5]X") == [LRCLine(timeMs: 62_500, text: "X")])
        #expect(LRCParser.parse("[01:02.50]X") == [LRCLine(timeMs: 62_500, text: "X")])
        #expect(LRCParser.parse("[01:02.500]X") == [LRCLine(timeMs: 62_500, text: "X")])
        #expect(LRCParser.parse("[01:02]X") == [LRCLine(timeMs: 62_000, text: "X")])
    }

    @Test func colonFractionSeparator() {
        #expect(LRCParser.parse("[00:10:50]X") == [LRCLine(timeMs: 10_500, text: "X")])
    }

    @Test func nonTaggedLinesIgnored() {
        let lines = LRCParser.parse("""
        Just some stray text
        [00:10.00]Actual lyric
        """)
        #expect(lines == [LRCLine(timeMs: 10_000, text: "Actual lyric")])
    }

    @Test func emptyInput() {
        #expect(LRCParser.parse("") == [])
        #expect(LRCParser.parse("[ar:Nobody]") == [])
    }

    @Test func enhancedLRCProducesWordTimings() {
        let lines = LRCParser.parse("[00:10.00]<00:10.00>Hello <00:10.80>world")
        #expect(lines.count == 1)
        #expect(lines[0].timeMs == 10_000)
        #expect(lines[0].text == "Hello world")
        #expect(lines[0].words == [
            LRCWord(timeMs: 10_000, text: "Hello "),
            LRCWord(timeMs: 10_800, text: "world"),
        ])
    }

    @Test func plainLRCLeavesWordsEmpty() {
        let lines = LRCParser.parse("[00:01.00]Hello world")
        #expect(lines[0].words.isEmpty)
    }

    @Test func enhancedLRCMultiTimestampShiftsWords() {
        let lines = LRCParser.parse("""
        [00:10.00][00:50.00]<00:10.00>Hello <00:10.80>world
        """)
        #expect(lines.count == 2)
        #expect(lines[1].timeMs == 50_000)
        #expect(lines[1].words.map(\.timeMs) == [50_000, 50_800])
    }

    @Test func enhancedLRCHonoursOffset() {
        let lines = LRCParser.parse("""
        [offset:+1000]
        [00:10.00]<00:10.00>Hello <00:10.80>world
        """)
        #expect(lines[0].timeMs == 9_000)
        #expect(lines[0].words.map(\.timeMs) == [9_000, 9_800])
    }
}

@Suite struct TTMLParserTests {
    @Test func parsesParagraphAndWordTimings() {
        let xml = """
        <tt xmlns="http://www.w3.org/ns/ttml"><body><div>
        <p begin="00:00:10.000" end="00:00:13.000"><span begin="00:00:10.000">Hello</span> <span begin="00:00:11.000">world</span></p>
        <p begin="13.5s" end="15s">Plain line</p>
        </div></body></tt>
        """
        let lines = TTMLParser.parse(xml)
        #expect(lines.count == 2)
        #expect(lines[0].timeMs == 10_000)
        #expect(lines[0].endMs == 13_000)
        #expect(lines[0].text == "Hello world")
        #expect(lines[0].words == [
            LRCWord(timeMs: 10_000, text: "Hello "),
            LRCWord(timeMs: 11_000, text: "world"),
        ])
        #expect(lines[1].timeMs == 13_500)
        #expect(lines[1].endMs == 15_000)
        #expect(lines[1].text == "Plain line")
        #expect(lines[1].words.isEmpty)
    }

    @Test func parsesClockFormats() {
        #expect(TTMLParser.clockMs("13.5") == 13_500)
        #expect(TTMLParser.clockMs("13.5s") == 13_500)
        #expect(TTMLParser.clockMs("01:02.500") == 62_500)
        #expect(TTMLParser.clockMs("01:02:03.250") == 3_723_250)
        #expect(TTMLParser.clockMs("") == nil)
    }

    @Test func durationIsRelativeToParagraphBegin() {
        let lines = TTMLParser.parse("<tt><body><p begin=\"00:00:10.000\" dur=\"5s\">Held</p></body></tt>")
        #expect(lines.count == 1)
        #expect(lines[0].endMs == 15_000)
    }

    @Test func mixedTimedAndUntimedTextIsPreserved() {
        let xml = """
        <tt><body><p begin="10s" end="13s">Hello <span begin="10.5s">world</span> again</p></body></tt>
        """
        let lines = TTMLParser.parse(xml)
        #expect(lines.count == 1)
        #expect(lines[0].text == "Hello world again")
        #expect(lines[0].words == [
            LRCWord(timeMs: 10_000, text: "Hello "),
            LRCWord(timeMs: 10_500, text: "world "),
            LRCWord(timeMs: 10_500, text: "again"),
        ])
    }

    @Test func malformedXMLReturnsNoLines() {
        #expect(TTMLParser.parse("<tt><body><p begin=\"00:01.00\">unterminated").isEmpty)
    }
}

@Suite struct LyricTokenizerTests {
    @Test func splitsEnglishWordsKeepingSpaces() {
        #expect(LyricTokenizer.tokens(from: "Hello world") == ["Hello ", "world"])
        #expect(LyricTokenizer.tokens(from: "Hello world").joined() == "Hello world")
    }

    @Test func splitsCJKPerCharacter() {
        #expect(LyricTokenizer.tokens(from: "你好世界") == ["你", "好", "世", "界"])
        #expect(LyricTokenizer.tokens(from: "你好 world").joined() == "你好 world")
    }

    @Test func punctuationDoesNotGetLeadingSpace() {
        #expect(LyricTokenizer.needsSpace(between: "o", and: ",") == false)
        #expect(LyricTokenizer.needsSpace(between: "o", and: "w") == true)
        #expect(LyricTokenizer.needsSpace(between: "你", and: "w") == false)
    }
}

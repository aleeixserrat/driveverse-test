import Testing
import Foundation
@testable import DriveVerse

@Suite struct LyricsCacheTests {
    private func makeCache(now: @escaping () -> Date) -> (LyricsCache, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("driveverse-cache-\(UUID().uuidString)")
        return (LyricsCache(directory: dir, now: now), dir)
    }

    @Test func roundTrip() {
        let (cache, dir) = makeCache(now: Date.init)
        defer { try? FileManager.default.removeItem(at: dir) }

        cache.store(.synced("[00:01.00]Hi"), signature: "song|artist|40")
        #expect(cache.lookup(signature: "song|artist|40") == .synced("[00:01.00]Hi"))
        #expect(cache.lookup(signature: "other|artist|40") == nil)
    }

    @Test func allResultKindsRoundTrip() {
        let (cache, dir) = makeCache(now: Date.init)
        defer { try? FileManager.default.removeItem(at: dir) }

        for (i, result) in [LyricsFetchResult.plain("words"), .instrumental, .notFound].enumerated() {
            cache.store(result, signature: "sig-\(i)")
            #expect(cache.lookup(signature: "sig-\(i)") == result)
        }
    }

    @Test func expiresAfterThirtyDays() {
        var fakeNow = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let (cache, dir) = makeCache(now: { fakeNow })
        defer { try? FileManager.default.removeItem(at: dir) }

        cache.store(.synced("x"), signature: "sig")
        fakeNow = fakeNow.addingTimeInterval(29 * 24 * 3600)
        #expect(cache.lookup(signature: "sig") == .synced("x"))
        fakeNow = fakeNow.addingTimeInterval(2 * 24 * 3600) // day 31
        #expect(cache.lookup(signature: "sig") == nil)
    }

    @Test func notFoundExpiresAfterOneDay() {
        var fakeNow = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let (cache, dir) = makeCache(now: { fakeNow })
        defer { try? FileManager.default.removeItem(at: dir) }

        cache.store(.notFound, signature: "sig")
        fakeNow = fakeNow.addingTimeInterval(3600)
        #expect(cache.lookup(signature: "sig") == .notFound)
        fakeNow = fakeNow.addingTimeInterval(24 * 3600)
        #expect(cache.lookup(signature: "sig") == nil)
    }

    @Test func clearRemovesEverything() {
        let (cache, dir) = makeCache(now: Date.init)
        defer { try? FileManager.default.removeItem(at: dir) }

        cache.store(.synced("x"), signature: "a")
        cache.store(.plain("y"), signature: "b")
        cache.clear()
        #expect(cache.lookup(signature: "a") == nil)
        #expect(cache.lookup(signature: "b") == nil)
        // Cache still usable after clear.
        cache.store(.synced("z"), signature: "c")
        #expect(cache.lookup(signature: "c") == .synced("z"))
    }

    @Test func ttmlResultRoundTripsThroughCache() {
        let (cache, dir) = makeCache(now: Date.init)
        defer { try? FileManager.default.removeItem(at: dir) }

        cache.store(.ttml("<tt/>"), signature: "ttml")
        #expect(cache.lookup(signature: "ttml") == .ttml("<tt/>"))
    }
}

@Suite struct LocalLyricsStoreTests {
    private func makeStore() -> (LocalLyricsStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("driveverse-local-\(UUID().uuidString)")
        return (LocalLyricsStore(directory: dir), dir)
    }

    @Test func overrideRoundTripDoesNotExpire() {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        store.store(.ttml("<tt/>"), signature: "song|artist|200")
        #expect(store.has(signature: "song|artist|200"))
        #expect(store.lookup(signature: "song|artist|200") == .ttml("<tt/>"))

        store.remove(signature: "song|artist|200")
        #expect(!store.has(signature: "song|artist|200"))
        #expect(store.lookup(signature: "song|artist|200") == nil)
    }

    @Test func importClassifiesLRCAndTTMLFiles() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let lrcURL = dir.appendingPathComponent("track.lrc")
        try "[00:01.00]Hi".write(to: lrcURL, atomically: true, encoding: .utf8)
        let lrc = try store.importFile(at: lrcURL, signature: "lrc")
        #expect(lrc == .synced("[00:01.00]Hi"))

        let ttmlURL = dir.appendingPathComponent("track.ttml")
        try "<tt><body><p begin=\"1s\">Hi</p></body></tt>".write(to: ttmlURL, atomically: true, encoding: .utf8)
        let ttml = try store.importFile(at: ttmlURL, signature: "ttml")
        #expect(ttml == .ttml("<tt><body><p begin=\"1s\">Hi</p></body></tt>"))

        let txtURL = dir.appendingPathComponent("track.txt")
        try "Just words".write(to: txtURL, atomically: true, encoding: .utf8)
        let plain = try store.importFile(at: txtURL, signature: "txt")
        #expect(plain == .plain("Just words"))
    }

    @Test func emptyImportIsRejected() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("empty.lrc")
        try "   \n".write(to: url, atomically: true, encoding: .utf8)
        #expect(throws: LocalLyricsError.emptyFile) {
            _ = try store.importFile(at: url, signature: "empty")
        }
    }

    @Test func unparseableTimedImportIsRejectedAndNotStored() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let badTTML = dir.appendingPathComponent("bad.ttml")
        try "<tt><body></body></tt>".write(to: badTTML, atomically: true, encoding: .utf8)
        #expect(throws: LocalLyricsError.noLyrics) {
            _ = try store.importFile(at: badTTML, signature: "bad-ttml")
        }
        #expect(!store.has(signature: "bad-ttml"))

        let badLRC = dir.appendingPathComponent("bad.lrc")
        try "not a timestamped lyric".write(to: badLRC, atomically: true, encoding: .utf8)
        #expect(throws: LocalLyricsError.noLyrics) {
            _ = try store.importFile(at: badLRC, signature: "bad-lrc")
        }
        #expect(!store.has(signature: "bad-lrc"))
    }
}

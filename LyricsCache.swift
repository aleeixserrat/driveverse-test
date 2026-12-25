import Foundation
import CryptoKit

struct CachedLyrics: Codable, Equatable {
    let result: LyricsFetchResult
    let storedAt: Date
}

/// Disk cache for lyric lookups, keyed by track signature.
/// Per CLAUDE.md §2.5: local-only, entries never served past 30 days.
/// Negative results (`notFound`) are retried after a day.
final class LyricsCache {
    static let maxAge: TimeInterval = 30 * 24 * 3600
    static let notFoundMaxAge: TimeInterval = 24 * 3600

    private let directory: URL
    private let fileManager = FileManager.default
    var now: () -> Date

    init(directory: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.directory = directory ?? FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LyricsCache", isDirectory: true)
        self.now = now
        try? fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    func lookup(signature: String) -> LyricsFetchResult? {
        let url = fileURL(for: signature)
        guard let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedLyrics.self, from: data) else {
            return nil
        }
        let age = now().timeIntervalSince(cached.storedAt)
        let limit = cached.result == .notFound ? Self.notFoundMaxAge : Self.maxAge
        guard age >= 0, age < limit else {
            try? fileManager.removeItem(at: url)
            return nil
        }
        return cached.result
    }

    func store(_ result: LyricsFetchResult, signature: String) {
        let cached = CachedLyrics(result: result, storedAt: now())
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: fileURL(for: signature), options: .atomic)
    }

    func clear() {
        try? fileManager.removeItem(at: directory)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func fileURL(for signature: String) -> URL {
        let digest = SHA256.hash(data: Data(signature.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }
}

enum LocalLyricsError: LocalizedError, Equatable {
    case emptyFile
    case unreadable
    case noLyrics

    var errorDescription: String? {
        switch self {
        case .emptyFile: return "That lyrics file is empty."
        case .unreadable: return "Couldn't read that lyrics file."
        case .noLyrics: return "That file doesn't contain timed lyrics DriveVerse can read."
        }
    }
}

/// User-imported lyric files (LRC / enhanced LRC / TTML / plain text).
/// Unlike `LyricsCache` these never expire and are not wiped by “Clear lyrics
/// cache”. A local file always wins over the cached or online LRCLIB lookup
/// for the same track signature.
final class LocalLyricsStore {
    private let directory: URL
    private let fileManager = FileManager.default

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DriveVerse/LocalLyrics", isDirectory: true)
        self.directory = base
        try? fileManager.createDirectory(at: base, withIntermediateDirectories: true)
    }

    func lookup(signature: String) -> LyricsFetchResult? {
        guard let data = try? Data(contentsOf: fileURL(for: signature)),
              let cached = try? JSONDecoder().decode(CachedLyrics.self, from: data) else {
            return nil
        }
        return cached.result
    }

    func store(_ result: LyricsFetchResult, signature: String) {
        let cached = CachedLyrics(result: result, storedAt: Date())
        guard let data = try? JSONEncoder().encode(cached) else { return }
        try? data.write(to: fileURL(for: signature), options: .atomic)
    }

    func has(signature: String) -> Bool {
        fileManager.fileExists(atPath: fileURL(for: signature).path)
    }

    func remove(signature: String) {
        try? fileManager.removeItem(at: fileURL(for: signature))
    }

    /// Reads a file chosen with the system document picker and classifies it:
    /// TTML/XML → `.ttml`, timed LRC → `.synced`, everything else → `.plain`.
    func importFile(at url: URL, signature: String) throws -> LyricsFetchResult {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        guard let data = try? Data(contentsOf: url) else {
            throw LocalLyricsError.unreadable
        }
        let raw = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocalLyricsError.emptyFile }

        let ext = url.pathExtension.lowercased()
        let isTTML = ext == "ttml" || ext == "xml"
            || (trimmed.hasPrefix("<") && trimmed.lowercased().contains("<tt"))
        let isLRC = trimmed.range(
            of: #"\[\d{1,3}:\d{2}([.:]\d{1,3})?\]"#,
            options: .regularExpression
        ) != nil

        let result: LyricsFetchResult
        if isTTML {
            guard !TTMLParser.parse(raw).isEmpty else { throw LocalLyricsError.noLyrics }
            result = .ttml(raw)
        } else if ext == "lrc" || isLRC {
            guard !LRCParser.parse(raw).isEmpty else { throw LocalLyricsError.noLyrics }
            result = .synced(raw)
        } else {
            result = .plain(raw)
        }
        store(result, signature: signature)
        return result
    }

    private func fileURL(for signature: String) -> URL {
        let digest = SHA256.hash(data: Data(signature.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }
}

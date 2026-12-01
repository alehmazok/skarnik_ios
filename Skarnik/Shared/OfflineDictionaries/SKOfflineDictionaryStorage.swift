//
//  SKOfflineDictionaryStorage.swift
//  Skarnik
//

import Foundation

/// UserDefaults-backed persistence for the offline-download feature: per-dictionary resume
/// cursors and download-attempt rate-limit timestamps.
final class SKOfflineDictionaryStorage {
    static let shared = SKOfflineDictionaryStorage()

    /// Word ids (`main_word.external_id`): where a download from skarnik.app's shards resumes.
    private static let cursorsKey = "offlineDictionaryWordCursorsKey"
    /// Supabase row ids, written by versions that downloaded from Supabase (3.9.0 and earlier). They say
    /// nothing about word ids, so such an unfinished download starts over (cursor 0) and still shows as
    /// unfinished.
    private static let legacyCursorsKey = "offlineDictionaryCursorsKey"
    private static let downloadAttemptsKey = "offlineDictionaryDownloadAttemptsKey"

    private static let rateLimitWindow: TimeInterval = 5 * 60
    private static let rateLimitMaxAttempts = 4

    private let defaults: UserDefaults

    /// `defaults` is injectable so tests can use an isolated `UserDefaults` suite instead of
    /// `.standard` — the XCTest host app shares the real app's UserDefaults domain, so writing
    /// rate-limit attempt timestamps there during a test run would silently eat into the real
    /// app's download-attempt budget.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Cursor

    func cursor(for dictionary: ESKVocabularyType) -> Int64? {
        if let cursor = loadCursors(Self.cursorsKey)[dictionary.rawValue] { return cursor }
        return loadCursors(Self.legacyCursorsKey)[dictionary.rawValue] != nil ? 0 : nil
    }

    func setCursor(_ cursor: Int64, for dictionary: ESKVocabularyType) {
        var cursors = loadCursors(Self.cursorsKey)
        cursors[dictionary.rawValue] = cursor
        saveCursors(cursors, Self.cursorsKey)
        removeLegacyCursor(for: dictionary)
    }

    func clearCursor(for dictionary: ESKVocabularyType) {
        var cursors = loadCursors(Self.cursorsKey)
        cursors.removeValue(forKey: dictionary.rawValue)
        saveCursors(cursors, Self.cursorsKey)
        removeLegacyCursor(for: dictionary)
    }

    private func removeLegacyCursor(for dictionary: ESKVocabularyType) {
        var legacy = loadCursors(Self.legacyCursorsKey)
        guard legacy.removeValue(forKey: dictionary.rawValue) != nil else { return }
        saveCursors(legacy, Self.legacyCursorsKey)
    }

    private func loadCursors(_ key: String) -> [Int: Int64] {
        guard let data = defaults.object(forKey: key) as? Data,
              let cursors = try? JSONDecoder().decode([Int: Int64].self, from: data) else {
            return [:]
        }
        return cursors
    }

    private func saveCursors(_ cursors: [Int: Int64], _ key: String) {
        guard let data = try? JSONEncoder().encode(cursors) else { return }
        defaults.set(data, forKey: key)
    }

    // MARK: - Rate limiting

    /// Prunes stale attempt timestamps, then checks/records a new attempt: window 5 minutes, max
    /// 4 attempts. Always persists the pruned list, even on rejection, so stale entries don't
    /// linger. Returns whether this attempt is allowed. A rejected attempt is not itself recorded.
    func recordDownloadAttempt(now: Date = Date()) -> Bool {
        var attempts = loadAttempts().filter { now.timeIntervalSince($0) < Self.rateLimitWindow }
        guard attempts.count < Self.rateLimitMaxAttempts else {
            saveAttempts(attempts)
            return false
        }
        attempts.append(now)
        saveAttempts(attempts)
        return true
    }

    private func loadAttempts() -> [Date] {
        guard let data = defaults.object(forKey: Self.downloadAttemptsKey) as? Data,
              let attempts = try? JSONDecoder().decode([Date].self, from: data) else {
            return []
        }
        return attempts
    }

    private func saveAttempts(_ attempts: [Date]) {
        guard let data = try? JSONEncoder().encode(attempts) else { return }
        defaults.set(data, forKey: Self.downloadAttemptsKey)
    }
}

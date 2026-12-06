//
//  SKOfflineDictionaryDownloadManager.swift
//  Skarnik
//

import Foundation
import Combine

enum SKOfflineDictionaryState {
    case notDownloaded
    case downloading(done: Int, total: Int)
    case downloaded(count: Int)
    case failed(String)
}

enum SKOfflineDictionaryEffect {
    case rateLimited
}

/// App-scoped download orchestrator — a download keeps running (and `states` keeps updating) even
/// if the user navigates away from the Settings tab, since this is a singleton `ObservableObject`
/// rather than screen-owned state.
@MainActor
final class SKOfflineDictionaryDownloadManager: ObservableObject {
    static let shared = SKOfflineDictionaryDownloadManager()

    static let downloadableDictionaries: [ESKVocabularyType] = [.rus_bel, .bel_rus, .bel_definition]

    private static let maxPageAttempts = 5
    /// Longest `Retry-After` honoured per attempt, so a broken header cannot stall a download.
    private static let maxRetryAfter: TimeInterval = 30

    @Published private(set) var states: [ESKVocabularyType: SKOfflineDictionaryState] = [:]
    let effectSubject = PassthroughSubject<SKOfflineDictionaryEffect, Never>()

    private let cloudSource: any SKOfflineDictionaryCloudFetching
    private let store: SKOfflineDictionaryStore
    private let storage: SKOfflineDictionaryStorage
    private var runningTasks: [ESKVocabularyType: Task<Void, Never>] = [:]

    init(
        cloudSource: any SKOfflineDictionaryCloudFetching = SKOfflineDictionaryCloudSource(),
        store: SKOfflineDictionaryStore = .shared,
        storage: SKOfflineDictionaryStorage = .shared
    ) {
        self.cloudSource = cloudSource
        self.store = store
        self.storage = storage
    }

    /// Counts local rows per dictionary and seeds `.downloaded` state for any with data. Existing
    /// `.failed`/`.notDownloaded` state is left as-is (not reset) for a dictionary with no local
    /// data, and an in-progress download is never clobbered.
    ///
    /// A dictionary with local rows but a still-persisted cursor was interrupted mid-download
    /// (e.g. the app was killed) rather than completed — the cursor is only cleared once the fetch
    /// loop is fully exhausted (see `runDownload`). Such a dictionary must not show as `.downloaded`
    /// — that would render a checkmark for a partial word count with no way to resume, since a
    /// "Downloaded" row only offers delete. Falling back to `.notDownloaded` keeps it tappable,
    /// and `startDownload` already resumes correctly from the persisted cursor.
    func refreshDownloadedCounts() async {
        for dictionary in Self.downloadableDictionaries {
            guard runningTasks[dictionary] == nil else { continue }
            let count = await store.wordCount(langId: dictionary.rawValue)
            let isInterrupted = storage.cursor(for: dictionary) != nil
            if count > 0 && !isInterrupted {
                states[dictionary] = .downloaded(count: count)
            } else if states[dictionary] == nil {
                states[dictionary] = .notDownloaded
            }
        }
    }

    func startDownload(_ dictionary: ESKVocabularyType) {
        // Logged unconditionally, before the rate-limit check, so it fires even for rejected attempts.
        SKAnalyticsManager.logOfflineDictionaryDownloadClick(
            dictName: dictionary.analyticsName ?? "",
            dictPath: dictionary.skarnikId ?? ""
        )

        guard runningTasks[dictionary] == nil else { return }

        guard storage.recordDownloadAttempt() else {
            effectSubject.send(.rateLimited)
            return
        }

        runningTasks[dictionary] = Task { [weak self] in
            await self?.runDownload(dictionary)
        }
    }

    func delete(_ dictionary: ESKVocabularyType) async {
        runningTasks[dictionary]?.cancel()
        runningTasks[dictionary] = nil
        await store.deleteAll(langId: dictionary.rawValue)
        storage.clearCursor(for: dictionary)
        states[dictionary] = .notDownloaded
    }

    // MARK: - Private

    private func runDownload(_ dictionary: ESKVocabularyType) async {
        let langId = dictionary.rawValue
        do {
            let total = try await withRetry { try await self.cloudSource.count(for: dictionary) }
            let localCount = await store.wordCount(langId: langId)
            var startCursor = storage.cursor(for: dictionary) ?? 0

            // Stale-cursor guard: a persisted cursor with no local data means local storage was
            // wiped outside the app's own delete flow — resuming from it would silently skip words.
            if startCursor > 0 && localCount == 0 {
                storage.clearCursor(for: dictionary)
                startCursor = 0
            }

            // Fresh start always begins `done` at 0, even with stale pre-existing local rows —
            // a fresh download re-fetches from page 1 and upserts over everything, so counting
            // pre-existing rows here would double-count against `total`. Only a genuine resume
            // (persisted cursor > 0) seeds `done` from `localCount`.
            var done = startCursor > 0 ? localCount : 0
            states[dictionary] = .downloading(done: done, total: total)

            var cursor = startCursor
            while true {
                guard !Task.isCancelled else { return }
                guard let page = try await withRetry({ try await self.cloudSource.fetchPage(for: dictionary, cursor: cursor) }) else {
                    break
                }

                let words = page.rows.map {
                    SKDownloadedWord(externalId: $0.id, stress: $0.stress, translation: $0.translation, redirectTo: $0.redirect_to)
                }
                if !words.isEmpty {
                    try await store.upsert(words, langId: langId)
                }

                done += words.count
                cursor = page.cursor
                storage.setCursor(cursor, for: dictionary)
                states[dictionary] = .downloading(done: done, total: total)
            }

            guard !Task.isCancelled else { return }
            storage.clearCursor(for: dictionary)
            states[dictionary] = .downloaded(count: await store.wordCount(langId: langId))
        } catch {
            // Cancelled by `delete(_:)`, which has already set the state and cleared `runningTasks`
            // (a new download may already be running): not a failure, nothing to report.
            if Task.isCancelled || Self.isCancellation(error) { return }
            SKErrorReporting.logError(error, tag: "OfflineDictionaryDownload")
            states[dictionary] = .failed(error.localizedDescription)
        }
        runningTasks[dictionary] = nil
    }

    /// Retries a transient failure of the word count or a page up to 5 attempts with linear backoff
    /// (500ms * attemptNumber between attempts). A server that answers 503 with `Retry-After` (skarnik.app
    /// while it builds the shards) is waited for that long instead, up to `maxRetryAfter`. A `DecodingError`
    /// is a programming-error class of failure and fails immediately; a cancellation is rethrown at once.
    private func withRetry<T>(_ operation: () async throws -> T) async throws -> T {
        var lastError: Error?
        for attempt in 1...Self.maxPageAttempts {
            do {
                return try await operation()
            } catch let decodingError as DecodingError {
                throw decodingError
            } catch {
                if Task.isCancelled || Self.isCancellation(error) { throw CancellationError() }
                lastError = error
                if attempt < Self.maxPageAttempts {
                    var delay = 0.5 * Double(attempt)
                    if case SKOfflineDictionaryCloudError.serverBusy(let retryAfter) = error {
                        delay = max(delay, min(retryAfter, Self.maxRetryAfter))
                    }
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }
        throw lastError ?? SKOfflineDictionaryCloudError.invalidResponse
    }

    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}

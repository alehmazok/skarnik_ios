//
//  SKOfflineDictionaryCloudSource.swift
//  Skarnik
//

import Foundation

/// One word of an app shard (skarnik.app `encodeAppShard`): `id` is the word id (`main_word.external_id`),
/// `translation` is the raw HTML, as in `main_word`.
struct SKCloudWordRow: Decodable, Equatable {
    let id: Int64
    let stress: String?
    let translation: String
    let redirect_to: String?

    init(id: Int64, stress: String?, translation: String, redirect_to: String?) {
        self.id = id
        self.stress = stress
        self.translation = translation
        self.redirect_to = redirect_to
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int64.self, forKey: .id)
        stress = try container.decodeIfPresent(String.self, forKey: .stress)
        translation = try container.decodeIfPresent(String.self, forKey: .translation) ?? ""
        redirect_to = try container.decodeIfPresent(String.self, forKey: .redirect_to)
    }

    private enum CodingKeys: String, CodingKey {
        case id, stress, translation, redirect_to
    }
}

/// One page of a download: the words after the cursor asked for (may be empty) and the word id the next
/// page starts after.
struct SKCloudPage: Equatable {
    let rows: [SKCloudWordRow]
    let cursor: Int64
}

enum SKOfflineDictionaryCloudError: SKNetworkFailureError, Equatable {
    case invalidURL
    /// A non-2xx status, a missing dictionary, or a shard that doesn't parse or has fewer words than the
    /// manifest lists (a cut-off download): a server or network problem, retried and not reported.
    case invalidResponse
    /// 503 with `Retry-After` (seconds): skarnik.app is building the shards. Retried after that long.
    case serverBusy(retryAfter: TimeInterval)

    var isNetworkFailure: Bool { self != .invalidURL }
}

/// Abstracts the cloud reads the download manager needs, so tests can inject a mock instead of
/// hitting the network.
protocol SKOfflineDictionaryCloudFetching {
    func count(for dictionary: ESKVocabularyType) async throws -> Int
    /// The next page after the word id `cursor` (0 to start), or nil when there are no more.
    func fetchPage(for dictionary: ESKVocabularyType, cursor: Int64) async throws -> SKCloudPage?
}

/// skarnik.app's app shards (`/offline-data/apps/`): each dictionary cut into gzipped NDJSON shards of
/// 10,000 word ids, built on the server from `main_word`, so a download costs no Supabase egress
/// (skarnik.app#40). A page is one shard; URLSession unzips it.
struct SKOfflineDictionaryCloudSource: SKOfflineDictionaryCloudFetching {
    static let baseURL = URL(string: "https://skarnik.app")!
    static let manifestPath = "/offline-data/apps/manifest.json"
    static let shardSpan: Int64 = 10_000

    struct Manifest: Decodable {
        let dicts: [Entry]

        struct Entry: Decodable {
            let dict: String
            let words: Int
            let shards: [Shard]
        }

        struct Shard: Decodable, Equatable {
            let n: Int64
            let words: Int
            let path: String

            /// The last word id this shard's range can hold.
            var lastId: Int64 { (n + 1) * SKOfflineDictionaryCloudSource.shardSpan - 1 }
        }
    }

    /// Shards are up to ~1.5 MB gzipped: no URL cache (they would only push translations out of it) and a
    /// longer timeout than single translations.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 120
        return URLSession(configuration: configuration)
    }()

    func count(for dictionary: ESKVocabularyType) async throws -> Int {
        try await manifest(of: dictionary).words
    }

    func fetchPage(for dictionary: ESKVocabularyType, cursor: Int64) async throws -> SKCloudPage? {
        guard let shard = Self.nextShard(in: try await manifest(of: dictionary), after: cursor) else { return nil }
        guard let url = URL(string: shard.path, relativeTo: Self.baseURL) else {
            throw SKOfflineDictionaryCloudError.invalidURL
        }
        return try Self.page(from: try await get(url), shard: shard, after: cursor)
    }

    /// The first listed shard whose id range ends after `cursor`.
    static func nextShard(in dictionary: Manifest.Entry, after cursor: Int64) -> Manifest.Shard? {
        dictionary.shards.sorted { $0.n < $1.n }.first { $0.lastId > cursor }
    }

    /// Parses a shard body. The cursor moves to the end of the shard's range, so the next call takes the next
    /// shard; words up to `cursor` are left out (a resumed download).
    static func page(from data: Data, shard: Manifest.Shard, after cursor: Int64) throws -> SKCloudPage {
        let decoder = JSONDecoder()
        var rows: [SKCloudWordRow] = []
        do {
            for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
                rows.append(try decoder.decode(SKCloudWordRow.self, from: Data(line)))
            }
        } catch {
            throw SKOfflineDictionaryCloudError.invalidResponse
        }
        guard rows.count == shard.words else { throw SKOfflineDictionaryCloudError.invalidResponse }
        return SKCloudPage(rows: rows.filter { $0.id > cursor }.sorted { $0.id < $1.id }, cursor: shard.lastId)
    }

    private func manifest(of dictionary: ESKVocabularyType) async throws -> Manifest.Entry {
        guard let path = dictionary.skarnikId, let url = URL(string: Self.manifestPath, relativeTo: Self.baseURL) else {
            throw SKOfflineDictionaryCloudError.invalidURL
        }
        let data = try await get(url)
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              let entry = manifest.dicts.first(where: { $0.dict == path }) else {
            throw SKOfflineDictionaryCloudError.invalidResponse
        }
        return entry
    }

    private func get(_ url: URL) async throws -> Data {
        let (data, response) = try await Self.session.data(from: url)
        guard let httpResponse = response as? HTTPURLResponse else { throw SKOfflineDictionaryCloudError.invalidResponse }
        guard 200..<300 ~= httpResponse.statusCode else { throw Self.error(for: httpResponse) }
        return data
    }

    /// `.serverBusy` for a 503 with a numeric `Retry-After`, else `.invalidResponse`.
    static func error(for response: HTTPURLResponse) -> SKOfflineDictionaryCloudError {
        if response.statusCode == 503,
           let value = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)), seconds >= 0 {
            return .serverBusy(retryAfter: seconds)
        }
        return .invalidResponse
    }
}

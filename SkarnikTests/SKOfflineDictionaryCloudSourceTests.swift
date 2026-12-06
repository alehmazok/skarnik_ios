import XCTest
@testable import Skarnik

/// The parts of the skarnik.app shard download that need no network: picking the next shard and parsing one.
final class SKOfflineDictionaryCloudSourceTests: XCTestCase {

    private typealias Source = SKOfflineDictionaryCloudSource

    private let manifestJSON = """
    {"dicts":[{"dict":"belrus","words":3,"bytes":90,"shards":[
    {"n":2,"words":1,"bytes":40,"hash":"b","path":"/offline-data/apps/belrus/2.ndjson"},
    {"n":0,"words":2,"bytes":50,"hash":"a","path":"/offline-data/apps/belrus/0.ndjson"}]}]}
    """

    private func belrus() throws -> Source.Manifest.Entry {
        try JSONDecoder().decode(Source.Manifest.self, from: Data(manifestJSON.utf8)).dicts[0]
    }

    func testNextShard_followsTheCursorThroughListedShards() throws {
        let entry = try belrus()
        XCTAssertEqual(entry.words, 3)
        XCTAssertEqual(Source.nextShard(in: entry, after: 0)?.n, 0)
        XCTAssertEqual(Source.nextShard(in: entry, after: 27)?.n, 0, "Words may follow the cursor in the same shard")
        XCTAssertEqual(Source.nextShard(in: entry, after: 9_999)?.n, 2, "Shard 1 is not listed: skip it")
        XCTAssertNil(Source.nextShard(in: entry, after: 29_999))
    }

    func testPage_keepsRawHtmlAndAliasesAndMovesTheCursorToTheShardEnd() throws {
        let shard = try XCTUnwrap(Source.nextShard(in: try belrus(), after: 0))
        let body = #"""
        {"id":27,"stress":null,"translation":"","redirect_to":"/belrus/7"}
        {"id":7,"stress":"буршты́н","translation":"<font color=\"#008000\" data-word=\"x\">янтарь</font>","redirect_to":null}

        """#

        let page = try Source.page(from: Data(body.utf8), shard: shard, after: 0)

        XCTAssertEqual(page.rows, [
            SKCloudWordRow(id: 7, stress: "буршты́н", translation: ##"<font color="#008000" data-word="x">янтарь</font>"##, redirect_to: nil),
            SKCloudWordRow(id: 27, stress: nil, translation: "", redirect_to: "/belrus/7")
        ])
        XCTAssertEqual(page.cursor, 9_999)
    }

    func testPage_leavesOutWordsUpToTheCursor() throws {
        let shard = try XCTUnwrap(Source.nextShard(in: try belrus(), after: 7))
        let body = "{\"id\":7,\"translation\":\"a\"}\n{\"id\":27,\"translation\":\"b\"}\n"

        XCTAssertEqual(try Source.page(from: Data(body.utf8), shard: shard, after: 7).rows.map(\.id), [27])
    }

    func testPage_cutOffOrShortShardIsARetriedNetworkFailure() throws {
        let shard = try XCTUnwrap(Source.nextShard(in: try belrus(), after: 0))

        for body in ["{\"id\":7,\"transl", "{\"id\":7,\"translation\":\"a\"}\n"] {
            XCTAssertThrowsError(try Source.page(from: Data(body.utf8), shard: shard, after: 0)) { error in
                XCTAssertEqual(error as? SKOfflineDictionaryCloudError, .invalidResponse)
                XCTAssertTrue((error as? SKNetworkFailureError)?.isNetworkFailure == true)
            }
        }
    }

    func testError_503WithRetryAfterIsServerBusy() {
        func response(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: Source.baseURL, statusCode: status, httpVersion: nil, headerFields: headers)!
        }
        XCTAssertEqual(Source.error(for: response(503, ["Retry-After": "20"])), .serverBusy(retryAfter: 20))
        XCTAssertEqual(Source.error(for: response(503)), .invalidResponse)
        XCTAssertEqual(Source.error(for: response(503, ["Retry-After": "Wed, 21 Oct 2026 07:28:00 GMT"])), .invalidResponse)
        XCTAssertEqual(Source.error(for: response(404, ["Retry-After": "20"])), .invalidResponse)
        XCTAssertTrue(SKOfflineDictionaryCloudError.serverBusy(retryAfter: 20).isNetworkFailure)
    }
}

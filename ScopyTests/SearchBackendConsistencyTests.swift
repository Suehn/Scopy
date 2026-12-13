import XCTest
@testable import ScopyKit

@MainActor
final class SearchBackendConsistencyTests: XCTestCase {
    private var stack: RealStack!

    override func setUp() async throws {
        stack = try await RealStack.service(start: false)
    }

    override func tearDown() async throws {
        await stack?.tearDown()
        stack = nil
    }

    func testClipboardServiceProvidesEvidenceForEverySearchModeAndNoteOnlyMatches() async throws {
        let stored = try await stack.insert(
            "run command with needle here, then needle again; foo bar",
            note: "beta and remarktoken live only in this note"
        )
        try await stack.start()
        let service = stack.client

        let requests = [
            SearchRequest(query: "needle", mode: .exact, limit: 10, offset: 0),
            SearchRequest(query: "cmd", mode: .fuzzy, forceFullFuzzy: true, limit: 10, offset: 0),
            SearchRequest(query: "command beta", mode: .fuzzyPlus, forceFullFuzzy: true, limit: 10, offset: 0),
            SearchRequest(query: #"needle"#, mode: .regex, limit: 10, offset: 0),
            SearchRequest(query: "AGAIN; FOO", mode: .exact, limit: 10, offset: 0)
        ]

        for request in requests {
            let page = try await service.search(query: request)
            XCTAssertEqual(page.hits.map(\.item.id), [stored.id], "\(request.mode): \(request.query)")
            XCTAssertTrue(
                page.hits.allSatisfy { $0.matchContext != nil },
                "Every \(request.mode.rawValue) candidate must explain why it matched"
            )
        }

        let noteOnly = try await service.search(
            query: SearchRequest(query: "remarktoken", mode: .exact, limit: 10, offset: 0)
        )
        XCTAssertEqual(noteOnly.hits.first?.matchContext?.fragments.map(\.source), [.note])
    }

    func testClipboardServiceRetainsHitWithoutEvidenceWhenFuzzyMatchersDisagree() async throws {
        let problemHit = try await stack.insert("/Users/example/Cafe\u{301}.txt")
        let normalHit = try await stack.insert("/Users/example/Cafe.txt")
        try await stack.start()
        let service = stack.client

        let page = try await service.search(
            query: SearchRequest(
                query: "fe",
                mode: .fuzzy,
                forceFullFuzzy: true,
                limit: 10,
                offset: 0
            )
        )

        XCTAssertEqual(Set(page.hits.map(\.item.id)), [problemHit.id, normalHit.id])
        XCTAssertNil(page.hits.first { $0.item.id == problemHit.id }?.matchContext)
        XCTAssertNotNil(page.hits.first { $0.item.id == normalHit.id }?.matchContext)
    }

    func testPinnedChangeInvalidatesShortQueryCacheThroughClipboardService() async throws {
        let older = try await stack.insert("Apple One", lastUsedAt: Date(timeIntervalSince1970: 1))
        let newer = try await stack.insert("Apple Two", lastUsedAt: Date(timeIntervalSince1970: 2))
        try await stack.start()
        let service = stack.client

        let before = try await service.search(query: SearchRequest(query: "a", mode: .exact, limit: 50, offset: 0))
        XCTAssertEqual(before.hits.first?.item.id, newer.id)
        XCTAssertNotNil(before.hits.first?.matchContext)

        try await service.pin(itemID: older.id)

        let after = try await service.search(query: SearchRequest(query: "a", mode: .exact, limit: 50, offset: 0))
        XCTAssertEqual(after.hits.first?.item.id, older.id)
        XCTAssertNotNil(after.hits.first?.matchContext)
    }

    func testZeroWidthRegexKeepsEmptyImageCandidateExplainable() async throws {
        let image = try await stack.insert("", type: .image)
        try await stack.start()
        let service = stack.client

        let page = try await service.search(
            query: SearchRequest(query: "^", mode: .regex, limit: 10, offset: 0)
        )
        let imageHit = try XCTUnwrap(page.hits.first { $0.item.id == image.id })
        let context = try XCTUnwrap(imageHit.matchContext)

        XCTAssertTrue(context.isPositionOnly)
        XCTAssertEqual(context.fragments.map(\.text), [""])
    }
}

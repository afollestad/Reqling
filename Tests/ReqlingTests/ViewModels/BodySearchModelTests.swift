import Foundation
import Observation
import ReqlingKit
import XCTest

@testable import Reqling

@MainActor
final class BodySearchModelTests: XCTestCase {
    private func timeline(_ count: Int, id: UUID) throws -> BodySearchTarget {
        .tree(.messages(MessageTimeline(id: id, messages: try (0..<count).map { sequence in
            let json = #"{"text": "hit \#(sequence)"}"#
            return MessageTimeline.Message(
                event: GRPCMessageEvent(direction: .received, offset: 0, json: json, byteCount: 1, sequence: sequence),
                index: try JSONStructureIndex.build(Data(json.utf8))
            )
        })))
    }

    func testStepsThroughMatchesAndWrapsAround() async throws {
        let search = BodySearchModel()
        search.present()
        search.query = "hit"
        let target = try timeline(3, id: UUID())
        await search.search(in: target)
        XCTAssertEqual(search.status, "1 of 3")

        search.previous()
        XCTAssertEqual(search.status, "3 of 3")
        search.next()
        guard case .tree(let structure) = target else {
            return XCTFail("A timeline is a tree")
        }
        XCTAssertEqual(search.currentMatch(in: structure)?.path, [0, 0])
    }

    /// The view shows a new body before its search has run.
    func testMatchesShowOnlyInTheBodyTheyWereFoundIn() async throws {
        let search = BodySearchModel()
        search.present()
        search.query = "hit"
        let long = try XCTUnwrap(try TextDocument.make(Data("a longer body with a hit".utf8), language: .plainText))
        let short = try XCTUnwrap(try TextDocument.make(Data("hit".utf8), language: .plainText))
        await search.search(in: .text(long))
        XCTAssertEqual(search.matches(in: long).all, [21..<24])
        XCTAssertEqual(search.matches(in: long).current, 21..<24)

        XCTAssertEqual(search.matches(in: short).all, [])
        XCTAssertNil(search.matches(in: short).current)

        await search.search(in: .text(short))
        XCTAssertEqual(search.matches(in: short).current, 0..<3)
    }

    /// Its matches equal those of the body before it, so nothing else about the search changes.
    func testAViewIsToldOnceItsBodyHasBeenSearched() async throws {
        let search = BodySearchModel()
        search.present()
        search.query = "hit"
        let first = try XCTUnwrap(try TextDocument.make(Data("hit one".utf8), language: .plainText))
        let second = try XCTUnwrap(try TextDocument.make(Data("hit two".utf8), language: .plainText))
        await search.search(in: .text(first))
        let told = expectation(description: "The view updates")
        withObservationTracking {
            _ = search.matches(in: second)
        } onChange: {
            told.fulfill()
        }

        await search.search(in: .text(second))

        await fulfillment(of: [told], timeout: 1)
    }

    func testATreesMatchShowsOnlyInTheTreeItWasFoundIn() async throws {
        let search = BodySearchModel()
        search.present()
        search.query = "hit"
        await search.search(in: try timeline(3, id: UUID()))
        guard case .tree(let other) = try timeline(1, id: UUID()) else {
            return XCTFail("A timeline is a tree")
        }

        XCTAssertNil(search.currentMatch(in: other))
    }

    /// A streaming call's timeline grows under one identity; searching it again keeps the current match.
    func testARerunOnAGrowingTimelineKeepsTheCurrentMatch() async throws {
        let id = UUID()
        let search = BodySearchModel()
        search.present()
        search.query = "hit"
        await search.search(in: try timeline(3, id: id))
        search.next()

        await search.search(in: try timeline(5, id: id))

        XCTAssertEqual(search.status, "2 of 5")

        await search.search(in: try timeline(5, id: UUID()))
        XCTAssertEqual(search.status, "1 of 5", "another body starts over")
    }
}

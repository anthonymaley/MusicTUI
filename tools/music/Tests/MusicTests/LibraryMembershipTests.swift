// tools/music/Tests/MusicTests/LibraryMembershipTests.swift
//
// The permanent, read-only membership API (Option B plan B2). A failure is
// never "absent"; title/artist matching is never consulted.
import XCTest
@testable import music

private final class Relations: SpanDACLibraryRelationsReading {
    var answer: Result<[String: [String?]], Error>
    private(set) var asked: [[String]] = []
    init(_ answer: Result<[String: [String?]], Error>) { self.answer = answer }
    var offersAlbumCleanup: Bool { XCTFail("membership must not gate on album cleanup"); return false }
    func relations(catalogueIDs: [String]) throws -> [String: [String?]] {
        asked.append(catalogueIDs)
        return try answer.get()
    }
}

final class LibraryMembershipTests: XCTestCase {

    func testRelationsAreClassifiedByCount() {
        XCTAssertEqual(classifyLibraryRelations([]), .absent)
        XCTAssertEqual(classifyLibraryRelations(["6006281934004365952"]), .owned(alias: "6006281934004365952"))
        XCTAssertEqual(classifyLibraryRelations([nil]), .ownedUnresolved)
        XCTAssertEqual(classifyLibraryRelations(["1", "2"]), .ambiguous)
        XCTAssertEqual(classifyLibraryRelations([nil, "2"]), .ambiguous)
    }

    func testCompanionMembershipReadsRelationsWithNoCleanupGateAndDistinctIDs() {
        let relations = Relations(.success(["1": [], "2": ["9"], "3": [nil], "4": ["7", "8"]]))
        let m = CompanionLibraryMembership(relations: relations).membership(of: ["1", "2", "2", "3", "4"])
        XCTAssertEqual(relations.asked, [["1", "2", "3", "4"]])
        XCTAssertEqual(m, ["1": .absent, "2": .owned(alias: "9"), "3": .ownedUnresolved, "4": .ambiguous])
    }

    func testACompanionThatCannotAnswerIsCantCheckNeverAbsent() {
        for error in [SpanDACLibraryOpError.notOffered, .failed("socket"), .outcomeUnknown("?")] {
            let m = CompanionLibraryMembership(relations: Relations(.failure(error))).membership(of: ["1"])
            guard case .cantCheck? = m["1"] else { return XCTFail("\(error): \(m)") }
        }
        // A reply that leaves a requested id out.
        let m = CompanionLibraryMembership(relations: Relations(.success(["1": []]))).membership(of: ["1", "2"])
        XCTAssertEqual(m["1"], .absent)
        guard case .cantCheck? = m["2"] else { return XCTFail("\(m)") }
    }

    func testTheWebAPIRelationIsClassifiedAndAnythingUnreadableIsCantCheck() {
        func body(_ library: String?) -> Data {
            let relationships = library.map { #","relationships":{"library":{"data":\#($0)}}"# } ?? ""
            return Data(#"{"data":[{"id":"1","type":"songs"\#(relationships)}]}"#.utf8)
        }
        XCTAssertEqual(classifyCatalogSongLibraryRelation(data: body("[]"), status: 200), .absent)
        XCTAssertEqual(classifyCatalogSongLibraryRelation(data: body(#"[{"id":"i.abc","type":"library-songs"}]"#),
                                                          status: 200), .owned(alias: nil))
        XCTAssertEqual(classifyCatalogSongLibraryRelation(
            data: body(#"[{"id":"i.a","type":"library-songs"},{"id":"i.b","type":"library-songs"}]"#), status: 200),
                       .ambiguous)
        for (data, status) in [(body(nil), 200), (body("[]"), 401), (Data("nope".utf8), 200),
                               (Data(#"{"data":[]}"#.utf8), 200)] {
            guard case .cantCheck = classifyCatalogSongLibraryRelation(data: data, status: status) else {
                return XCTFail("\(String(decoding: data, as: UTF8.self)) \(status) must be cantCheck")
            }
        }
        XCTAssertEqual(catalogSongLibraryRelationPath(storefront: "ie", id: "1438633142"),
                       "/v1/catalog/ie/songs/1438633142?relate=library")
    }

    func testWebAPIMembershipReadsOnePathPerDistinctIDAndAThrowIsCantCheck() {
        var paths: [String] = []
        let rest = RESTLibraryMembership(storefront: "us", get: { path in
            paths.append(path)
            if path.contains("/2?") { throw URLError(.notConnectedToInternet) }
            return (Data(#"{"data":[{"id":"1","relationships":{"library":{"data":[]}}}]}"#.utf8), 200)
        })
        let m = rest.membership(of: ["1", "1", "2"])
        XCTAssertEqual(paths, ["/v1/catalog/us/songs/1?relate=library", "/v1/catalog/us/songs/2?relate=library"])
        XCTAssertEqual(m["1"], .absent)
        guard case .cantCheck? = m["2"] else { return XCTFail("\(m)") }
    }

    func testTheRealWebAPIMembershipIsAGetAndNeverAWrite() {
        let api = RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us")
        let (m, calls) = withTripwire { RESTLibraryMembership(api: api)!.membership(of: ["5"]) }
        XCTAssertEqual(calls, [.http(method: "GET", path: "/v1/catalog/us/songs/5?relate=library")])
        guard case .cantCheck? = m["5"] else { return XCTFail("\(m)") }
        XCTAssertNil(RESTLibraryMembership(api: RESTAPIBackend(developerToken: "d", userToken: nil, storefront: "us")))
    }

    func testTheSourceIsCompanionThenTheWebAPIThenNone() {
        let relations = Relations(.success(["1": []]))
        XCTAssertTrue(makeLibraryMembership(companion: relations, api: nil) is CompanionLibraryMembership)
        let api = RESTAPIBackend(developerToken: "d", userToken: "u", storefront: "us")
        XCTAssertTrue(makeLibraryMembership(companion: nil, api: api) is RESTLibraryMembership)
        let none = makeLibraryMembership(companion: nil,
                                         api: RESTAPIBackend(developerToken: "d", userToken: nil, storefront: "us"))
        XCTAssertTrue(none is UncheckableLibraryMembership)
        guard case .cantCheck? = none.membership(of: ["1"])["1"] else { return XCTFail() }
    }

    func testTheSummaryCountsDistinctSongsAndOnlyConfirmedAbsenceIsAddable() {
        let summary = LibraryMembershipSummary(ids: ["a", "b", "a", "c", "d", "e", "f"], statuses: [
            "a": .absent, "b": .owned(alias: "1"), "c": .ownedUnresolved, "d": .ambiguous,
            "e": .cantCheck("x"), "f": .absent,
        ])
        XCTAssertEqual(summary.absentIDs, ["a", "f"])
        XCTAssertEqual(summary.absentCount, 2)
        XCTAssertEqual(summary.ownedCount, 1)
        XCTAssertEqual(summary.cantCheckCount, 3)
        // An id the source left out is cantCheck, never absent.
        let gap = LibraryMembershipSummary(ids: ["x"], statuses: [:])
        XCTAssertEqual(gap.absentCount, 0)
        XCTAssertEqual(gap.cantCheckCount, 1)
    }
}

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

/// Relations that answer per batch from one table, one batch failing on
/// request; records every batch asked.
private final class BatchRelations: SpanDACLibraryRelationsReading {
    let table: [String: [String?]]
    var failBatch: Int?
    private(set) var asked: [[String]] = []
    init(_ table: [String: [String?]]) { self.table = table }
    var offersAlbumCleanup: Bool { false }
    func relations(catalogueIDs: [String]) throws -> [String: [String?]] {
        asked.append(catalogueIDs)
        XCTAssertLessThanOrEqual(catalogueIDs.count, companionMaxIDsPerCall, "over Companion's limit")
        if asked.count - 1 == failBatch { throw SpanDACLibraryOpError.failed("socket") }
        return table.filter { catalogueIDs.contains($0.key) }
    }
}

/// Companion's lookup, per batch, one batch failing on request.
private final class BatchLookup: SpanDACLibraryAdding {
    let owned: [String: String]
    var failBatch: Int?
    private(set) var asked: [[String]] = []
    init(owned: [String: String]) { self.owned = owned }
    var canAdd: Bool { true }
    func lookup(catalogueIDs: [String]) throws -> [String: String?] {
        asked.append(catalogueIDs)
        XCTAssertLessThanOrEqual(catalogueIDs.count, companionMaxIDsPerCall, "over Companion's limit")
        if asked.count - 1 == failBatch { throw SpanDACLibraryOpError.failed("socket") }
        return Dictionary(uniqueKeysWithValues: catalogueIDs.map { ($0, owned[$0]) })
    }
    func sendLibraryAdd(catalogueIDs: [String], consent: LibraryAddConsent) throws { XCTFail("a read wrote") }
    func sendEnsurePlaylist(name: String, catalogueIDs: [String],
                            consent: LibraryAddConsent) throws -> (created: Bool, id: String, alias: String?) {
        XCTFail("a read wrote"); throw SpanDACLibraryOpError.failed("no")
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

    /// Review B5: Companion takes at most 100 ids a call. 101 distinct songs
    /// go as batches of at most 50, in order, each id once.
    func testCompanionMembershipOf101SongsAsksInBatchesOfAtMost50() {
        let ids = (1...101).map { "\($0)" }
        var all: [String: [String?]] = [:]
        for id in ids { all[id] = Int(id)! % 2 == 0 ? ["a\(id)"] : [] }
        let relations = BatchRelations(all)
        let m = CompanionLibraryMembership(relations: relations).membership(of: ids + ["7", "7"])
        XCTAssertEqual(relations.asked.map(\.count), [50, 50, 1])
        XCTAssertTrue(relations.asked.allSatisfy { $0.count <= companionMaxIDsPerCall })
        XCTAssertEqual(relations.asked.flatMap { $0 }, ids, "every id once, in order")
        XCTAssertEqual(m.count, 101)
        XCTAssertEqual(m["2"], .owned(alias: "a2"))
        XCTAssertEqual(m["101"], .absent)
    }

    /// One batch failing makes only ITS songs unreadable; the others keep
    /// their answers, and none of the failed batch is ever absent.
    func testAFailedMembershipBatchMakesOnlyItsOwnSongsCantCheck() {
        let ids = (1...101).map { "\($0)" }
        let relations = BatchRelations(Dictionary(uniqueKeysWithValues: ids.map { ($0, [String?]()) }))
        relations.failBatch = 1
        let m = CompanionLibraryMembership(relations: relations).membership(of: ids)
        XCTAssertEqual(relations.asked.count, 3, "a failed batch does not stop the rest")
        for id in ids {
            let n = Int(id)!
            if (51...100).contains(n) {
                guard case .cantCheck? = m[id] else { return XCTFail("\(id): \(String(describing: m[id]))") }
            } else {
                XCTAssertEqual(m[id], .absent, id)
            }
        }
        let summary = LibraryMembershipSummary(ids: ids, statuses: m)
        XCTAssertEqual(summary.absentCount, 51)
        XCTAssertEqual(summary.cantCheckCount, 50)
    }

    /// Discover's Companion-lookup fallback, for songs the relations read
    /// could not check, goes in batches of at most 50 too; a failed batch
    /// leaves its songs `cantCheck`, and the lookup never makes a song absent.
    func testTheLookupFallbackOf101SongsGoesInBatchesAndAFailedOneStaysCantCheck() {
        let ids = (1...101).map { "\($0)" }
        let lookup = BatchLookup(owned: ["1": "11", "60": "66", "101": "111"])
        lookup.failBatch = 1
        let membership = DiscoverLibraryMembership(
            primary: UncheckableLibraryMembership(reason: "old Companion"), lookup: lookup)
        let m = membership.membership(of: ids)
        XCTAssertEqual(lookup.asked.map(\.count), [50, 50, 1])
        XCTAssertEqual(lookup.asked.flatMap { $0 }, ids)
        XCTAssertEqual(m["1"], .owned(alias: "11"))
        XCTAssertEqual(m["101"], .owned(alias: "111"))
        guard case .cantCheck? = m["60"] else { return XCTFail("a failed batch proved ownership: \(String(describing: m["60"]))") }
        guard case .cantCheck? = m["2"] else { return XCTFail("the lookup's no-alias made a song absent") }
        XCTAssertFalse(m.values.contains(.absent))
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
        func classify(_ data: Data, _ status: Int = 200, id: String = "1") -> LibraryMembershipStatus {
            classifyCatalogSongLibraryRelation(data: data, status: status, requestedID: id)
        }
        XCTAssertEqual(classify(body("[]")), .absent)
        XCTAssertEqual(classify(body(#"[{"id":"i.abc","type":"library-songs"}]"#)), .owned(alias: nil))
        XCTAssertEqual(classify(body(#"[{"id":"i.abc"}]"#)), .owned(alias: nil), "type is optional on a library item")
        XCTAssertEqual(classify(body(#"[{"id":"i.a","type":"library-songs"},{"id":"i.b","type":"library-songs"}]"#)),
                       .ambiguous)
        for (data, status) in [(body(nil), 200), (body("[]"), 401), (Data("nope".utf8), 200),
                               (Data(#"{"data":[]}"#.utf8), 200)] {
            guard case .cantCheck = classify(data, status) else {
                return XCTFail("\(String(decoding: data, as: UTF8.self)) \(status) must be cantCheck")
            }
        }
        XCTAssertEqual(catalogSongLibraryRelationPath(storefront: "ie", id: "1438633142"),
                       "/v1/catalog/ie/songs/1438633142?relate=library")
    }

    /// Review B5: the web API's answer is validated strictly. Every shape that
    /// is not exactly "this one song, with its whole library relationship" is
    /// `cantCheck`; none is guessed into absent or owned.
    func testTheWebAPIRelationRejectsEveryShapeItDidNotAskFor() {
        let shapes: [(String, String)] = [
            ("another song's id", #"{"data":[{"id":"2","type":"songs","relationships":{"library":{"data":[]}}}]}"#),
            ("no id", #"{"data":[{"type":"songs","relationships":{"library":{"data":[]}}}]}"#),
            ("not a song", #"{"data":[{"id":"1","type":"albums","relationships":{"library":{"data":[]}}}]}"#),
            ("no type", #"{"data":[{"id":"1","relationships":{"library":{"data":[]}}}]}"#),
            ("two resources", #"{"data":[{"id":"1","type":"songs","relationships":{"library":{"data":[]}}},"#
                + #"{"id":"1","type":"songs","relationships":{"library":{"data":[]}}}]}"#),
            ("a paginated relationship",
             #"{"data":[{"id":"1","type":"songs","relationships":{"library":{"data":[],"next":"/v1/x?offset=1"}}}]}"#),
            ("an errors member", #"{"errors":[{"status":"500"}],"data":[{"id":"1","type":"songs","#
                + #""relationships":{"library":{"data":[]}}}]}"#),
            ("library data not an array", #"{"data":[{"id":"1","type":"songs","relationships":{"library":{"data":{}}}}]}"#),
            ("an item that is not an object", #"{"data":[{"id":"1","type":"songs","relationships":{"library":{"data":["i.a"]}}}]}"#),
            ("an item with no id", #"{"data":[{"id":"1","type":"songs","relationships":{"library":{"data":[{"type":"library-songs"}]}}}]}"#),
            ("an item with an empty id", #"{"data":[{"id":"1","type":"songs","relationships":{"library":{"data":[{"id":""}]}}}]}"#),
            ("an item of another type", #"{"data":[{"id":"1","type":"songs","relationships":{"library":{"data":[{"id":"i.a","type":"songs"}]}}}]}"#),
            ("data not an array", #"{"data":{"id":"1","type":"songs"}}"#),
            ("not an object", #"[1,2]"#),
        ]
        for (name, json) in shapes {
            guard case .cantCheck = classifyCatalogSongLibraryRelation(data: Data(json.utf8), status: 200,
                                                                       requestedID: "1") else {
                return XCTFail("\(name) must be cantCheck")
            }
        }
    }

    func testWebAPIMembershipReadsOnePathPerDistinctIDAndAThrowIsCantCheck() {
        var paths: [String] = []
        let rest = RESTLibraryMembership(storefront: "us", get: { path in
            paths.append(path)
            if path.contains("/2?") { throw URLError(.notConnectedToInternet) }
            return (Data(#"{"data":[{"id":"1","type":"songs","relationships":{"library":{"data":[]}}}]}"#.utf8), 200)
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

    /// Review round 2, B2: a malformed id is never put in a request path; it
    /// can't be checked. A well-formed id beside it is still read.
    func testTheWebAPIMembershipNeverRequestsAMalformedID() {
        var paths: [String] = []
        let rest = RESTLibraryMembership(storefront: "us", get: { path in
            paths.append(path)
            return (Data(#"{"data":[{"id":"7","type":"songs","relationships":{"library":{"data":[]}}}]}"#.utf8), 200)
        })
        let bad = ["1/../../me/library", "7?relate=library&x", "abc", "", "\u{FF17}"]
        let m = rest.membership(of: bad + ["7"])
        XCTAssertEqual(paths, ["/v1/catalog/us/songs/7?relate=library"])
        XCTAssertEqual(m["7"], .absent)
        for id in bad {
            guard case .cantCheck? = m[id] else { return XCTFail("\(id): \(String(describing: m[id]))") }
        }
    }

    /// Review round 2, B2: the web API's membership answer for another song
    /// than the one asked for is `cantCheck`, never `absent`.
    func testAWebAPIAnswerForAnotherSongIsCantCheck() {
        let rest = RESTLibraryMembership(storefront: "us", get: { _ in
            (Data(#"{"data":[{"id":"8","type":"songs","relationships":{"library":{"data":[]}}}]}"#.utf8), 200)
        })
        guard case .cantCheck? = rest.membership(of: ["7"])["7"] else { return XCTFail() }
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

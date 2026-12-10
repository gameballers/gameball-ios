//
//  WidgetContextTests.swift
//  GameballTests
//

import XCTest
@testable import Gameball

final class WidgetContextTests: XCTestCase {

    func testValuesAreSentAsStringsSortedByKey() {
        let json = WidgetContext(["version": "3", "brand": "app_x", "is_checkout": "true"]).toJson()

        XCTAssertEqual(json, "{\"brand\":\"app_x\",\"is_checkout\":\"true\",\"version\":\"3\"}")
    }

    func testAnEmptyContextHasNoJson() {
        XCTAssertNil(WidgetContext([:]).toJson())
    }

    func testSpecialCharactersAreWrittenLikeTheWidgetWritesThem() {
        let json = WidgetContext([
            "branch": "Café Zamalek & Co",
            "path": "a/b",
            "note": "it's x=1 <y>",
            "city": "القاهرة"
        ]).toJson()

        // The widget's JSON.stringify output for the same values
        XCTAssertEqual(json,
                       "{\"branch\":\"Café Zamalek & Co\",\"city\":\"القاهرة\",\"note\":\"it's x=1 <y>\",\"path\":\"a/b\"}")
    }

    func testTheSameContextAlwaysGivesTheSameJson() {
        var built: [String: String] = [:]
        for index in 0..<20 { built["key_\(index)"] = "value_\(index)" }
        var copied: [String: String] = [:]
        for index in (0..<20).reversed() { copied["key_\(index)"] = "value_\(index)" }

        XCTAssertEqual(WidgetContext(built).toJson(), WidgetContext(copied).toJson())
    }
}

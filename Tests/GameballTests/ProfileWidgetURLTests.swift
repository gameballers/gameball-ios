//
//  ProfileWidgetURLTests.swift
//  GameballTests
//

import XCTest
@testable import Gameball

/// The URL the profile widget opens on, read the way the widget reads it.
final class ProfileWidgetURLTests: XCTestCase {

    private func profileURL(widgetContext: WidgetContext?) -> URL? {
        let viewController = GB_WEBVIEWWIDGETViewController(nibName: nil, bundle: nil)
        viewController.APIKEY = "api-key"
        viewController.customerId = "alice"
        viewController.lang = "en"
        viewController.widgetApiPrefix = "https://m.gameball.app"
        viewController.widgetContext = widgetContext?.toJson()
        return viewController.widgetURL()
    }

    /// A value as the widget reads it: form decoding, where a raw `+` is a space.
    private func widgetReads(_ name: String, in url: URL?) -> String? {
        guard let url = url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .percentEncodedQueryItems,
              let raw = items.first(where: { $0.name == name })?.value else { return nil }
        return raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }

    func testTheWidgetContextOnTheRequestReachesTheProfileUrl() {
        let url = profileURL(widgetContext: WidgetContext(["branch": "B2"]))

        XCTAssertEqual(widgetReads("context", in: url), "{\"branch\":\"B2\"}")
    }

    func testNoWidgetContextLeavesTheParameterOut() {
        XCTAssertNil(widgetReads("context", in: profileURL(widgetContext: nil)))
    }

    func testSpecialCharactersArePercentEncodedAndSurvive() {
        let url = profileURL(widgetContext: WidgetContext(["branch": "Café Zamalek & Co", "city": "القاهرة"]))

        XCTAssertEqual(widgetReads("context", in: url),
                       "{\"branch\":\"Café Zamalek & Co\",\"city\":\"القاهرة\"}")
        // A space is %20 and never +
        XCTAssertFalse(url?.absoluteString.contains("+") ?? true)
    }

    func testAnEmptyContextLeavesTheParameterOut() {
        XCTAssertNil(widgetReads("context", in: profileURL(widgetContext: WidgetContext([:]))))
    }
}

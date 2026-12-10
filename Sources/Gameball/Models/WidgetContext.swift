//
//  WidgetContext.swift
//  Gameball
//

import Foundation

/// Where the widget runs (e.g. brand, branch); the widget shows only the games and redemption options targeted at it.
public struct WidgetContext {
    let values: [String: String]

    /// - Parameter values: String keys and values, e.g. `["brand": "app_x", "branch": "B1"]`
    public init(_ values: [String: String]) {
        self.values = values
    }

    /// The context as JSON; nil when empty, so nothing is sent.
    func toJson() -> String? {
        guard !values.isEmpty else { return nil }
        // Sorted, so the same context always gives the same JSON; slashes unescaped like the widget's JSON.stringify
        guard let data = try? JSONSerialization.data(withJSONObject: values,
                                                     options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

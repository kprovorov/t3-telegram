import Foundation

/// Dates as the protocol writes them: ISO 8601 in UTC with milliseconds, `2026-12-29T20:30:58.519Z`.
enum WireDate {
    static func parse(_ text: String) -> Date? {
        (try? withFraction.parse(text)) ?? (try? withoutFraction.parse(text))
    }

    static func format(_ date: Date) -> String {
        // The style cuts milliseconds off instead of rounding, and a parsed one can be a hair below its value.
        withFraction.format(date.addingTimeInterval(0.0005))
    }

    private static let withoutFraction = Date.ISO8601FormatStyle()
    private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
}

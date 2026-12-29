import XCTest
import AgentsProtocol

final class WireDateTests: XCTestCase {
    private struct Holder: Codable, Equatable {
        let at: Date
    }

    func testDatesHaveMillisecondsOrNot() throws {
        XCTAssertEqual(try json(#"{"at":"2026-12-29T20:30:58.519Z"}"#).decode(Holder.self).at.timeIntervalSince1970, 1_798_576_258.519, accuracy: 0.0001)
        XCTAssertEqual(try json(#"{"at":"2026-12-29T20:30:58Z"}"#).decode(Holder.self).at.timeIntervalSince1970, 1_798_576_258)
        XCTAssertThrowsError(try json(#"{"at":"yesterday"}"#).decode(Holder.self))
    }

    func testEncodingGivesBackTheSameText() throws {
        for millisecond in 0 ..< 1000 {
            let value = JSONValue.object(["at": .string(String(format: "2026-12-29T20:30:58.%03dZ", millisecond))])
            XCTAssertEqual(try JSONValue(encoding: value.decode(Holder.self)), value)
        }
    }
}

import XCTest
import AgentsProtocol

final class JSONValueTests: XCTestCase {
    func testEveryKindOfValue() throws {
        XCTAssertEqual(
            try json(#" { "a" : [ 1 , -2.5, 1e3, true , false, null ] , "b" : { } , "c" : [ ] , "a\/b" : "" } "#),
            .object([
                "a": .array([.integer(1), .number(-2.5), .number(1000), .bool(true), .bool(false), .null]),
                "b": .object([:]), "c": .array([]), "a/b": "",
            ])
        )
        XCTAssertEqual(try json("9223372036854775807"), .integer(.max))
        XCTAssertEqual(try json("-0"), .integer(0))
        XCTAssertEqual(try json("9223372036854775808"), .number(9_223_372_036_854_775_808))
    }

    func testAnAddressReadsBackAsItWas() throws {
        let address = try XCTUnwrap(URL(string: "https://example.com:1/a?b=c%20d"))
        XCTAssertEqual(try JSONValue(encoding: ["a": address]).decode([String: URL].self), ["a": address])
        XCTAssertThrowsError(try JSONValue.integer(1).decode(URL.self))
    }

    func testEscapes() throws {
        XCTAssertEqual(try json(#""\"\\\/\b\f\n\r\t é 👋🏽 \u00e9 \ud83d\udc4b""#), "\"\\/\u{8}\u{c}\n\r\t é 👋🏽 é 👋")
    }

    /// JavaScript cuts text by UTF-16 units, so a title or a piece of a reply can end in half an emoji.
    func testHalfAnEmojiIsReplaced() throws {
        XCTAssertEqual(try json(#""a\ud83d""#), "a\u{fffd}")
        XCTAssertEqual(try json(#""\udc4bb""#), "\u{fffd}b")
        XCTAssertEqual(try json(#""\ud83d\u0041\ud83d\n""#), "\u{fffd}A\u{fffd}\n")
    }

    func testWhatIsNotJSONThrows() {
        for text in [
            "", " ", "{", "[", "[1", "[1,]", "[,1]", "[1 2]", "{\"a\"}", "{\"a\":}", "{\"a\":1,}", "{a:1}", "\"", "\"\\", "\"\\u12\"", "\"\\u12", "\"\\x\"",
            "\"\n\"", "01", "-", "1.", ".5", "1e", "+1", "nul", "nullx", "truE", "1 1", "[1]]", "NaN", "Infinity", "0x10",
        ] {
            XCTAssertThrowsError(try json(text), text)
        }
    }

    /// Threads other than the main one have a small stack.
    func testDeepNestingDoesNotOverflowTheStack() {
        let done = self.expectation(description: "decoded")
        let thread = Thread {
            func nested(_ depth: Int, _ open: String, _ close: String) -> String {
                String(repeating: open, count: depth) + "1" + String(repeating: close, count: depth)
            }
            for (open, close) in [("[", "]"), (#"{"a":"#, "}")] {
                XCTAssertNotNil(try? json(nested(500, open, close)))
                XCTAssertNil(try? json(nested(100_000, open, close)))
            }
            done.fulfill()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        self.wait(for: [done], timeout: 10)
    }
}

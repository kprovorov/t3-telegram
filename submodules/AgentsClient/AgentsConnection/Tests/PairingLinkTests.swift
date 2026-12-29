import XCTest
import AgentsConnection
import AgentsProtocol

final class PairingLinkTests: XCTestCase {
    private func parse(_ text: String) throws -> (url: String, code: String) {
        let link = try XCTUnwrap(PairingLink(text), text)
        return (link.address.url(path: "/").absoluteString, link.code.value)
    }

    func testReadsTheLinkThatThePairCommandPrints() throws {
        let link = try self.parse("http://192.168.1.20:3773/pair#token=ABCD2345EFGH")
        XCTAssertEqual(link.url, "http://192.168.1.20:3773/")
        XCTAssertEqual(link.code, "ABCD2345EFGH")
    }

    func testReadsTheAppLink() throws {
        let link = try self.parse("t3code://pair?pairingUrl=https%3A%2F%2Fdesk.example.ts.net%2Fpair%23token%3DABCD2345EFGH")
        XCTAssertEqual(link.url, "https://desk.example.ts.net/")
        XCTAssertEqual(link.code, "ABCD2345EFGH")
    }

    func testReadsAHostedLinkWhichNamesTheServerInAParameter() throws {
        let link = try self.parse("https://app.example.com/pair?host=http%3A%2F%2F10.0.0.5%3A3773&label=Desk#token=ABCD2345EFGH")
        XCTAssertEqual(link.url, "http://10.0.0.5:3773/")
        let withoutScheme = try self.parse("https://app.example.com/pair?host=desk.example.com#token=ABCD2345EFGH")
        XCTAssertEqual(withoutScheme.url, "https://desk.example.com/")
    }

    func testReadsACodeInTheQueryAndIgnoresSpaceAround() throws {
        let link = try self.parse(" \nhttp://10.0.0.5:3773/pair?token=ABCD2345EFGH \n")
        XCTAssertEqual(link.code, "ABCD2345EFGH")
    }

    /// A proof names the address, and the server compares it with the one it sees itself.
    func testWritesTheAddressTheWayTheServerDoes() throws {
        XCTAssertEqual(try self.parse("HTTPS://Desk.Example.com:443/pair#token=A").url, "https://desk.example.com/")
        XCTAssertEqual(try self.parse("http://desk:80/#token=A").url, "http://desk/")
        XCTAssertEqual(try self.parse("https://desk:80/#token=A").url, "https://desk:80/")
        XCTAssertEqual(try self.parse("wss://desk:9000/#token=A").url, "https://desk:9000/")
        XCTAssertEqual(try self.parse("http://[::1]:3773/pair#token=A").url, "http://[::1]:3773/")
        XCTAssertEqual(try self.parse("http://user:password@desk/pair#token=A").url, "http://desk/")
    }

    func testSaysWhetherOthersOnTheNetworkCouldRead() throws {
        for (server, isExposed) in [
            ("http://192.168.1.20:3773", true), ("http://desk", true), ("http://desk.example.ts.net", true), ("ws://100.64.0.5:3773", true),
            ("https://desk.example.com", false), ("wss://192.168.1.20:3773", false),
            // This device itself.
            ("http://localhost:3773", false), ("http://LOCALHOST", false), ("http://127.0.0.1:3773", false), ("http://127.255.0.9", false),
            ("http://[::1]:3773", false),
            // Only look like it.
            ("http://localhost.example.com", true), ("http://127.0.0.1.example.com", true), ("http://localhost%2Eexample.com", true),
            ("http://localhost@desk.example.com", true), ("http://127.0.0.1:3773@desk.example.com", true), ("http://mylocalhost", true),
            ("http://127.example.com", true), ("http://127.0.0.example", true), ("http://128.0.0.1", true), ("http://0.0.0.0", true),
            ("http://[::]", true), ("http://[::2]", true), ("http://[fe80::1]", true), ("http://[::ffff:192.168.1.20]", true),
            // Not written in the usual way, so that it may mean something else to the system.
            ("http://localhost.", true), ("http://127.1", true), ("http://2130706433", true), ("http://127.0.0.1.", true),
            ("http://127.0.0.256", true), ("http://127.0.0.01", true), ("http://0127.0.0.1", true), ("http://127.0.0.+1", true),
        ] {
            let address = try XCTUnwrap(PairingLink("\(server)/#token=A"), server).address
            XCTAssertEqual(address.isExposedToNetwork, isExposed, server)
        }
    }

    func testRefusesAnythingElse() {
        for text in [
            "", "hello", "ABCD2345EFGH", "https://example.com/", "https://example.com/#token=", "ftp://desk/#token=A", "http:///pair#token=A",
            "t3code://pair", "t3code://open?pairingUrl=http%3A%2F%2Fdesk%2F%23token%3DA", "t3code://pair?pairingUrl=nope",
            "mailto:someone@example.com#token=A",
        ] {
            XCTAssertNil(PairingLink(text), text)
        }
    }

    func testTheCodeStaysOutOfLogs() throws {
        let link = try XCTUnwrap(PairingLink("http://desk:3773/pair#token=ABCD2345EFGH"))
        XCTAssertFalse(dumped(link).contains("ABCD2345EFGH"))
    }

    func testAnAddressCanBeSaved() throws {
        let address = try XCTUnwrap(PairingLink("http://desk:3773/pair#token=A")).address
        let saved = try JSONEncoder().encode([address])
        XCTAssertEqual(String(decoding: saved, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/"), #"["http://desk:3773"]"#)
        XCTAssertEqual(try JSONDecoder().decode([ServerAddress].self, from: saved), [address])
    }
}

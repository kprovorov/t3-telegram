import XCTest
import AgentsProtocol

final class AuthTests: XCTestCase {
    private func exchange(_ name: String) throws -> (request: JSONValue, response: JSONValue) {
        let exchange = try XCTUnwrap(loadFixture("http")[name])
        return (try XCTUnwrap(exchange["request"]), try XCTUnwrap(exchange["response"]?["json"]))
    }

    func testAPairingCodeIsExchangedForAToken() throws {
        let (request, response) = try self.exchange("token")
        let body = AccessTokenRequest(.pairingCode("PAIRINGCODE2"), clientLabel: "Recorder", clientDeviceType: "mobile", clientOS: "iOS")
        XCTAssertEqual(AccessTokenRequest.path, request["path"]?.string)
        XCTAssertEqual(
            Set(body.formEncoded.split(separator: "&")),
            Set(try XCTUnwrap(request["form"]?.string).split(separator: "&"))
        )

        let token = try response.decode(AccessToken.self)
        XCTAssertEqual(token.accessToken.value, "access-token")
        XCTAssertEqual(token.tokenType.known, .bearer)
        XCTAssertEqual(token.expiresIn, 2_591_999)
        XCTAssertTrue(token.scopes.contains("orchestration:operate"))
    }

    func testFormValuesAreEscaped() {
        let body = AccessTokenRequest(.pairingCode("A&B=C"), scopes: ["orchestration:read", "access:read"], clientLabel: "Ann’s phone+")
        XCTAssertTrue(body.formEncoded.contains("subject_token=A%26B%3DC&"))
        XCTAssertTrue(body.formEncoded.contains("scope=orchestration%3Aread+access%3Aread"))
        XCTAssertTrue(body.formEncoded.contains("client_label=Ann%E2%80%99s+phone%2B"))
    }

    func testATokenIsExchangedForATicket() throws {
        let (request, response) = try self.exchange("ticket")
        XCTAssertEqual(WebSocketTicket.path, request["path"]?.string)
        let ticket = try response.decode(WebSocketTicket.self)
        XCTAssertEqual(ticket.ticket.value, "websocket-ticket")
        XCTAssertGreaterThan(ticket.expiresAt, Date(timeIntervalSince1970: 1_790_000_000))
    }

    func testAPairingCodeIsMintedForAnotherDevice() throws {
        let (request, response) = try self.exchange("pairingToken")
        XCTAssertEqual(PairingCodeRequest.path, request["path"]?.string)
        let body = PairingCodeRequest(label: "Second phone", scopes: ["orchestration:read"])
        XCTAssertEqual(try JSONValue(parsing: JSONEncoder().encode(body)), request["json"])

        let code = try response.decode(PairingCode.self)
        XCTAssertEqual(code.credential.value, "PAIRINGCODE3")
        XCTAssertEqual(code.label, "Second phone")
    }

    func testSecretsStayOutOfLogs() throws {
        let token = try self.exchange("token").response.decode(AccessToken.self)
        let ticket = try self.exchange("ticket").response.decode(WebSocketTicket.self)
        let code = try self.exchange("pairingToken").response.decode(PairingCode.self)
        let secrets: [Any] = [token, ticket, code, AccessTokenRequest(.pairingCode("PAIRINGCODE2")), AccessTokenRequest(.accessToken("access-token"))]
        for value in secrets {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] {
                XCTAssertNil(text.range(of: "access-token|websocket-ticket|PAIRINGCODE", options: .regularExpression), text)
            }
        }
    }

    func testTheServerDescribesItself() throws {
        let (request, response) = try self.exchange("environment")
        XCTAssertEqual(EnvironmentDescriptor.path, request["path"]?.string)
        let environment = try response.decode(EnvironmentDescriptor.self)
        XCTAssertEqual(environment.label, "test-machine")
        XCTAssertEqual(environment.serverVersion, "0.1.18")
        XCTAssertEqual(environment.orchestrationProtocolVersion, OrchestrationProtocol.version)
        XCTAssertEqual(environment.capabilities["pullRequests"], .bool(true))
    }

    func testRefusals() throws {
        for name in ["tokenCodeUsed", "ticketUnauthorized"] {
            let refusal = try self.exchange(name).response.decode(HTTPFailure.self)
            XCTAssertEqual(refusal.code, "auth_invalid", name)
            XCTAssertEqual(refusal.reason, "invalid_credential", name)
        }
        let incompatible = try self.exchange("protocolIncompatible").response.decode(HTTPFailure.self)
        XCTAssertEqual(incompatible.code, "orchestration_protocol_incompatible")
        XCTAssertEqual(incompatible.orchestrationProtocolVersion, 2)
    }
}

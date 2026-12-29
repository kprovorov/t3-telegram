import XCTest
import AgentsProtocol

/// Diffs, branches and the server's configuration.
final class WorkspaceTests: XCTestCase {
    private let greetingDiff = """
    diff --git a/greeting.txt b/greeting.txt
    index e965047..91713c4 100644
    --- a/greeting.txt
    +++ b/greeting.txt
    @@ -1 +1,2 @@
    -Hello
    +Hello, world
    +How are you?

    """

    func testTheDiffOfATurn() throws {
        let recording = try Recording("diffs")
        let recorded = try recording.request(GetTurnDiff.tag).payload
        let threadId = ThreadId(try XCTUnwrap(recorded["threadId"]?.string))
        XCTAssertEqual(try payload(of: GetTurnDiff(threadId: threadId, from: 1, to: 2)), recorded)

        let diff = try recording.response(to: GetTurnDiff.self)
        XCTAssertEqual(diff.diff, self.greetingDiff)
        XCTAssertEqual([diff.fromTurnCount, diff.toTurnCount], [1, 2])
        XCTAssertFalse(diff.isTruncated)
    }

    func testTheDiffOfASession() throws {
        let recording = try Recording("diffs")
        let recorded = try recording.request(GetFullThreadDiff.tag).payload
        let threadId = ThreadId(try XCTUnwrap(recorded["threadId"]?.string))
        XCTAssertEqual(try payload(of: GetFullThreadDiff(threadId: threadId, to: 2)), recorded)
        XCTAssertEqual(try recording.response(to: GetFullThreadDiff.self).diff, self.greetingDiff)
    }

    func testACutDiffSaysSo() throws {
        let diff = try json(#"{"threadId":"t","fromTurnCount":0,"toTurnCount":1,"diff":"diff --git\n\n[truncated]"}"#).decode(ThreadDiff.self)
        XCTAssertTrue(diff.isTruncated)
    }

    func testUncommittedChanges() throws {
        let recording = try Recording("diffs")
        let recorded = try recording.request(GetDiffPreview.tag).payload
        XCTAssertEqual(try payload(of: GetDiffPreview(cwd: "/sandbox/sample-project")), recorded)

        let sources = try recording.response(to: GetDiffPreview.self).sources
        XCTAssertEqual(sources.map(\.kind.known), [.workingTree, .branchRange])
        let files = try XCTUnwrap(sources.first?.files)
        XCTAssertEqual(files.map(\.path), ["farewell.txt", "greeting.txt"])
        XCTAssertEqual(files.map(\.additions), [1, 2])
        XCTAssertEqual(sources.first?.truncated, false)
        XCTAssertTrue(try XCTUnwrap(sources.first?.diff).hasSuffix(self.greetingDiff))
    }

    func testBranches() throws {
        let recording = try Recording("diffs")
        let recorded = try recording.request(ListRefs.tag).payload
        XCTAssertEqual(try payload(of: ListRefs(cwd: "/sandbox/sample-project")), recorded)

        let result = try recording.response(to: ListRefs.self)
        XCTAssertTrue(result.isRepo)
        XCTAssertEqual(result.refs.map(\.name), ["main", "feature/farewell"])
        XCTAssertEqual(result.refs.map(\.current), [true, false])
        XCTAssertNil(result.nextCursor)
    }

    func testProvidersAndTheirModels() throws {
        let recording = try Recording("server-config")
        XCTAssertEqual(try payload(of: SubscribeServerConfig()), try recording.request(SubscribeServerConfig.tag).payload)

        guard case let .snapshot(config) = try recording.items(of: SubscribeServerConfig.self).first else {
            return XCTFail("expected a snapshot")
        }
        XCTAssertEqual(config.environment.serverVersion, "0.1.18")
        let scripted = try XCTUnwrap(config.providers.first { $0.instanceId == "scriptedAgent" })
        XCTAssertEqual(scripted.displayName, "Scripted agent")
        XCTAssertEqual(scripted.status.known, .ready)
        XCTAssertFalse(scripted.models.isEmpty)
        let codex = try XCTUnwrap(config.providers.first { $0.instanceId == "codex" })
        XCTAssertFalse(codex.installed)
        XCTAssertEqual(codex.status.known, .error)
    }

    func testProviderUpdatesAndEventsNobodyAskedFor() throws {
        let provider = """
        {"instanceId":"claude","driver":"claudeAgent","enabled":true,"installed":true,"version":"9","status":"ready",
         "auth":{"status":"authenticated"},"checkedAt":"2026-12-29T20:30:58.519Z","models":[
         {"slug":"opus","name":"Opus","isCustom":false,"capabilities":{"optionDescriptors":[
          {"type":"select","id":"effort","label":"Effort","options":[{"id":"high","label":"High","isDefault":true}],"currentValue":"high"},
          {"type":"boolean","id":"fast","label":"Fast","currentValue":true},
          {"type":"dial","id":"heat","label":"Heat"}]}}]}
        """
        let update = try SubscribeServerConfig.item(from: json(#"{"version":1,"type":"providerStatuses","payload":{"providers":[\#(provider)]}}"#))
        guard case let .providers(providers) = update else { return XCTFail("got \(update)") }
        let options = try XCTUnwrap(providers.first?.models.first?.capabilities?.optionDescriptors)
        XCTAssertEqual(options.map(\.type), [.known(.select), .known(.boolean), .unknown("dial")])
        XCTAssertEqual(options.map(\.currentValue), ["high", .bool(true), nil])
        XCTAssertEqual(options.first?.options?.first?.isDefault, true)

        let other = try SubscribeServerConfig.item(from: json(#"{"version":1,"type":"settingsUpdated","payload":{}}"#))
        guard case .unknown("settingsUpdated") = other else { return XCTFail("got \(other)") }
        let unreadable = try SubscribeServerConfig.item(from: json(#"{"version":1,"type":"providerStatuses","payload":{"providers":5}}"#))
        guard case .unknown("providerStatuses") = unreadable else { return XCTFail("got \(unreadable)") }
        XCTAssertThrowsError(try SubscribeServerConfig.item(from: json(#"{"version":1,"type":"snapshot","config":{}}"#)))
    }
}

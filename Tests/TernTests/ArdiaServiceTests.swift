import XCTest
@testable import Tern

private actor ArdiaEvents: AppleEventClient {
    private var calls: [[String]] = []
    var error: Error?
    func perform(_ arguments: [String]) throws -> [String] {
        calls.append(arguments)
        if let error { throw error }
        return ["tab-id"]
    }
    func recorded() -> [[String]] { calls }
    func fail(with error: Error) { self.error = error }
}

@MainActor final class ArdiaServiceTests: XCTestCase {
    func testOpenerUsesStableProfileIDAndKeepsRetryIdentityAndURL() async throws {
        let events = ArdiaEvents()
        let opener = BrowserOpener(dia: DiaService(), ardia: ArdiaService(client: events))
        let request = IncomingURLRequest(url: URL(string: "https://example.com/a?test=%22%5C&b=a%2Bb#frag")!)
        var profile = ProfileReference(browserID: BrowserRegistry.ardiaID, directory: "p-work-17", name: "Work \" & do shell script")
        try await opener.open(request, in: .profile(profile))
        profile.name = "Renamed"
        try await opener.open(request, in: .profile(profile))
        let calls = await events.recorded()
        XCTAssertEqual(calls, Array(repeating: ["open", "p-work-17", request.id.uuidString, request.url.absoluteString], count: 2))
    }

    func testInvalidDestinationsNeverReachAutomation() async throws {
        let events = ArdiaEvents()
        let service = ArdiaService(client: events)
        for id in ["", "../escape", "incognito:w@default", "--flag", "p\"bad", "p\nbad"] {
            let profile = ProfileReference(browserID: BrowserRegistry.ardiaID, directory: id, name: "Work")
            do {
                try await service.open(IncomingURLRequest(url: URL(string: "https://example.com")!), profile: profile)
                XCTFail("Invalid profile must be rejected")
            } catch {}
        }
        let wrongBrowser = ProfileReference(browserID: "com.google.Chrome", directory: "Default", name: "Work")
        do {
            try await service.open(IncomingURLRequest(url: URL(string: "https://example.com")!), profile: wrongBrowser)
            XCTFail("Wrong browser must be rejected")
        } catch {}
        let calls = await events.recorded()
        XCTAssertTrue(calls.isEmpty)
    }

    func testAutomationFailureIsPropagatedWithoutBrowserFallback() async {
        let events = ArdiaEvents()
        await events.fail(with: TernError.message("The Ardia profile no longer exists."))
        let opener = BrowserOpener(dia: DiaService(), ardia: ArdiaService(client: events))
        do {
            try await opener.open(IncomingURLRequest(url: URL(string: "https://example.com")!), in: .profile(.init(browserID: BrowserRegistry.ardiaID, directory: "default", name: "Work")))
            XCTFail("Must not open in the default browser on profile failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The Ardia profile no longer exists.")
        }
        let calls = await events.recorded()
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(ArdiaAppleEventClient.errorMessage(-1743).contains("Automation"))
        XCTAssertTrue(ArdiaAppleEventClient.errorMessage(7104).contains("duplicate"))
    }
}

import XCTest
@testable import Tern

private actor ArdiaEvents: AppleEventClient {
    private var calls: [[String]] = []
    private var holdsDelivery = false
    private var continuation: CheckedContinuation<Void, Never>?
    var error: Error?
    func perform(_ arguments: [String]) async throws -> [String] {
        calls.append(arguments)
        if let error { throw error }
        if holdsDelivery { await withCheckedContinuation { continuation = $0 } }
        return ["tab-id"]
    }
    func recorded() -> [[String]] { calls }
    func fail(with error: Error) { self.error = error }
    func holdDelivery() { holdsDelivery = true }
    func finishDelivery() { holdsDelivery = false; continuation?.resume(); continuation = nil }
}

@MainActor final class ArdiaServiceTests: XCTestCase {
    private func waitUntil(_ predicate: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !(await predicate()) {
            if Date() >= deadline { XCTFail("Timed out waiting for Ardia delivery", file: file, line: line); return }
            await Task.yield()
        }
    }

    func testActivationWaitsForSuccessfulProfileDelivery() async throws {
        let events = ArdiaEvents()
        await events.holdDelivery()
        var activations = 0
        let service = ArdiaService(client: events, activateApplication: { activations += 1 })
        let request = IncomingURLRequest(url: URL(string: "https://example.com/a")!)
        let profile = ProfileReference(browserID: BrowserRegistry.ardiaID, directory: "default", name: "Work")
        let delivery = Task { try await service.open(request, profile: profile) }
        await waitUntil { !(await events.recorded()).isEmpty }
        XCTAssertEqual(activations, 0, "Do not bring Ardia forward before the target tab is ready")
        await events.finishDelivery()
        try await delivery.value
        XCTAssertEqual(activations, 1)
        try await service.open(request, profile: profile)
        XCTAssertEqual(activations, 2, "Retrying an existing tab should also bring Ardia forward")
    }

    func testFailedActivationStaysPendingAndRetryKeepsOriginalTabReceipt() async {
        let events = ArdiaEvents()
        var activations = 0
        let service = ArdiaService(client: events, activateApplication: {
            activations += 1
            if activations == 1 { throw TernError.message("Could not activate Ardia") }
        })
        let router = RoutingCoordinator(opener: BrowserOpener(dia: DiaService(), ardia: service))
        let destination = BrowserDestination.profile(.init(browserID: BrowserRegistry.ardiaID, directory: "default", name: "Work"))
        router.enqueue([URL(string: "https://example.com/a")!], configuration: RoutingConfiguration(fallback: destination))
        await waitUntil { !router.isDelivering && router.current?.error != nil }
        XCTAssertEqual(router.current?.error, "Could not activate Ardia")
        let originalID = router.current?.request.id.uuidString
        router.retry()
        await waitUntil { !router.isDelivering && router.current == nil }
        let calls = await events.recorded()
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.first, calls.last, "Retry must recover the same tab instead of creating a new request")
        XCTAssertEqual(calls.first?[2], originalID)
        XCTAssertEqual(activations, 2)
    }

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
        var activations = 0
        let opener = BrowserOpener(dia: DiaService(), ardia: ArdiaService(client: events, activateApplication: { activations += 1 }))
        do {
            try await opener.open(IncomingURLRequest(url: URL(string: "https://example.com")!), in: .profile(.init(browserID: BrowserRegistry.ardiaID, directory: "default", name: "Work")))
            XCTFail("Must not open in the default browser on profile failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The Ardia profile no longer exists.")
        }
        let calls = await events.recorded()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(activations, 0, "A missing profile must not activate the browser")
        XCTAssertTrue(ArdiaAppleEventClient.errorMessage(-1743).contains("Automation"))
        XCTAssertTrue(ArdiaAppleEventClient.errorMessage(7104).contains("duplicate"))
    }
}

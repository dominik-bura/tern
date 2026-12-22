import AppKit
import Carbon

/// Ardia's UI profiles are not Chromium profile directories. Target their stable IDs
/// through the native scripting interface, without changing its default-profile setting.
@MainActor final class ArdiaService {
    private let client: AppleEventClient
    private let activateApplication: @MainActor () throws -> Void

    init(client: AppleEventClient = ArdiaAppleEventClient(),
         activateApplication: (@MainActor () throws -> Void)? = nil) {
        self.client = client
        self.activateApplication = activateApplication ?? {
            // Injected clients stay isolated from the real browser in tests.
            guard client is ArdiaAppleEventClient else { return }
            guard let application = NSRunningApplication.runningApplications(withBundleIdentifier: BrowserRegistry.ardiaID).first,
                  application.activate() else {
                throw TernError.message("Ardia opened the link but could not come to the front. Retry to focus the existing tab, or switch to Ardia.")
            }
        }
    }

    func open(_ request: IncomingURLRequest, profile: ProfileReference) async throws {
        guard profile.browserID == BrowserRegistry.ardiaID, BrowserProfiles.isValid(profile),
              IncomingURLRequest.isSupported(request.url) else {
            throw TernError.message("Choose a valid Ardia profile and an HTTP or HTTPS link.")
        }
        if client is ArdiaAppleEventClient {
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: BrowserRegistry.ardiaID) else {
                throw TernError.message("Install Ardia to use Ardia profile destinations.")
            }
            if NSRunningApplication.runningApplications(withBundleIdentifier: BrowserRegistry.ardiaID).isEmpty {
                _ = try await NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            }
        }
        _ = try await client.perform(["open", profile.directory, request.id.uuidString, request.url.absoluteString])
        // Ardia's tab focus can stay inside the background app. Activate only after
        // delivery succeeds; retry receipts still identify the original tab if this fails.
        try activateApplication()
    }
}

final class ArdiaAppleEventClient: AppleEventClient, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.dominikbura.tern.ardia")
    private var script: NSAppleScript?

    func perform(_ arguments: [String]) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    if script == nil { script = NSAppleScript(source: Self.source) }
                    guard let script else { throw TernError.message("Could not prepare Ardia automation.") }
                    let argv = NSAppleEventDescriptor.list()
                    for (index, value) in arguments.enumerated() {
                        argv.insert(NSAppleEventDescriptor(string: value), at: index + 1)
                    }
                    let parameters = NSAppleEventDescriptor.list()
                    parameters.insert(argv, at: 1)
                    let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                    event.setParam(NSAppleEventDescriptor(string: "performaction"), forKeyword: AEKeyword(keyASSubroutineName))
                    event.setParam(parameters, forKeyword: AEKeyword(keyDirectObject))
                    var error: NSDictionary?
                    let result = script.executeAppleEvent(event, error: &error)
                    if let error {
                        // Raw script errors can include the URL; surface only a fixed message.
                        let number = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
                        throw TernError.message(Self.errorMessage(number))
                    }
                    continuation.resume(returning: (1..<(result.numberOfItems + 1)).compactMap { result.atIndex($0)?.stringValue })
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func errorMessage(_ number: Int) -> String {
        switch number {
        case -1743: return "Allow Tern to control Ardia in System Settings → Privacy & Security → Automation, then retry."
        case -1712: return "Ardia did not respond in time. Retry to recover the existing tab if it was created."
        case 7101: return "Open an Ardia window, then retry. No link was opened."
        case 7102: return "The Ardia profile no longer exists. Refresh destinations and choose a profile again."
        case 7103: return "The original Ardia tab is no longer available. Choose a destination again."
        case 7104: return "Ardia may already have opened this link. Check Ardia, then cancel this request to avoid creating a duplicate."
        case 7105: return "Ardia did not select the requested profile. No link was opened; retry."
        default: return "Ardia automation failed (\(number)). Open Ardia and retry; check Automation permission if needed."
        }
    }

    static let source = #"""
    property receipts : {}
    property uncertainRequests : {}
    on performaction(argv)
      with timeout of 12 seconds
        tell application id "com.ardia.browser"
          set profileID to item 2 of argv
          set matchingProfiles to every profile whose id is profileID
          if (count of matchingProfiles) is not 1 then error "Missing profile" number 7102
          set destination to item 1 of matchingProfiles
          set requestID to item 3 of argv
          set targetURL to item 4 of argv
          set existingReceipt to missing value
          repeat with receipt in my receipts
            if item 1 of receipt is requestID then set existingReceipt to contents of receipt
          end repeat
          if existingReceipt is not missing value then
            -- Ardia exposes tabs only while their profile is displayed in a window.
            -- Restore that profile before resolving a receipt; never create a second tab.
            if (count of windows) is 0 then error "Window closed" number 7103
            focus destination
            set matchingTabs to every tab of destination whose id is item 2 of existingReceipt
            if (count of matchingTabs) is not 1 then error "Tab closed" number 7103
            focus (item 1 of matchingTabs)
            return {item 2 of existingReceipt}
          end if
          if my uncertainRequests contains requestID then error "Uncertain delivery" number 7104
          if (count of windows) is 0 then error "No window" number 7101
          focus destination
          set chosenWindow to window 1
          if (id of active profile of chosenWindow) is not profileID then error "Wrong profile" number 7105
          set end of my uncertainRequests to requestID
          -- Create a blank tab first: another actor can switch the window between events.
          -- Verify the tab belongs to the destination before sending any target URL.
          set createdTab to make new tab at end of tabs of chosenWindow
          set createdID to id of createdTab
          set targetTabs to every tab of destination whose id is createdID
          if (count of targetTabs) is not 1 then error "Wrong profile" number 7105
          set URL of createdTab to targetURL
          set end of my receipts to {requestID, createdID}
          focus createdTab
          return {createdID}
        end tell
      end timeout
    end performaction
    """#
}

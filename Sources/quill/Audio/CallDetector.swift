import AppKit
import CoreAudio
import Foundation

/// Detects the start and end of a WhatsApp call or a Google Meet meeting.
///
/// Core Audio lists every process that uses audio (macOS 14+) and reports
/// whether each one is reading a microphone. A call app opens the mic the
/// moment a call starts, so reading that flag once a second catches the start
/// within a second. It has to be read: Core Audio sends no change
/// notification for another app's process object, and the input device's
/// "running somewhere" notification stays on while quill itself records, so
/// it would miss the end of the call. Browsers use the mic for any site, so
/// a browser process only counts after an AppleScript check finds a Google
/// Meet tab (needs the Automation permission for that browser).
///
/// The end is reported `stopDelay` seconds after the last call process closes
/// the mic, so a brief device switch or reconnect does not split a recording.
@MainActor
final class CallDetector {
    /// Called once per call, with the app name ("WhatsApp", "Google Meet").
    var onCallStarted: ((String) -> Void)?
    /// Called once the call has kept the mic closed for `stopDelay` seconds.
    var onCallEnded: (() -> Void)?

    private static let stopDelay: TimeInterval = 10

    private struct CallApp {
        let name: String
        /// Prefixes of the bundle IDs that Core Audio reports for the app and
        /// its helpers (Chromium captures audio in `<id>.helper`).
        let processPrefixes: [String]
        /// Browser to ask for a Meet tab, or nil when any mic use is a call.
        let browser: String?
    }

    private static let callApps = [
        CallApp(name: "WhatsApp", processPrefixes: ["net.whatsapp.WhatsApp", "desktop.WhatsApp"], browser: nil),
        CallApp(name: "Google Meet", processPrefixes: ["com.google.Chrome"], browser: "com.google.Chrome"),
        CallApp(name: "Google Meet", processPrefixes: ["com.brave.Browser"], browser: "com.brave.Browser"),
        CallApp(name: "Google Meet", processPrefixes: ["com.microsoft.edgemac"], browser: "com.microsoft.edgemac"),
        // Safari captures audio in the shared WebKit GPU process.
        CallApp(name: "Google Meet", processPrefixes: ["com.apple.WebKit.GPU", "com.apple.Safari"], browser: "com.apple.Safari"),
    ]

    private static let pollInterval: TimeInterval = 1

    private var pollTimer: Timer?
    /// Mic-reading processes that are a confirmed call, with the app name.
    private var calls: [AudioObjectID: String] = [:]
    /// Mic-reading browser processes whose Meet-tab check is pending or came
    /// back negative; cleared when the process closes the mic.
    private var screened: Set<AudioObjectID> = []
    private var inCall = false
    private var stopTimer: Timer?

    func start() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        var live: [AudioObjectID: CallApp] = [:]
        for process in Self.processObjects() where Self.isRunningInput(process) {
            guard let bundleID = Self.bundleID(of: process),
                  let app = Self.callApps.first(where: { app in
                      app.processPrefixes.contains { bundleID.hasPrefix($0) }
                  })
            else { continue }
            live[process] = app
        }

        calls = calls.filter { live[$0.key] != nil }
        screened.formIntersection(live.keys)
        for (process, app) in live where calls[process] == nil && !screened.contains(process) {
            guard let browser = app.browser else {
                calls[process] = app.name
                continue
            }
            screened.insert(process)
            Self.hasMeetTab(in: browser) { [weak self] found in
                guard let self, found, self.screened.contains(process) else { return }
                self.calls[process] = app.name
                self.update()
            }
        }
        update()
    }

    private func update() {
        if let name = calls.values.first {
            stopTimer?.invalidate()
            stopTimer = nil
            if !inCall {
                inCall = true
                onCallStarted?(name)
            }
        } else if inCall, stopTimer == nil {
            stopTimer = Timer.scheduledTimer(withTimeInterval: Self.stopDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.stopTimer = nil
                    self.inCall = false
                    self.onCallEnded?()
                }
            }
        }
    }

    // MARK: - Google Meet tab check

    /// Scripting codes of a browser's tab class and its URL property, from
    /// the browser's scripting dictionary. Windows are `cwin` everywhere.
    nonisolated private static func tabCodes(of browser: String) -> (tab: FourCharCode, url: FourCharCode) {
        browser == "com.apple.Safari"
            ? (code("bTab"), code("pURL"))
            : (code("CrTb"), code("URL "))
    }

    /// Ask every running instance of `browser` whether any tab shows Google
    /// Meet. `tell application id` reaches only one instance, and a second
    /// instance is common: automation tools run their own Brave or Chrome
    /// with a separate profile. So the Apple event is sent to each instance
    /// by process ID. Runs off the main thread; the first event triggers the
    /// macOS Automation prompt for that browser.
    private static func hasMeetTab(in browser: String, completion: @escaping @MainActor (Bool) -> Void) {
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: browser)
            .map(\.processIdentifier)
        guard !pids.isEmpty else {
            completion(false)
            return
        }
        let codes = tabCodes(of: browser)
        DispatchQueue.global(qos: .userInitiated).async {
            var found = false
            var denied = false
            for pid in pids {
                switch tabURLs(pid: pid, tab: codes.tab, url: codes.url) {
                case .success(let urls):
                    found = found || urls.contains { $0.contains("://meet.google.com/") }
                case .failure(let error):
                    FileHandle.standardError.write(Data(
                        "meet tab check failed for \(browser) pid \(pid): \(error)\n".utf8
                    ))
                    denied = denied || error.code == Int(errAEEventNotPermitted)
                }
            }
            DispatchQueue.main.async {
                if denied && !found { tabCheckFailed(browser) }
                completion(found)
            }
        }
    }

    /// `get URL of every tab of every window` as a raw Apple event to one
    /// process.
    nonisolated private static func tabURLs(pid: pid_t, tab: FourCharCode, url: FourCharCode) -> Result<[String], NSError> {
        func every(_ cls: FourCharCode, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
            let spec = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeObjectSpecifier)!
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: cls), forKeyword: code("want"))
            spec.setDescriptor(container, forKeyword: code("from"))
            spec.setDescriptor(NSAppleEventDescriptor(enumCode: code("indx")), forKeyword: code("form"))
            spec.setDescriptor(NSAppleEventDescriptor(descriptorType: code("abso"), bytes: [code("all ")], length: 4)!, forKeyword: code("seld"))
            return spec
        }
        let windows = every(code("cwin"), of: NSAppleEventDescriptor.null())
        let tabs = every(tab, of: windows)
        let property = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeObjectSpecifier)!
        property.setDescriptor(NSAppleEventDescriptor(typeCode: code("prop")), forKeyword: code("want"))
        property.setDescriptor(tabs, forKeyword: code("from"))
        property.setDescriptor(NSAppleEventDescriptor(enumCode: code("prop")), forKeyword: code("form"))
        property.setDescriptor(NSAppleEventDescriptor(typeCode: url), forKeyword: code("seld"))

        let event = NSAppleEventDescriptor(
            eventClass: kAECoreSuite,
            eventID: kAEGetData,
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(property, forKeyword: keyDirectObject)
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .canInteract], timeout: 10)
            return .success(strings(in: reply.paramDescriptor(forKeyword: keyDirectObject)))
        } catch {
            return .failure(error as NSError)
        }
    }

    /// Flatten the nested lists of a reply (windows → tabs → URL) to strings.
    nonisolated private static func strings(in descriptor: NSAppleEventDescriptor?) -> [String] {
        guard let descriptor else { return [] }
        if descriptor.descriptorType == typeAEList {
            guard descriptor.numberOfItems > 0 else { return [] }
            return (1...descriptor.numberOfItems).flatMap { strings(in: descriptor.atIndex($0)) }
        }
        return descriptor.stringValue.map { [$0] } ?? []
    }

    nonisolated private static func code(_ text: String) -> FourCharCode {
        text.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }

    /// Browsers already reported as unreadable during this run.
    @MainActor private static var reportedBrowsers: Set<String> = []

    /// Without the Automation permission quill can never see a Meet tab, so
    /// it would silently never record Meet. Say so, once per browser.
    @MainActor private static func tabCheckFailed(_ browser: String) {
        guard reportedBrowsers.insert(browser).inserted else { return }
        let name = NSRunningApplication.runningApplications(withBundleIdentifier: browser)
            .first?.localizedName ?? browser
        notifyUser(
            title: "quill — can't detect Google Meet",
            body: "quill can't read the \(name) tabs. Allow quill in System Settings → Privacy & Security → Automation."
        )
    }

    // MARK: - Core Audio

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func processObjects() -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func isRunningInput(_ process: AudioObjectID) -> Bool {
        var address = address(kAudioProcessPropertyIsRunningInput)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }

    private static func bundleID(of process: AudioObjectID) -> String? {
        var address = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr,
              let value
        else { return nil }
        return value.takeRetainedValue() as String
    }
}

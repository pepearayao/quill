import AppKit
import ArgumentParser
import Foundation

@main
struct Quill: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quill",
        abstract: "Local meeting recorder + transcriber. Records mic and system audio as two tracks, then transcribes on-device.",
        subcommands: [Run.self, Doctor.self, Install.self],
        defaultSubcommand: Run.self
    )
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run the menu-bar daemon (default)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    func run() throws {
        // ArgumentParser invokes run() on the main thread; promote that fact
        // to the type system so AppKit calls are cleanly isolated.
        try MainActor.assumeIsolated { try runMain() }
    }

    @MainActor
    private func runMain() throws {
        let root = Config.resolveRoot(cliOverride: out)

        // Non-blocking: permissions prompt on first recording, so warnings at
        // startup are informational, not fatal.
        let checks = DoctorReport.run(recordingsRoot: root)
        if !DoctorReport.allOK(checks) {
            FileHandle.standardError.write(Data("startup checks failed:\n".utf8))
            DoctorReport.print(checks)
            throw ExitCode(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let controller = AppController(root: root)

        // SIGTERM is what launchd sends at logout, shutdown and restart of
        // the agent: finish the session cleanly instead of dying mid-file.
        let signalSources = [SIGINT, SIGTERM].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                FileHandle.standardError.write(Data("\nshutting down\n".utf8))
                MainActor.assumeIsolated { controller.shutdown() }
            }
            source.resume()
            signal(number, SIG_IGN)
            return source
        }

        FileHandle.standardError.write(Data(
            "quill up · recordings → \(root.path) · ^C to quit\n".utf8
        ))
        app.run()
        withExtendedLifetime(signalSources) {}
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check microphone, system audio, and recordings folder."
    )

    func run() throws {
        let checks = DoctorReport.run(recordingsRoot: Config.resolveRoot(cliOverride: nil))
        DoctorReport.print(checks)
        if !DoctorReport.allOK(checks) {
            throw ExitCode(1)
        }
    }
}

/// Owns the menu bar, the current recording session, and the elapsed-time
/// ticker. All state transitions happen on the main actor.
@MainActor
final class AppController {
    private let root: URL
    private let menuBar = MenuBarController()
    private let transcription = TranscriptionCoordinator()
    private var session: RecordingSession?
    private var ticker: Timer?
    private var callDetector: CallDetector?
    /// Name of the call that started the live session ("WhatsApp"), so the
    /// end of the call stops it. Nil for a manual recording, which the
    /// detector never stops.
    private var autoCall: String?
    /// Whole hours of recording already announced by the long-session reminder.
    private var remindedHours = 0

    private static let reminderEveryHours = 2
    private static let lowDiskBytes: Int64 = 2_000_000_000

    init(root: URL) {
        self.root = root
        menuBar.onToggle = { [weak self] in self?.toggle() }
        menuBar.onOpenFolder = { [weak self] in self?.openFolder() }
        menuBar.onQuit = { [weak self] in self?.shutdown() }
        menuBar.update(recording: false, elapsed: nil)

        for session in RecordingSession.recoverInterrupted(root: root) {
            FileHandle.standardError.write(Data("recovered interrupted session \(session.name)\n".utf8))
            notifyUser(
                title: "quill — recording was interrupted",
                body: "\(session.name): saved \(formatDuration(session.duration)); it will be transcribed."
            )
        }

        if Config.autoRecord() {
            let detector = CallDetector()
            detector.onCallStarted = { [weak self] name in self?.callStarted(name) }
            detector.onCallEnded = { [weak self] in self?.callEnded() }
            detector.start()
            callDetector = detector
        }

        Task { [transcription, root] in
            await transcription.setStatusHandler { status in
                Task { @MainActor [weak self] in
                    self?.showTranscription(status)
                }
            }
            await transcription.resumePending(root: root)
        }
    }

    /// Stop any live session cleanly (finalizing files) and exit.
    func shutdown() {
        stopSession()
        NSApp.terminate(nil)
    }

    private func toggle() {
        if session == nil {
            startSession()
        } else {
            stopSession()
        }
    }

    private func callStarted(_ name: String) {
        guard session == nil else { return }
        FileHandle.standardError.write(Data("call detected · \(name)\n".utf8))
        startSession(call: name)
    }

    private func callEnded() {
        guard autoCall != nil else { return }
        FileHandle.standardError.write(Data("call ended\n".utf8))
        stopSession()
    }

    private func startSession(call: String? = nil) {
        do {
            let newSession = try RecordingSession(root: root)
            try newSession.start()
            session = newSession
            FileHandle.standardError.write(Data("● recording → \(newSession.dir.path)\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("recording start failed: \(error)\n".utf8))
            notifyUser(title: "quill — recording failed", body: "\(error)")
            return
        }
        autoCall = call
        remindedHours = 0
        notifyUser(
            title: "quill — recording",
            body: (call.map { "\($0) call · " } ?? "") + "mic and system audio"
        )
        warnIfLowDisk()

        menuBar.update(recording: true, elapsed: "0:00")
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func stopSession() {
        guard let session else { return }
        let problems = session.stop()
        let elapsed = formatDuration(Date().timeIntervalSince(session.startedAt))
        FileHandle.standardError.write(Data(
            "○ stopped · \(elapsed) · \(session.dir.path)\n".utf8
        ))
        notifyUser(
            title: autoCall.map { "quill — \($0) call ended" } ?? "quill — saved",
            body: "\(elapsed) · \(session.dir.lastPathComponent)"
        )
        if !problems.isEmpty {
            FileHandle.standardError.write(Data("track check: \(problems.joined(separator: " "))\n".utf8))
            notifyUser(title: "quill — recording problem", body: problems.joined(separator: " "))
        }
        self.session = nil
        autoCall = nil
        ticker?.invalidate()
        ticker = nil
        menuBar.update(recording: false, elapsed: nil)

        let dir = session.dir
        Task { [transcription] in await transcription.enqueue(dir) }
    }

    private func showTranscription(_ status: TranscriptionCoordinator.Status) {
        switch status {
        case .idle:
            menuBar.updateTranscription(nil)
        case .transcribing(let name, let queued):
            menuBar.updateTranscription(
                queued > 0 ? "transcribing \(name) · \(queued) queued" : "transcribing \(name)"
            )
        case .failed(let name):
            menuBar.updateTranscription("transcription failed · \(name)")
        }
    }

    private func tick() {
        guard let session else { return }
        let elapsed = Date().timeIntervalSince(session.startedAt)
        menuBar.update(recording: true, elapsed: formatDuration(elapsed))

        // A reminder for the recording nobody remembered to stop.
        let hours = Int(elapsed / 3600)
        if hours >= remindedHours + Self.reminderEveryHours {
            remindedHours = hours
            notifyUser(title: "quill — still recording", body: formatDuration(elapsed))
        }
    }

    /// Recording keeps going on a full disk until writes fail; say it early.
    private func warnIfLowDisk() {
        guard let free = try? root.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage,
            free < Self.lowDiskBytes
        else { return }
        notifyUser(
            title: "quill — low disk space",
            body: "\(free / 1_000_000) MB free — an hour of recording needs about 70 MB, transcription models need more."
        )
    }

    private func openFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

}

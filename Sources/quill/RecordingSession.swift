import AVFoundation
import Foundation

/// One meeting recording: a timestamped folder holding two independent tracks
/// (mic = you, system = them) plus a meta.json written on clean stop. Tracks
/// are separate on purpose — whisper does better on clean single-source audio,
/// and two tracks give free two-party diarization.
final class RecordingSession {
    let dir: URL
    let startedAt = Date()

    private let mic = MicRecorder()
    private let system = SystemAudioRecorder()

    private static let folderFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy.MM.dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Create the session folder under `root` (yyyy.MM.dd-HHmm, suffixed on
    /// collision) without starting capture yet.
    init(root: URL) throws {
        let base = Self.folderFormat.string(from: startedAt)
        var candidate = root.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        dir = candidate
    }

    /// Start both tracks. If the mic fails after the system tap started, the
    /// tap is torn down so we never run half a session silently.
    func start() throws {
        try system.start(writingTo: dir.appendingPathComponent("system.caf"))
        do {
            try mic.start(writingTo: dir.appendingPathComponent("mic.caf"))
        } catch {
            system.stop()
            throw error
        }
    }

    /// Stop both tracks and write meta.json. Returns a problem line for each
    /// track that holds much less audio than the session lasted — the check
    /// that catches a capture failure nothing else noticed.
    @discardableResult
    func stop() -> [String] {
        mic.stop()
        system.stop()

        let ended = Date()
        let iso = ISO8601DateFormatter()

        // The tracks don't start on the same buffer; record how far each
        // lags the earliest so transcript timestamps share one clock.
        let micStart = mic.firstBufferAt ?? startedAt
        let systemStart = system.firstBufferAt ?? startedAt
        let earliest = min(micStart, systemStart)

        let meta: [String: Any] = [
            "started": iso.string(from: startedAt),
            "ended": iso.string(from: ended),
            "duration_seconds": Int(ended.timeIntervalSince(startedAt)),
            "files": ["mic": "mic.caf", "system": "system.caf"],
            "start_offset_ms": [
                "mic": Int(micStart.timeIntervalSince(earliest) * 1000),
                "system": Int(systemStart.timeIntervalSince(earliest) * 1000),
            ],
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: meta,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: dir.appendingPathComponent("meta.json"))
        }
        return Self.checkTracks(in: dir, expected: ended.timeIntervalSince(startedAt))
    }

    private static let tracks = [("mic.caf", "Your mic"), ("system.caf", "System audio")]

    /// Seconds of audio in a track file, nil if it can't be read.
    private static func duration(of url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    private static func checkTracks(in dir: URL, expected: TimeInterval) -> [String] {
        // Tracks start a fraction of a second late and AAC frames round; a
        // real failure loses minutes.
        let tolerance = max(20, expected * 0.1)
        return tracks.compactMap { file, label in
            guard let recorded = duration(of: dir.appendingPathComponent(file)) else {
                return "\(label) track is missing or unreadable."
            }
            guard recorded < expected - tolerance else { return nil }
            return "\(label) recorded \(formatDuration(recorded)) of \(formatDuration(expected))."
        }
    }

    /// Give every session that has audio but no meta.json — quill died or the
    /// Mac shut down while it recorded — a meta.json built from its files, so
    /// it gets transcribed like any other. Returns the recovered folder names
    /// with the length saved. Run at launch, before any new session exists.
    static func recoverInterrupted(root: URL) -> [(name: String, duration: TimeInterval)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey]
        ) else { return [] }

        var recovered: [(name: String, duration: TimeInterval)] = []
        for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where !fm.fileExists(atPath: dir.appendingPathComponent("meta.json").path) {
            var files: [String: String] = [:]
            var length: TimeInterval = 0
            for (file, _) in tracks {
                guard let seconds = duration(of: dir.appendingPathComponent(file)) else { continue }
                files[file == "mic.caf" ? "mic" : "system"] = file
                length = max(length, seconds)
            }
            guard !files.isEmpty else { continue }

            let started = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let iso = ISO8601DateFormatter()
            let meta: [String: Any] = [
                "started": iso.string(from: started),
                "ended": iso.string(from: started.addingTimeInterval(length)),
                "duration_seconds": Int(length),
                "files": files,
                "interrupted": true,
            ]
            guard let data = try? JSONSerialization.data(
                withJSONObject: meta,
                options: [.prettyPrinted, .sortedKeys]
            ),
                (try? data.write(to: dir.appendingPathComponent("meta.json"))) != nil
            else { continue }
            recovered.append((dir.lastPathComponent, length))
        }
        return recovered
    }
}

/// "1:06:37" or "8:05".
func formatDuration(_ interval: TimeInterval) -> String {
    let total = Int(interval)
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    return h > 0
        ? String(format: "%d:%02d:%02d", h, m, s)
        : String(format: "%d:%02d", m, s)
}

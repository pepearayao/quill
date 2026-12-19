import AVFoundation
import Foundation

/// The AAC-in-CAF file of one track, shared by every capture that feeds it
/// during a session. A capture that dies is rebuilt and keeps writing here:
/// each one opens a new generation, late buffers of an old generation are
/// dropped, and the time between two captures is filled with silence so the
/// track keeps the wall-clock timeline that `firstBufferAt` aligns with the
/// other track.
///
/// Called from capture threads and main; all state is behind `lock`.
final class TrackWriter: @unchecked Sendable {
    /// The PCM format every buffer handed to `write` must have.
    let format: AVAudioFormat

    private let lock = NSLock()
    private var file: AVAudioFile?
    private var generation = 0
    private var framesWritten: AVAudioFramePosition = 0
    private var firstFrames: AVAudioFramePosition = 0
    private var padBeforeNext = false
    private var writeFailed = false
    private var _firstBufferAt: Date?
    private var _lastBufferAt: Date?

    /// Create the file. Use a .caf extension — CAF needs no finalization
    /// pass, so a crash loses nothing already written.
    init(url: URL, format: AVAudioFormat) throws {
        self.format = format
        file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
            ],
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
    }

    /// Wall-clock arrival of the track's first buffer — its true start.
    var firstBufferAt: Date? { lock.withLock { _firstBufferAt } }
    /// Wall-clock arrival of the latest buffer, for stall detection.
    var lastBufferAt: Date? { lock.withLock { _lastBufferAt } }
    var currentGeneration: Int { lock.withLock { generation } }

    /// Open a new generation for a capture about to start. Its first buffer
    /// is preceded by silence for the time no capture was writing.
    func beginCapture() -> Int {
        lock.withLock {
            generation += 1
            padBeforeNext = _firstBufferAt != nil
            return generation
        }
    }

    /// Append one buffer in `format` from capture `generation`.
    func write(_ buffer: AVAudioPCMBuffer, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation, let file else { return }

        let now = Date()
        let frames = AVAudioFramePosition(buffer.frameLength)
        if let first = _firstBufferAt {
            if padBeforeNext {
                padBeforeNext = false
                // Arrival marks a buffer's end, as it did for the first one.
                let start = AVAudioFramePosition(now.timeIntervalSince(first) * format.sampleRate)
                    + firstFrames - frames
                let gap = start - framesWritten
                if gap > AVAudioFramePosition(format.sampleRate / 50) {
                    writeSilence(gap, to: file)
                }
            }
        } else {
            _firstBufferAt = now
            firstFrames = frames
        }
        _lastBufferAt = now
        append(buffer, to: file)
    }

    /// Close the file; later writes are dropped.
    func close() {
        lock.withLock { file = nil }
    }

    private func writeSilence(_ frames: AVAudioFramePosition, to file: AVAudioFile) {
        let chunk = AVAudioFrameCount(format.sampleRate)
        guard let zeros = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        zeros.frameLength = chunk
        let list = UnsafeMutableAudioBufferListPointer(zeros.mutableAudioBufferList)
        for buffer in list {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        var left = frames
        while left > 0 {
            zeros.frameLength = AVAudioFrameCount(min(left, AVAudioFramePosition(chunk)))
            append(zeros, to: file)
            left -= AVAudioFramePosition(zeros.frameLength)
        }
    }

    /// Caller holds `lock`.
    private func append(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile) {
        do {
            try file.write(from: buffer)
            framesWritten += AVAudioFramePosition(buffer.frameLength)
            writeFailed = false
        } catch {
            // Once per failure streak: captures deliver ~12 buffers a second.
            if !writeFailed {
                FileHandle.standardError.write(Data("warning: track write failed: \(error)\n".utf8))
            }
            writeFailed = true
        }
    }
}

/// Once a second, checks that a track's capture still delivers buffers. A
/// capture can die without any notification (device gone, engine or tap
/// stopped), so after `stallTimeout` with no buffer it asks for a rebuild,
/// and keeps asking every `stallTimeout` until audio flows again. A long
/// outage is reported to the user once, and so is the recovery.
final class CaptureWatchdog: @unchecked Sendable {
    private static let stallTimeout: TimeInterval = 3
    private static let outageNoticeAfter: TimeInterval = 10

    private let track: String
    private let lostMessage: String
    private let writer: TrackWriter
    private let rebuild: (String) -> Void
    private var timer: Timer?
    private var attachedAt = Date()
    private var outageSince: Date?
    private var outageNotified = false

    /// `track` names the track in messages ("Microphone"); `lostMessage` is
    /// the notification body for an outage. `rebuild` runs on main.
    init(track: String, lostMessage: String, writer: TrackWriter, rebuild: @escaping (String) -> Void) {
        self.track = track
        self.lostMessage = lostMessage
        self.writer = writer
        self.rebuild = rebuild
    }

    func start() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.check()
        }
        // Common modes: the default mode pauses while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// The capture was just (re)built, or a rebuild was attempted; a stall
    /// counts from here.
    func noteAttached() {
        attachedAt = Date()
    }

    private func check() {
        let now = Date()
        let last = writer.lastBufferAt
        let flowing = last.map { $0 > attachedAt && now.timeIntervalSince($0) < Self.stallTimeout } ?? false

        if flowing {
            if let since = outageSince {
                FileHandle.standardError.write(Data(
                    "\(track.lowercased()) recovered after \(Int(now.timeIntervalSince(since)))s\n".utf8
                ))
                if outageNotified {
                    notifyUser(title: "quill", body: "\(track) is back — recording continues.")
                }
                outageSince = nil
                outageNotified = false
            }
            return
        }

        guard now.timeIntervalSince(attachedAt) >= Self.stallTimeout else { return }
        let lastAudio = max(last ?? attachedAt, attachedAt)
        let since = outageSince ?? lastAudio
        outageSince = since
        if !outageNotified, now.timeIntervalSince(since) >= Self.outageNoticeAfter {
            outageNotified = true
            notifyUser(title: "quill — \(track.lowercased()) lost", body: lostMessage)
        }
        rebuild("\(track.lowercased()) delivered no audio for \(Int(now.timeIntervalSince(lastAudio)))s")
    }
}

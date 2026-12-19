import AVFoundation
import CoreAudio
import Foundation

/// Records all system audio output to a file via a Core Audio process tap
/// (macOS 14.2+). No virtual device, no kernel extension — the tap mixes every
/// process's output to stereo and hands us buffers through a private aggregate
/// device. First use triggers the one-time "System Audio Recording" TCC prompt
/// and lights the purple recording indicator while active.
final class SystemAudioRecorder: @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case tapCreationFailed(OSStatus)
        case tapFormatUnreadable(OSStatus)
        case aggregateCreationFailed(OSStatus)
        case ioProcCreationFailed(OSStatus)
        case deviceStartFailed(OSStatus)
        case fileCreationFailed(Error)

        var description: String {
            switch self {
            case .tapCreationFailed(let s):
                return "process tap creation failed (OSStatus \(s)) — check System Settings → Privacy & Security → Screen & System Audio Recording"
            case .tapFormatUnreadable(let s): return "couldn't read tap stream format (OSStatus \(s))"
            case .aggregateCreationFailed(let s): return "aggregate device creation failed (OSStatus \(s))"
            case .ioProcCreationFailed(let s): return "IO proc creation failed (OSStatus \(s))"
            case .deviceStartFailed(let s): return "device start failed (OSStatus \(s))"
            case .fileCreationFailed(let e): return "output file creation failed: \(e)"
            }
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var writer: TrackWriter?
    private var watchdog: CaptureWatchdog?
    private let queue = DispatchQueue(label: "com.digimata.quill.system-tap")
    private(set) var isRecording = false

    /// Wall-clock time of the first captured buffer — the track's true start,
    /// used to offset-align the two tracks' transcript timestamps.
    var firstBufferAt: Date? { writer?.firstBufferAt }

    /// Start capturing system audio, encoding AAC into `url` (use a .caf
    /// extension — CAF needs no finalization pass, so a crash mid-meeting
    /// loses nothing already written).
    ///
    /// The tap delivers buffers even when nothing plays, so buffers that stop
    /// arriving mean the tap died (output device gone, audio server restart):
    /// a watchdog then rebuilds tap and aggregate device, writing into the
    /// same file with the gap filled with silence.
    func start(writingTo url: URL) throws {
        guard !isRecording else { return }
        do {
            let format = try createTap()
            let writer: TrackWriter
            do {
                writer = try TrackWriter(url: url, format: format)
            } catch {
                throw RecorderError.fileCreationFailed(error)
            }
            self.writer = writer
            try startIO(format: format, writer: writer)
        } catch {
            teardown()
            writer?.close()
            writer = nil
            throw error
        }
        isRecording = true

        let watchdog = CaptureWatchdog(
            track: "System audio",
            lostMessage: "The other side is not being recorded — quill keeps trying to reconnect system audio.",
            writer: writer!
        ) { [weak self] reason in self?.rebuild(reason) }
        watchdog.start()
        self.watchdog = watchdog
    }

    /// Stop capturing and finalize the file. Idempotent.
    func stop() {
        guard isRecording else { return }
        isRecording = false
        watchdog?.stop()
        watchdog = nil
        teardown()
        writer?.close()
    }

    // MARK: -

    /// Create the process tap and its private aggregate device; return the
    /// tap's stream format.
    private func createTap() throws -> AVAudioFormat {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "quill system tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &newTapID)
        guard status == noErr else { throw RecorderError.tapCreationFailed(status) }
        tapID = newTapID

        let format = try tapStreamFormat()
        try createAggregateDevice(tapUUID: description.uuid)
        return format
    }

    /// Rebuild tap and device after a stall. A failed rebuild is retried by
    /// the watchdog.
    private func rebuild(_ reason: String) {
        guard isRecording, let writer else { return }
        FileHandle.standardError.write(Data("warning: \(reason) — restarting system audio capture\n".utf8))
        teardown()
        watchdog?.noteAttached()
        do {
            try startIO(format: try createTap(), writer: writer)
        } catch {
            teardown()
            FileHandle.standardError.write(Data("warning: system audio restart failed: \(error) — retrying\n".utf8))
        }
    }

    private func tapStreamFormat() throws -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &asbd) else {
            throw RecorderError.tapFormatUnreadable(status)
        }
        return format
    }

    private func createAggregateDevice(tapUUID: UUID) throws {
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "quill-tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [] as [[String: Any]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &newAggregateID)
        guard status == noErr else { throw RecorderError.aggregateCreationFailed(status) }
        aggregateID = newAggregateID
    }

    /// Start the IO proc writing into `writer`. A rebuilt tap can come back
    /// in another format than the file's; its buffers are converted.
    private func startIO(format: AVAudioFormat, writer: TrackWriter) throws {
        var converter: AVAudioConverter?
        if format != writer.format {
            guard let c = AVAudioConverter(from: format, to: writer.format) else {
                throw RecorderError.tapFormatUnreadable(noErr)
            }
            converter = c
        }
        let generation = writer.beginCapture()
        let target = writer.format

        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) {
            _, inInputData, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                bufferListNoCopy: inInputData,
                deallocator: nil
            ) else { return }
            guard let converter else {
                writer.write(buffer, generation: generation)
                return
            }
            let ratio = target.sampleRate / format.sampleRate
            guard let out = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            ) else { return }
            // The input block runs synchronously inside `convert`.
            nonisolated(unsafe) var fed = false
            nonisolated(unsafe) let input = buffer
            var error: NSError?
            let result = converter.convert(to: out, error: &error) { _, inputStatus in
                if fed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return input
            }
            if result != .error, out.frameLength > 0 {
                writer.write(out, generation: generation)
            }
        }
        guard status == noErr, procID != nil else { throw RecorderError.ioProcCreationFailed(status) }

        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw RecorderError.deviceStartFailed(status) }
    }

    /// Stop and destroy IO proc, aggregate device and tap. Leaves the file
    /// open for a rebuild.
    private func teardown() {
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}

import AVFoundation
import Foundation

/// Records the default input device to a file via AVAudioEngine, encoding AAC
/// mono. Buffers stream straight to disk — nothing is held in memory, so
/// session length is unbounded.
///
/// Getting a usable mono mic track is the whole difficulty, because the route
/// the engine hands us is not always the default input device's own format:
///
/// - With voice processing on, VoiceProcessingIO is a duplex unit that needs a
///   rendered output path and one explicit mono client format on both sides, or
///   it silently delivers zeroed buffers (rca-001).
/// - With it off, any *other* app holding a voice unit — which is every app in
///   a call, and for a while after it ends — makes macOS hand us a discrete
///   multichannel aggregate in place of the microphone (rca-002). Discrete
///   channels carry no spatial roles, so `AVAudioConverter` has no downmix
///   matrix and returns success having written digital zeros.
/// - The route also changes *during* a session: a call app opening its voice
///   unit, a headset connecting. AVAudioEngine then stops itself and posts
///   `AVAudioEngineConfigurationChange`; nothing restarts it. Unhandled, a
///   recording started before the call kept 8 seconds of an hour-long mic track.
///
/// So capture is rebuilt on a fresh engine whenever the route changes or the
/// buffers stop arriving, and every rebuild writes into the same file: the
/// file has one fixed format, each route is resampled to it, and the time the
/// rebuild took is filled with silence so the mic track stays aligned with
/// the system track. Every route is also guarded by a first-second liveness
/// check that moves capture to the next rung rather than recording a silent
/// meeting. The rungs are ordered by measured signal on a route degraded by
/// another app's voice unit: the voice unit recovers a mic-level track
/// (RMS -66 dB, against a -60 dB undisturbed baseline), while the raw route's
/// individual channels sit ~30 dB down (RMS -92 dB) and are a last resort.
final class MicRecorder: @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case engineStartFailed(Error)
        case fileCreationFailed(Error)
        case formatUnsupported(AVAudioFormat)

        var description: String {
            switch self {
            case .engineStartFailed(let e): return "mic engine start failed: \(e)"
            case .fileCreationFailed(let e): return "mic file creation failed: \(e)"
            case .formatUnsupported(let f): return "can't convert mic format \(f)"
            }
        }
    }

    /// A way of capturing the mic, tried in this order when one proves silent.
    /// Which one we *start* on is the user's configured preference; the rest
    /// exist so a silent route can't cost a whole meeting.
    private enum Rung: String, CaseIterable {
        /// Apple's duplex voice unit — echo-cancelled, gain-controlled, and the
        /// only path that reliably yields mic-level signal while another app
        /// holds a voice unit of its own.
        case voiceUnit
        /// Plain capture, downmixed according to the route's channel layout.
        case raw
        /// Plain capture taking channel 0 and discarding the rest. Last resort:
        /// on a discrete aggregate route every channel measures far below the
        /// microphone, so this saves a track rather than making a good one.
        case rawFirstChannel
    }

    /// How a raw-path buffer becomes one mono channel.
    private enum Downmix {
        /// The route is already the mono client format — use it as it lands.
        case passthrough
        /// Take channel 0 and drop the rest.
        case firstChannel
        /// Genuine spatial layout — let Core Audio mix the channels down.
        case convert(AVAudioConverter)

        var label: String {
            switch self {
            case .passthrough: return "passthrough"
            case .firstChannel: return "channel0"
            case .convert: return "convert"
            }
        }
    }

    /// The one format of the mic track, whatever route each part came from.
    private static let fileFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000,
        channels: 1,
        interleaved: false
    )!

    /// No buffer for this long means capture died without telling us.
    private static let stallTimeout: TimeInterval = 3
    /// Tell the user once the mic has been gone this long.
    private static let outageNoticeAfter: TimeInterval = 10

    // Main-thread state.
    private var engine = AVAudioEngine()
    private var configObserver: NSObjectProtocol?
    private var watchdog: Timer?
    private var url: URL?
    private(set) var isRecording = false
    private var rung: Rung = .raw
    /// Rungs already attempted on this route, so escalation always moves on
    /// and can never cycle between two paths. Cleared when the route changes.
    private var tried: Set<Rung> = []
    /// When the current capture was (re)built; a stall counts from here.
    private var attachedAt = Date()
    /// Start of the current mic outage, nil while audio flows.
    private var outageSince: Date?
    private var outageNotified = false
    private var silenceNotified = false

    // Writer state, shared between the tap thread and main; guarded by `lock`.
    private let lock = NSLock()
    private var file: AVAudioFile?
    /// Only buffers of the current capture are written; a late buffer from a
    /// torn-down engine is dropped.
    private var generation = 0
    private var framesWritten: AVAudioFramePosition = 0
    private var firstFrames: AVAudioFramePosition = 0
    /// The next buffer is the first of a rebuilt capture: fill the gap first.
    private var padBeforeNext = false
    private var lastBufferAt: Date?
    private var writeFailed = false
    private var _firstBufferAt: Date?

    /// Wall-clock time of the first captured buffer — the track's true start,
    /// used to offset-align the two tracks' transcript timestamps.
    var firstBufferAt: Date? { lock.withLock { _firstBufferAt } }

    /// Start capturing the mic, encoding AAC into `url` (use a .caf extension
    /// — CAF needs no finalization pass, so a crash loses nothing written).
    func start(writingTo url: URL) throws {
        guard !isRecording else { return }
        self.url = url
        let newFile: AVAudioFile
        do {
            newFile = try AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: Self.fileFormat.sampleRate,
                    AVNumberOfChannelsKey: 1,
                ],
                commonFormat: Self.fileFormat.commonFormat,
                interleaved: Self.fileFormat.isInterleaved
            )
        } catch {
            throw RecorderError.fileCreationFailed(error)
        }
        lock.withLock {
            file = newFile
            framesWritten = 0
            firstFrames = 0
            padBeforeNext = false
            lastBufferAt = nil
            writeFailed = false
            _firstBufferAt = nil
        }
        tried = []
        outageSince = nil
        outageNotified = false
        silenceNotified = false
        do {
            try attach(Self.preferredRung)
        } catch {
            lock.withLock { file = nil }
            throw error
        }
        isRecording = true

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
        // Common modes: the default mode pauses while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    /// Stop capturing and finalize the file. Idempotent.
    func stop() {
        guard isRecording else { return }
        isRecording = false
        watchdog?.invalidate()
        watchdog = nil
        detach()
        lock.withLock { file = nil }
    }

    private static var preferredRung: Rung {
        Config.micVoiceProcessing() ? .voiceUnit : .raw
    }

    // MARK: - Graph

    /// Build a fresh engine graph on `requested` and start capture into the
    /// open file. Called at start, after a route change or stall, and on each
    /// escalation; the caller has already detached the previous engine.
    private func attach(_ requested: Rung) throws {
        var rung = requested
        tried.insert(rung)
        attachedAt = Date()

        let engine = AVAudioEngine()
        let input = engine.inputNode

        if rung == .voiceUnit {
            do {
                try input.setVoiceProcessingEnabled(true)
                // The live voice unit makes macOS treat the session like a
                // call and duck all other audio — meetings played through the
                // speakers would get quieter the moment recording starts.
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                warn("mic voice processing unavailable (\(error)) — recording raw mic")
                rung = .raw
                tried.insert(rung)
            }
        }
        let inputFormat = input.outputFormat(forBus: 0)

        // A discrete multichannel route means another app is holding a voice
        // unit and we are not being given the microphone. Nothing we do
        // downstream recovers a mic-level track from it — but the voice unit
        // does, so take that even though the user asked for raw capture.
        if rung == .raw, Self.lacksDownmixMatrix(inputFormat), !tried.contains(.voiceUnit) {
            warn(
                "mic route is a \(inputFormat.channelCount)-channel discrete aggregate "
                    + "(another app is holding a voice unit) — switching to voice processing"
            )
            return try attach(.voiceUnit)
        }

        // One explicit mono client format at the route's rate. With voice
        // processing this is the Voice I/O boundary format on both sides of
        // the duplex unit — never accept the inherited multichannel route
        // format (a 9-channel device yielded digital silence). Raw capture
        // reduces to the same shape; speech models want one channel anyway.
        guard inputFormat.sampleRate > 0,
              let monoFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: inputFormat.sampleRate,
                  channels: 1,
                  interleaved: false
              )
        else {
            throw RecorderError.formatUnsupported(inputFormat)
        }

        var resampler: AVAudioConverter?
        if monoFormat.sampleRate != Self.fileFormat.sampleRate {
            guard let converter = AVAudioConverter(from: monoFormat, to: Self.fileFormat) else {
                throw RecorderError.formatUnsupported(monoFormat)
            }
            resampler = converter
        }

        let downmix: Downmix?
        var label = "voiceUnit"
        if rung == .voiceUnit {
            // Complete the duplex graph: VoiceProcessingIO must render to an
            // output device or the input side never produces audio. The mixer
            // has no sources — nothing is monitored or played — its connection
            // exists solely to give the unit a formatted output path.
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: monoFormat)
            downmix = nil
        } else {
            let strategy = try Self.downmix(
                from: inputFormat,
                to: monoFormat,
                forcingFirstChannel: rung == .rawFirstChannel
            )
            label = strategy.label
            downmix = strategy
        }

        let capture = Capture(
            generation: lock.withLock { () -> Int in
                generation += 1
                // A rebuilt capture continues the open file: pad the gap.
                padBeforeNext = _firstBufferAt != nil
                return generation
            },
            downmix: downmix,
            monoFormat: monoFormat,
            resampler: resampler
        )
        input.installTap(
            onBus: 0,
            bufferSize: 4096,
            format: downmix == nil ? monoFormat : inputFormat
        ) { [weak self] buffer, _ in
            guard let self, let mono = capture.toFileFormat(buffer) else { return }
            let silent = capture.noteLiveness(mono)
            self.write(mono, generation: capture.generation)
            if silent {
                DispatchQueue.main.async { self.escalate(generation: capture.generation) }
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw RecorderError.engineStartFailed(error)
        }

        self.engine = engine
        self.rung = rung
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] note in
            self?.configurationChanged(note.object as AnyObject?)
        }

        let report = "mic: voiceProcessing=\(input.isVoiceProcessingEnabled) "
            + "input=\(input.outputFormat(forBus: 0)) tap=\(monoFormat) downmix=\(label)"
            + (resampler == nil ? "" : " resample=\(Int(monoFormat.sampleRate))→\(Int(Self.fileFormat.sampleRate))")
            + "\n"
        FileHandle.standardError.write(Data(report.utf8))
    }

    /// Stop the current engine and forget it. Its late buffers are dropped
    /// by the generation check in `write`.
    private func detach() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        configObserver = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }

    /// Rebuild capture from the preferred rung: the route changed, so what
    /// the earlier route taught us no longer holds. A failed rebuild is
    /// retried by the watchdog.
    private func rebuild(_ reason: String) {
        guard isRecording else { return }
        warn("\(reason) — restarting mic capture")
        detach()
        tried = []
        do {
            try attach(Self.preferredRung)
        } catch {
            warn("mic restart failed: \(error) — retrying")
        }
    }

    /// AVAudioEngine stops itself when the I/O unit's route changes and only
    /// then posts this. A change that left the engine running did no harm.
    private func configurationChanged(_ source: AnyObject?) {
        guard isRecording, source === engine, !engine.isRunning else { return }
        rebuild("mic route changed")
    }

    // MARK: - Writing

    /// Append one file-format buffer, first filling with silence the time the
    /// capture was down, so the mic track keeps the wall-clock timeline that
    /// `firstBufferAt` aligns with the system track.
    private func write(_ buffer: AVAudioPCMBuffer, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation, let file else { return }

        let now = Date()
        let frames = AVAudioFramePosition(buffer.frameLength)
        if let first = _firstBufferAt {
            if padBeforeNext {
                padBeforeNext = false
                // Arrival marks a buffer's end, as it did for the first one.
                let start = AVAudioFramePosition(now.timeIntervalSince(first) * Self.fileFormat.sampleRate)
                    + firstFrames - frames
                let gap = start - framesWritten
                if gap > AVAudioFramePosition(Self.fileFormat.sampleRate / 50) {
                    writeSilence(gap, to: file)
                }
            }
        } else {
            _firstBufferAt = now
            firstFrames = frames
        }
        lastBufferAt = now
        append(buffer, to: file)
    }

    private func writeSilence(_ frames: AVAudioFramePosition, to file: AVAudioFile) {
        let chunk = AVAudioFrameCount(Self.fileFormat.sampleRate)
        guard let zeros = AVAudioPCMBuffer(pcmFormat: Self.fileFormat, frameCapacity: chunk),
              let data = zeros.floatChannelData?[0]
        else { return }
        data.update(repeating: 0, count: Int(chunk))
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
            // Once per failure streak: the tap runs ~12 times a second.
            if !writeFailed { warn("mic track write failed: \(error)") }
            writeFailed = true
        }
    }

    // MARK: - Health

    /// Once a second: if no buffer arrived for `stallTimeout`, capture died
    /// without a notification (device gone, engine stopped) — rebuild it.
    /// A long outage is reported once, and so is the recovery.
    private func checkHealth() {
        guard isRecording else { return }
        let now = Date()
        let last = lock.withLock { lastBufferAt }
        let flowing = last.map { $0 > attachedAt && now.timeIntervalSince($0) < Self.stallTimeout } ?? false

        if flowing {
            if let since = outageSince {
                warn("mic recovered after \(Int(now.timeIntervalSince(since)))s")
                if outageNotified {
                    notifyUser(title: "quill", body: "Microphone is back — recording continues.")
                }
                outageSince = nil
                outageNotified = false
            }
            return
        }

        guard now.timeIntervalSince(attachedAt) >= Self.stallTimeout else { return }
        let since = outageSince ?? max(last ?? attachedAt, attachedAt)
        outageSince = since
        if !outageNotified, now.timeIntervalSince(since) >= Self.outageNoticeAfter {
            outageNotified = true
            notifyUser(title: "quill", body: "Microphone lost — quill keeps trying to reconnect it.")
        }
        rebuild("mic delivered no audio for \(Int(now.timeIntervalSince(max(last ?? attachedAt, attachedAt))))s")
    }

    /// The first second of this capture was digital silence: move to the next
    /// untried rung, keeping the file. When no rung is left, say so loudly —
    /// a silent mic track is worth interrupting someone mid-meeting for.
    private func escalate(generation: Int) {
        guard isRecording, generation == lock.withLock({ self.generation }) else { return }
        guard let next = Rung.allCases.first(where: { !tried.contains($0) }) else {
            warn("mic is delivering digital silence on every capture path — mic track will be empty")
            if !silenceNotified {
                silenceNotified = true
                notifyUser(
                    title: "quill",
                    body: "Microphone is recording silence — your side of this session will be empty."
                )
            }
            return
        }
        warn("\(rung.rawValue) delivered silence — restarting mic on \(next.rawValue)")
        detach()
        do {
            try attach(next)
        } catch {
            warn("mic restart failed: \(error) — retrying")
        }
    }

    // MARK: - Downmix

    /// Choose how to reach mono for a raw (non-voice-processing) route.
    ///
    /// The trap is `AVAudioConverter`: handed a layout whose channels carry no
    /// spatial roles it cannot derive downmix coefficients, and rather than
    /// failing it returns success having written digital zeros — a full-length
    /// silent track with nothing logged (rca-002).
    private static func downmix(
        from inputFormat: AVAudioFormat,
        to monoFormat: AVAudioFormat,
        forcingFirstChannel: Bool
    ) throws -> Downmix {
        if inputFormat.channelCount == 1,
           inputFormat.sampleRate == monoFormat.sampleRate,
           inputFormat.commonFormat == monoFormat.commonFormat,
           inputFormat.isInterleaved == monoFormat.isInterleaved {
            return .passthrough
        }
        if forcingFirstChannel || lacksDownmixMatrix(inputFormat), indexableChannels(inputFormat) {
            return .firstChannel
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: monoFormat) else {
            throw RecorderError.formatUnsupported(inputFormat)
        }
        return .convert(converter)
    }

    /// True when the route's channels are tagged discrete or unknown — labels
    /// that say "these are just channels", carrying no spatial meaning to mix
    /// down. An app holding a voice unit anywhere on the system hands every
    /// other process exactly such a route in place of the microphone.
    private static func lacksDownmixMatrix(_ format: AVAudioFormat) -> Bool {
        guard format.channelCount > 1 else { return false }
        // Mono and stereo are unambiguous without a tag; more channels than
        // that with no layout at all is the same "just channels" situation.
        guard let tag = format.channelLayout?.layoutTag else { return format.channelCount > 2 }
        let family = tag & 0xFFFF_0000
        return family == kAudioChannelLayoutTag_DiscreteInOrder
            || family == kAudioChannelLayoutTag_Unknown
    }

    /// `floatChannelData` is only addressable per channel on deinterleaved
    /// Float32 buffers — the shape AVAudioEngine taps deliver.
    private static func indexableChannels(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32 && !format.isInterleaved
    }

    private func warn(_ message: String) {
        FileHandle.standardError.write(Data("warning: \(message)\n".utf8))
    }

    // MARK: - Capture

    /// One engine's path from tap buffer to file-format buffer, plus its
    /// liveness check. Touched only on that engine's tap thread.
    private final class Capture: @unchecked Sendable {
        let generation: Int
        private let downmix: Downmix?
        private let monoFormat: AVAudioFormat
        private let resampler: AVAudioConverter?

        private var livenessFrames = 0
        private var livenessPeak: Float = 0
        private var livenessSettled = false

        init(generation: Int, downmix: Downmix?, monoFormat: AVAudioFormat, resampler: AVAudioConverter?) {
            self.generation = generation
            self.downmix = downmix
            self.monoFormat = monoFormat
            self.resampler = resampler
        }

        /// Tap buffer → mono at the route's rate → the file's rate.
        func toFileFormat(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            guard let mono = reduce(buffer) else { return nil }
            guard let resampler else { return mono }

            let ratio = MicRecorder.fileFormat.sampleRate / monoFormat.sampleRate
            guard let out = AVAudioPCMBuffer(
                pcmFormat: MicRecorder.fileFormat,
                frameCapacity: AVAudioFrameCount(Double(mono.frameLength) * ratio) + 32
            ) else { return nil }
            // The input block runs synchronously inside `convert`, on this
            // thread; it is @Sendable only by its declaration.
            nonisolated(unsafe) var fed = false
            nonisolated(unsafe) let input = mono
            var error: NSError?
            let status = resampler.convert(to: out, error: &error) { _, inputStatus in
                if fed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error, out.frameLength > 0 else { return nil }
            return out
        }

        private func reduce(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            switch downmix {
            case nil, .passthrough:
                return buffer

            case .firstChannel:
                guard let source = buffer.floatChannelData?[0],
                      let out = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
                      let destination = out.floatChannelData?[0]
                else { return nil }
                out.frameLength = buffer.frameLength
                destination.update(from: source, count: Int(buffer.frameLength))
                return out

            case .convert(let converter):
                guard let out = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameCapacity)
                else { return nil }
                do {
                    try converter.convert(to: out, from: buffer)
                } catch {
                    return nil
                }
                return out
            }
        }

        /// Track the signal peak over this capture's first second. Every
        /// silent failure arrives as well-formed, on-time callbacks full of
        /// zeros, so looking at the samples is the only way to tell a working
        /// route from a broken one. True exactly once, when that second was
        /// digital silence.
        func noteLiveness(_ buffer: AVAudioPCMBuffer) -> Bool {
            guard !livenessSettled else { return false }
            let frames = Int(buffer.frameLength)
            if let data = buffer.floatChannelData?[0] {
                for i in 0..<frames {
                    livenessPeak = max(livenessPeak, abs(data[i]))
                }
            }
            livenessFrames += frames
            guard livenessFrames >= Int(MicRecorder.fileFormat.sampleRate) else { return false }
            livenessSettled = true
            return livenessPeak == 0
        }
    }
}

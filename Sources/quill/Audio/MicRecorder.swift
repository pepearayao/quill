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
///
/// Both failures look identical from the outside: callbacks arrive on time,
/// full of silence. So every path is guarded by a first-second liveness check
/// that restarts capture on the next rung rather than recording a silent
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
            case .formatUnsupported(let f): return "can't downmix mic format \(f)"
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
        /// The route is already the mono client format — write it as it lands.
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

    private var engine = AVAudioEngine()
    private var file: AVAudioFile?
    private var url: URL?
    private(set) var isRecording = false
    /// Wall-clock time of the first captured buffer — the track's true start,
    /// used to offset-align the two tracks' transcript timestamps.
    private(set) var firstBufferAt: Date?

    // Liveness check state. Written from the tap callback until it settles,
    // read on main when deciding to escalate.
    private var livenessFrames = 0
    private var livenessPeak: Float = 0
    private var livenessSettled = false
    private var livenessCheckFrames = 48_000

    private var rung: Rung = .raw
    /// Rungs already attempted this session, so escalation always moves on and
    /// can never cycle between two paths.
    private var tried: Set<Rung> = []

    /// Start capturing the mic, encoding AAC into `url` (use a .caf extension
    /// — CAF needs no finalization pass, so a crash loses nothing written).
    func start(writingTo url: URL) throws {
        guard !isRecording else { return }
        self.url = url
        tried = []
        try attach(Config.micVoiceProcessing() ? .voiceUnit : .raw)
        isRecording = true
    }

    /// Stop capturing and finalize the file. Idempotent.
    func stop() {
        guard isRecording else { return }
        isRecording = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        file = nil
    }

    // MARK: - Graph

    /// Build the engine graph, create the AAC file, and start capture. Called
    /// once at start and again on each escalation.
    private func attach(_ requested: Rung) throws {
        var rung = requested
        tried.insert(rung)

        engine = AVAudioEngine()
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

        // One explicit mono client format. With voice processing this is the
        // Voice I/O boundary format on both sides of the duplex unit — never
        // accept the inherited multichannel route format (a 9-channel device
        // yielded digital silence). Raw capture reduces to the same shape;
        // speech models want one channel anyway.
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputFormat.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw RecorderError.formatUnsupported(inputFormat)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: monoFormat.sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        do {
            file = try AVAudioFile(
                forWriting: url!,
                settings: settings,
                commonFormat: monoFormat.commonFormat,
                interleaved: monoFormat.isInterleaved
            )
        } catch {
            throw RecorderError.fileCreationFailed(error)
        }

        livenessFrames = 0
        livenessPeak = 0
        livenessSettled = false
        livenessCheckFrames = Int(monoFormat.sampleRate)
        self.rung = rung

        var label = "voiceUnit"
        if rung == .voiceUnit {
            // Complete the duplex graph: VoiceProcessingIO must render to an
            // output device or the input side never produces audio. The mixer
            // has no sources — nothing is monitored or played — its connection
            // exists solely to give the unit a formatted output path.
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: monoFormat)
            installTap(on: input, format: monoFormat, downmix: nil, monoFormat: monoFormat)
        } else {
            let strategy = try Self.downmix(
                from: inputFormat,
                to: monoFormat,
                forcingFirstChannel: rung == .rawFirstChannel
            )
            label = strategy.label
            installTap(on: input, format: inputFormat, downmix: strategy, monoFormat: monoFormat)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            file = nil
            throw RecorderError.engineStartFailed(error)
        }

        let report = "mic: voiceProcessing=\(input.isVoiceProcessingEnabled) "
            + "input=\(input.outputFormat(forBus: 0)) tap=\(monoFormat) downmix=\(label)\n"
        FileHandle.standardError.write(Data(report.utf8))
    }

    /// Install the capture tap. `downmix` is nil on the voice-processing path,
    /// where the unit already converts to the mono client format for us.
    private func installTap(
        on input: AVAudioInputNode,
        format: AVAudioFormat,
        downmix: Downmix?,
        monoFormat: AVAudioFormat
    ) {
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, let file = self.file else { return }
            if self.firstBufferAt == nil { self.firstBufferAt = Date() }

            let mono: AVAudioPCMBuffer
            if let downmix {
                guard let reduced = self.reduce(buffer, using: downmix, to: monoFormat) else { return }
                mono = reduced
            } else {
                mono = buffer
            }

            self.noteLiveness(mono)

            do {
                try file.write(from: mono)
            } catch {
                self.warn("mic track write failed: \(error)")
            }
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

    private func reduce(
        _ buffer: AVAudioPCMBuffer,
        using downmix: Downmix,
        to monoFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        switch downmix {
        case .passthrough:
            return buffer

        case .firstChannel:
            guard let source = buffer.floatChannelData?[0],
                  let out = AVAudioPCMBuffer(
                      pcmFormat: monoFormat,
                      frameCapacity: buffer.frameLength
                  ),
                  let destination = out.floatChannelData?[0]
            else { return nil }
            out.frameLength = buffer.frameLength
            destination.update(from: source, count: Int(buffer.frameLength))
            return out

        case .convert(let converter):
            guard let out = AVAudioPCMBuffer(
                pcmFormat: monoFormat,
                frameCapacity: buffer.frameCapacity
            ) else { return nil }
            do {
                try converter.convert(to: out, from: buffer)
            } catch {
                warn("mic downmix failed: \(error)")
                return nil
            }
            return out
        }
    }

    // MARK: - Liveness

    /// Track signal peak over the first second of the mono track. Every silent
    /// failure this class defends against arrives as well-formed, on-time
    /// callbacks full of zeros, so looking at the samples is the only way to
    /// tell a working route from a broken one.
    private func noteLiveness(_ buffer: AVAudioPCMBuffer) {
        guard !livenessSettled else { return }
        let frames = Int(buffer.frameLength)
        if let data = buffer.floatChannelData?[0] {
            for i in 0..<frames {
                livenessPeak = max(livenessPeak, abs(data[i]))
            }
        }
        livenessFrames += frames
        guard livenessFrames >= livenessCheckFrames else { return }
        livenessSettled = true
        guard livenessPeak == 0 else { return }
        DispatchQueue.main.async { self.escalate() }
    }

    /// A full second of digital silence: restart on the next untried rung,
    /// discarding the silent prefix so the track's timestamps start at real
    /// audio. When no rung is left, say so loudly — a silent mic track is worth
    /// interrupting someone mid-meeting for.
    private func escalate() {
        guard isRecording else { return }
        guard let next = Rung.allCases.first(where: { !tried.contains($0) }) else {
            warn("mic is delivering digital silence on every capture path — mic track will be empty")
            notifyUser(
                title: "quill",
                body: "Microphone is recording silence — your side of this session will be empty."
            )
            return
        }
        warn("\(rung.rawValue) delivered silence — restarting mic on \(next.rawValue)")
        restart { try self.attach(next) }
    }

    /// Tear the engine down and rebuild it, discarding whatever silence was
    /// already written.
    private func restart(_ rebuild: () throws -> Void) {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        file = nil
        firstBufferAt = nil
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
        do {
            try rebuild()
        } catch {
            warn("mic restart failed: \(error) — session continues without mic track")
            file = nil
        }
    }

    private func warn(_ message: String) {
        FileHandle.standardError.write(Data("warning: \(message)\n".utf8))
    }
}

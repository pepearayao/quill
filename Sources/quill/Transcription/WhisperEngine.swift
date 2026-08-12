import AVFoundation
import Foundation

/// Whisper large-v3 via the `whisper-cli` binary from whisper.cpp.
///
/// Exists because parakeet cannot be told what language it is listening to.
/// Its `language:` hint filters candidate tokens by Unicode *script*, and
/// Spanish and English are both Latin — so on Spanish speech parakeet drifts
/// into confident English nonsense with no knob to stop it. Whisper conditions
/// its decoder on a real language token, and detects that language itself when
/// none is configured, which is what makes a mixed English/Spanish habit work
/// without touching config between meetings.
///
/// Unlike parakeet this is an out-of-process engine: a binary and a model file
/// the user installs. Doctor reports both, so a missing model surfaces before
/// a meeting rather than after one.
actor WhisperEngine: TranscriptionEngine {
    enum EngineError: Error, CustomStringConvertible {
        case binaryNotFound
        case modelNotFound([URL])
        case conversionFailed(URL, Error)
        case whisperFailed(Int32, String)
        case unreadableOutput(URL)

        var description: String {
            switch self {
            case .binaryNotFound:
                return "whisper-cli not found — install with `brew install whisper-cpp`"
            case .modelNotFound(let searched):
                return "no whisper model found (looked in "
                    + searched.map(\.path).joined(separator: ", ")
                    + "). Download one, e.g. ggml-large-v3.bin, into "
                    + WhisperEngine.defaultModelDirectory.path
            case .conversionFailed(let url, let e):
                return "couldn't convert \(url.lastPathComponent) to 16 kHz mono: \(e)"
            case .whisperFailed(let code, let err):
                return "whisper-cli exited \(code): \(err)"
            case .unreadableOutput(let url):
                return "couldn't parse whisper output at \(url.path)"
            }
        }
    }

    nonisolated let name = "whisper.cpp"
    nonisolated let model: String

    private let binary: URL
    private let modelFile: URL
    private let vadModel: URL?
    /// Language code forced on the decoder, or nil to let whisper detect it.
    private let language: String?

    /// Resolve the binary and model up front so construction fails loudly at
    /// `prepare()` rather than mid-queue after a meeting.
    init(
        language: String?,
        binaryOverride: String?,
        modelOverride: String?
    ) throws {
        guard let binary = Self.locateBinary(override: binaryOverride) else {
            throw EngineError.binaryNotFound
        }
        let candidates = Self.modelCandidates(override: modelOverride)
        guard let modelFile = candidates.first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            throw EngineError.modelNotFound(candidates)
        }

        self.binary = binary
        self.modelFile = modelFile
        self.language = language
        self.model = "\(modelFile.deletingPathExtension().lastPathComponent) (\(language ?? "auto"))"

        let vad = Self.defaultModelDirectory.appendingPathComponent("ggml-silero-v5.1.2.bin")
        self.vadModel = FileManager.default.fileExists(atPath: vad.path) ? vad : nil
    }

    /// Nothing to load: whisper-cli maps the model itself per invocation.
    /// Existence was checked in `init`.
    func prepare() async throws {}

    func release() async {}

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        let work = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("quill-whisper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let wav = work.appendingPathComponent("audio.wav")
        do {
            try Self.convertTo16kMono(source: audio, destination: wav)
        } catch {
            throw EngineError.conversionFailed(audio, error)
        }

        let outBase = work.appendingPathComponent("out")
        var args = [
            "-m", modelFile.path,
            "-f", wav.path,
            "-oj", "-of", outBase.path,
            "-np",
        ]
        // No `-l` means whisper.cpp defaults to English rather than detecting,
        // so "auto" has to be passed explicitly.
        args += ["-l", language ?? "auto"]
        // Echo cancellation leaves the mic track near-silent while the other
        // person talks, and whisper hallucinates text into silence. VAD drops
        // those stretches before decoding — and, because it feeds whisper only
        // speech, language detection sees speech instead of a silent opening.
        if let vadModel {
            args += ["--vad", "-vm", vadModel.path]
        }

        let (status, stderr) = try Self.run(binary, args)
        guard status == 0 else {
            throw EngineError.whisperFailed(status, String(stderr.suffix(500)))
        }

        let json = outBase.appendingPathExtension("json")
        guard
            let data = try? Data(contentsOf: json),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let items = root["transcription"] as? [[String: Any]]
        else { throw EngineError.unreadableOutput(json) }

        return Self.segments(from: items)
    }

    // MARK: - whisper output

    /// Whisper emits one entry per spoken phrase, which renders as a wall of
    /// two-second fragments. Regroup into turns on the same rules parakeet
    /// uses: a silence gap, sentence-ending punctuation, or a length cap.
    private static func segments(from items: [[String: Any]]) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = []
        var start: TimeInterval?
        var end: TimeInterval = 0
        var parts: [String] = []

        func flush() {
            guard let s = start, !parts.isEmpty else { return }
            out.append(TranscriptSegment(start: s, end: end, text: parts.joined(separator: " ")))
            start = nil
            parts = []
        }

        for item in items {
            guard
                let offsets = item["offsets"] as? [String: Any],
                let from = (offsets["from"] as? NSNumber)?.doubleValue,
                let to = (offsets["to"] as? NSNumber)?.doubleValue
            else { continue }
            let text = (item["text"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let begin = from / 1000, finish = to / 1000
            if start != nil, begin - end > 1.2 { flush() }
            if start == nil { start = begin }
            end = finish
            parts.append(text)

            let joined = parts.joined(separator: " ")
            let endsSentence = joined.hasSuffix(".") || joined.hasSuffix("?") || joined.hasSuffix("!")
            if endsSentence || joined.split(separator: " ").count >= 60 { flush() }
        }
        flush()
        return out
    }

    // MARK: - locating the install

    static let defaultModelDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/whisper-models", isDirectory: true)

    static func locateBinary(override: String?) -> URL? {
        var candidates: [String] = []
        if let override, !override.isEmpty { candidates.append(override) }
        candidates += [
            "/opt/homebrew/bin/whisper-cli",
            "/usr/local/bin/whisper-cli",
            "/opt/homebrew/bin/whisper-cpp",
        ]
        return candidates
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// Preferred model first. large-v3 is the accuracy pick; turbo is the same
    /// multilingual coverage at lower accuracy, accepted if it's what's there.
    static func modelCandidates(override: String?) -> [URL] {
        if let override, !override.isEmpty {
            return [URL(fileURLWithPath: (override as NSString).expandingTildeInPath)]
        }
        return ["ggml-large-v3.bin", "ggml-large-v3-turbo.bin"]
            .map { defaultModelDirectory.appendingPathComponent($0) }
    }

    private static func run(_ binary: URL, _ args: [String]) throws -> (Int32, String) {
        let task = Process()
        task.executableURL = binary
        task.arguments = args
        let errPipe = Pipe()
        task.standardError = errPipe
        // `-np` still echoes every decoded segment to stdout — an hour of
        // transcript on a long meeting. A pipe nobody reads fills at 64 KB and
        // whisper blocks in fflush forever, so send stdout nowhere: `-oj` has
        // already written the same result to out.json, which is what we parse.
        task.standardOutput = FileHandle.nullDevice
        try task.run()
        // Drain before waiting: a full pipe buffer would deadlock the child.
        // stderr is now the only pipe, so draining it to EOF can't starve
        // another one the way reading it ahead of stdout did.
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(data: errData, encoding: .utf8) ?? "")
    }

    // MARK: - audio

    /// whisper.cpp only accepts 16 kHz mono PCM. Convert through AVFoundation
    /// so quill keeps its single-binary install — no ffmpeg dependency.
    private static func convertTo16kMono(source: URL, destination: URL) throws {
        let input = try AVAudioFile(forReading: source)
        let inFormat = input.processingFormat

        guard
            let outFormat = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 16000,
                channels: 1,
                interleaved: true
            ),
            let converter = AVAudioConverter(from: inFormat, to: outFormat)
        else { throw EngineError.unreadableOutput(source) }

        let output = try AVAudioFile(
            forWriting: destination,
            settings: outFormat.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )

        let inCapacity: AVAudioFrameCount = 16384
        let ratio = outFormat.sampleRate / inFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(inCapacity) * ratio) + 1024

        while true {
            guard let outBuffer = AVAudioPCMBuffer(
                pcmFormat: outFormat, frameCapacity: outCapacity
            ) else { break }

            var conversionError: NSError?
            let status = converter.convert(to: outBuffer, error: &conversionError) {
                _, inputStatus in
                guard
                    let inBuffer = AVAudioPCMBuffer(
                        pcmFormat: inFormat, frameCapacity: inCapacity
                    ),
                    (try? input.read(into: inBuffer)) != nil,
                    inBuffer.frameLength > 0
                else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return inBuffer
            }
            if let conversionError { throw conversionError }
            if outBuffer.frameLength > 0 { try output.write(from: outBuffer) }
            if status == .endOfStream || status == .error { break }
        }
    }
}

import AVFoundation
import Speech

/// Turns what is said in a saved video into text, because Claude reads images and text but cannot listen.
///
/// Uses the same Apple recognition as the voice commands: on the iPhone when the language is available there,
/// otherwise via Apple's servers (then only the first minute, that is their limit).
/// The sound is recognized in short parts, each brought to full loudness: given a whole video at once,
/// the recognizer can give up with "no speech" when the talking starts late or pauses for long (seen with build 21).
/// Only speech is recognized – no music, no noises, no speaker names.
enum VideoTranscriber {
    enum Outcome {
        /// `complete` is false when only part of the sound was transcribed (long video, time limit, error on the way)
        case speech(String, complete: Bool)
        /// `details`: loudness and number of parts, to tell a silent video from a failed recognition
        case nothingHeard(details: String)
        case noSound
        case failed(String)
    }

    /// Long videos: only the beginning, otherwise the answer takes too long
    private static let maxSecondsOnDevice: Double = 180
    private static let maxSecondsViaServer: Double = 55
    /// Claude is waiting for the pictures – then send what has been understood so far
    private static let timeLimit: TimeInterval = 45
    private static let settleNanoseconds: UInt64 = 500_000_000
    /// The channel accepts 8000 characters per message; leave room for the description
    private static let maxCharacters = 6000

    @MainActor
    static func transcribe(_ asset: AVAsset, languageCode: String) async -> Outcome {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else { return .noSound }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return .failed("speech recognition is not allowed") }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: languageCode)), recognizer.isAvailable else {
            return .failed("speech recognition is not available for \(languageCode)")
        }
        let limit = recognizer.supportsOnDeviceRecognition ? maxSecondsOnDevice : maxSecondsViaServer
        guard let soundURL = await exportSound(of: asset, maxSeconds: limit) else { return .failed("the sound could not be read") }
        defer { try? FileManager.default.removeItem(at: soundURL) }

        let duration = (try? await asset.load(.duration).seconds) ?? 0
        // A recognition that was just stopped ("Hey Claude") needs a moment to let go
        try? await Task.sleep(nanoseconds: settleNanoseconds)
        guard let parts = try? SoundParts(url: soundURL) else { return .failed("the sound could not be read") }
        let deadline = Date().addingTimeInterval(timeLimit)
        var texts: [String] = []
        var failure: String?
        var finished = true
        while let part = parts.next() {
            defer { try? FileManager.default.removeItem(at: part) }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                finished = false
                failure = failure ?? "speech recognition took too long"
                break
            }
            let result = await FileRecognition().run(recognizer, url: part, timeLimit: remaining)
            if !result.text.isEmpty { texts.append(result.text) }
            if !result.finished { finished = false }
            failure = failure ?? result.failure
        }
        let text = texts.joined(separator: " ")
        guard !text.isEmpty else { return failure.map { Outcome.failed($0) } ?? .nothingHeard(details: parts.details) }
        let complete = finished && duration <= limit && text.count <= maxCharacters
        return .speech(String(text.prefix(maxCharacters)), complete: complete)
    }

    /// Sound only, as a temporary file: speech recognition reads sound files, not videos
    private static func exportSound(of asset: AVAsset, maxSeconds: Double) async -> URL? {
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("last-video-\(UUID().uuidString).m4a")
        export.outputURL = url
        export.outputFileType = .m4a
        export.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: maxSeconds, preferredTimescale: 600))
        await export.export()
        guard export.status == .completed else {
            print("[VideoTranscriber] Sound export failed: \(export.error?.localizedDescription ?? "unknown")")
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }
}

/// Cuts a sound file into short mono files, at a quiet moment where possible, and raises quiet ones.
private final class SoundParts {
    private static let partSeconds: Double = 25
    /// Look for a pause in the last seconds of a part, so no word is cut in half
    private static let searchSeconds: Double = 5
    private static let windowSeconds: Double = 0.2
    /// Shorter leftovers contain no usable speech
    private static let minSeconds: Double = 0.5
    private static let targetPeak: Float = 0.9
    /// Do not blow up pure background noise
    private static let maxGain: Float = 20

    private let file: AVAudioFile
    private var loudestPeak: Float = 0
    private var count = 0

    init(url: URL) throws {
        file = try AVAudioFile(forReading: url)
    }

    var details: String {
        let level = loudestPeak > 0 ? "\(Int((20 * log10(loudestPeak)).rounded())) dB" : "silent"
        return "loudest point \(level), \(count) parts checked"
    }

    /// The next part as a temporary file (the caller deletes it), nil at the end
    func next() -> URL? {
        let format = file.processingFormat
        let rate = format.sampleRate
        let start = file.framePosition
        let left = file.length - start
        guard Double(left) >= Self.minSeconds * rate else { return nil }
        let wanted = AVAudioFrameCount(min(Double(left), Self.partSeconds * rate))
        guard let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: wanted),
              (try? file.read(into: source, frameCount: wanted)) != nil,
              source.frameLength > 0, let channels = source.floatChannelData else { return nil }

        var mono = [Float](repeating: 0, count: Int(source.frameLength))
        let channelCount = Int(format.channelCount)
        for channel in 0..<channelCount {
            for index in mono.indices { mono[index] += channels[channel][index] / Float(channelCount) }
        }
        if start + AVAudioFramePosition(mono.count) < file.length {
            mono.removeSubrange(Self.quietestCut(in: mono, rate: rate)...)
            file.framePosition = start + AVAudioFramePosition(mono.count)
        }
        return write(mono, rate: rate)
    }

    private func write(_ samples: [Float], rate: Double) -> URL? {
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        loudestPeak = max(loudestPeak, peak)
        count += 1
        let gain = peak > 0 ? min(Self.targetPeak / peak, Self.maxGain) : 1
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let target = buffer.floatChannelData?[0] else { return nil }
        for index in samples.indices { target[index] = samples[index] * gain }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("last-video-\(UUID().uuidString).caf")
        do {
            // The file is complete only once the AVAudioFile is released, i.e. after this block
            let output = try AVAudioFile(forWriting: url, settings: format.settings)
            try output.write(from: buffer)
        } catch {
            print("[VideoTranscriber] Part not written: \(error.localizedDescription)")
            return nil
        }
        return url
    }

    /// Middle of the quietest short window near the end of the part
    private static func quietestCut(in samples: [Float], rate: Double) -> Int {
        let window = max(Int(windowSeconds * rate), 1)
        let first = max(samples.count - Int(searchSeconds * rate), window)
        var best = samples.count
        var lowest = Float.greatestFiniteMagnitude
        for start in stride(from: first, through: samples.count - window, by: window) {
            let energy = samples[start..<(start + window)].reduce(Float(0)) { $0 + $1 * $1 }
            if energy < lowest {
                lowest = energy
                best = start + window / 2
            }
        }
        return best
    }
}

/// Collects the text of one recording. Some iOS versions keep the whole text to the end, others start again
/// with an empty text after every pause – without this, only the last sentence would remain.
struct SpeechSections {
    private var done: [String] = []
    private var current = ""
    /// Shorter texts are still being corrected by the recognizer
    private static let minSectionLength = 20
    private static let openingLength = 12

    var text: String {
        (done + [current]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    mutating func update(_ newText: String, sectionEnded: Bool) {
        guard !newText.isEmpty else { return }
        if Self.repeats(newText, done.joined(separator: " ")) {
            done = [] // contains everything so far once more
        } else if let last = done.last, Self.repeats(newText, last) {
            done.removeLast() // the last section again, e.g. as the final result
        } else if current.count >= Self.minSectionLength, newText.count < current.count / 2 {
            done.append(current) // started again without announcing it
        }
        current = newText
        if sectionEnded {
            done.append(current)
            current = ""
        }
    }

    /// The new text contains the earlier one once more (it starts the same and is at least about as long)
    private static func repeats(_ newText: String, _ before: String) -> Bool {
        guard !before.isEmpty, newText.count * 5 >= before.count * 4 else { return false }
        return newText.prefix(openingLength).lowercased() == before.prefix(openingLength).lowercased()
    }
}

/// One recognition of a sound file. Always returns, at the latest after the time limit.
@MainActor
private final class FileRecognition {
    typealias Result = (text: String, finished: Bool, failure: String?)

    private var sections = SpeechSections()
    private var continuation: CheckedContinuation<Result, Never>?
    private var task: SFSpeechRecognitionTask?
    /// Apple's error code for "No speech detected"
    private static let noSpeechCode = 1110

    func run(_ recognizer: SFSpeechRecognizer, url: URL, timeLimit: TimeInterval) async -> Result {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true // keeps what was understood when time runs out
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true // Privacy: speech does not leave the iPhone
        }
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeLimit * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.finish(finished: false, failure: "speech recognition took too long")
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let sectionEnded = result?.speechRecognitionMetadata != nil
                let isFinal = result?.isFinal ?? false
                let failure = error.map { $0 as NSError }
                Task { @MainActor [weak self] in
                    guard let self, self.continuation != nil else { return }
                    if let text { self.sections.update(text, sectionEnded: sectionEnded || isFinal) }
                    if isFinal {
                        self.finish(finished: true, failure: nil)
                    } else if let failure {
                        let silent = failure.code == Self.noSpeechCode
                        self.finish(finished: silent, failure: silent ? nil : failure.localizedDescription)
                    }
                }
            }
        }
    }

    private func finish(finished: Bool, failure: String?) {
        guard let continuation else { return }
        self.continuation = nil
        task?.cancel()
        task = nil
        continuation.resume(returning: (sections.text, finished, failure))
    }
}

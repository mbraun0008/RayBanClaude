import AVFoundation
import Speech

/// Turns what is said in a saved video into text, because Claude reads images and text but cannot listen.
///
/// Uses the same Apple recognition as the voice commands: on the iPhone when the language is available there,
/// otherwise via Apple's servers (then only the first minute, that is their limit).
/// Only speech is recognized – no music, no noises, no speaker names.
enum VideoTranscriber {
    enum Outcome {
        /// `complete` is false when only part of the sound was transcribed (long video, time limit, error on the way)
        case speech(String, complete: Bool)
        case nothingHeard
        case noSound
        case failed(String)
    }

    /// Long videos: only the beginning, otherwise the answer takes too long
    private static let maxSecondsOnDevice: Double = 180
    private static let maxSecondsViaServer: Double = 55
    /// Claude is waiting for the pictures – then send what has been understood so far
    private static let timeLimit: TimeInterval = 45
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
        let result = await FileRecognition().run(recognizer, url: soundURL, timeLimit: timeLimit)
        guard !result.text.isEmpty else { return result.failure.map { Outcome.failed($0) } ?? .nothingHeard }
        let complete = result.finished && duration <= limit && result.text.count <= maxCharacters
        return .speech(String(result.text.prefix(maxCharacters)), complete: complete)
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

import AVFoundation
import Photos
import UIKit

/// Short videos from the current camera (glasses or iPhone), built from the live video frames.
///
/// Two uses:
/// - `recordVideo` – "film this": writes an MP4 with the microphone's sound and saves it to the photo library.
/// - `contactSheet` – "watch what happens": samples a few frames over a few seconds and lays them out
///   in one JPEG grid, so Claude (which reads images, not videos) can follow the motion.
///
/// The glasses stream runs at up to 30 frames/s in 720×1280 (see `RayBanManager.streamConfig`),
/// so the video has that quality – the glasses' own recording button still makes better videos.
@MainActor
final class VideoClipRecorder {
    enum RecorderError: LocalizedError {
        case cameraNotReady
        case noFrames(String?)
        case writerFailed(String)
        case busy
        case noLibraryAccess
        case noSavedVideo(limited: Bool)
        case unreadableVideo

        var errorDescription: String? {
            switch self {
            case .cameraNotReady: return "Camera not ready – are the glasses connected?"
            case .noFrames(let details): return "No video pictures from the camera" + (details.map { " (\($0))" } ?? "")
            case .writerFailed(let reason): return "Video could not be written: \(reason)"
            case .busy: return "A video is already being recorded"
            case .noLibraryAccess: return "No access to Photos – allow full access in iOS Settings for RayBan Claude"
            case .noSavedVideo(let limited):
                return limited ? "No video among the photos you allowed – allow full access in iOS Settings for RayBan Claude"
                               : "There is no video in the photo library"
            case .unreadableVideo: return "The last video could not be read (still in iCloud?)"
            }
        }
    }

    static let minVideoSeconds = 1
    static let maxVideoSeconds = 60
    static let defaultVideoSeconds = 15
    static let minClipSeconds = 1
    static let maxClipSeconds = 15
    static let defaultClipSeconds = 5

    /// Same rate as the glasses stream
    private let framesPerSecond: Int32 = 30
    /// Look for a new picture more often than they arrive, so none is missed
    private let pollsPerFrame = 2.0
    /// Frames in a contact sheet for Claude (enough to see motion, small enough to stay one image)
    private let sheetFrames = 8
    private let sheetColumns = 4
    /// A saved video can be longer than a clip, so show more of it
    private let savedVideoFrames = 12
    private let sheetCellWidth: CGFloat = 400
    private let sheetJPEGQuality: CGFloat = 0.7
    /// Keep the glasses camera awake while recording (its idle timer is 15 s)
    private let keepAliveInterval: TimeInterval = 5
    /// H.264 needs even dimensions
    private let dimensionAlignment = 2

    private var isRecording = false

    // MARK: Video to the photo library

    /// Record `seconds` of video from `source` and save it to Photos. Returns a short result for Claude.
    func recordVideo(from source: any FrameSource, seconds: Int) async -> ActionResult {
        let duration = Self.clamp(seconds, Self.minVideoSeconds, Self.maxVideoSeconds)
        let url: URL
        let details: String
        do {
            (url, details) = try await writeVideo(from: source, seconds: duration)
        } catch {
            return ActionResult(ok: false, message: error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return ActionResult(ok: false, message: "No access to Photos – allow it in iOS Settings for RayBan Claude")
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
            }
            return ActionResult(ok: true, message: "Video of \(duration) s saved to the photo library (\(details))")
        } catch {
            print("[Video] Not saved: \(error.localizedDescription)")
            return ActionResult(ok: false, message: "Video could not be saved")
        }
    }

    /// Records for `seconds` of wall-clock time: every frame is stamped with its real time, so the video
    /// always lasts as long as asked (the first build counted frames and came out far too short).
    /// Sound comes from the current microphone (the glasses over Bluetooth when they are connected).
    private func writeVideo(from source: any FrameSource, seconds: Int) async throws -> (url: URL, details: String) {
        guard !isRecording else { throw RecorderError.busy }
        isRecording = true
        defer { isRecording = false }
        guard await source.ensureStreaming() else { throw RecorderError.cameraNotReady }

        let tmp = FileManager.default.temporaryDirectory
        let videoURL = tmp.appendingPathComponent("raybanclaude-\(UUID().uuidString)-video.mp4")
        let audio = startAudio(in: tmp, seconds: seconds)
        var writer: FrameWriter?
        var pictures = 0
        let pollInterval = 1.0 / (Double(framesPerSecond) * pollsPerFrame)
        let start = Date()
        let deadline = start.addingTimeInterval(TimeInterval(seconds))
        var lastKeepAlive = start
        var lastImage: CGImage?
        var lastFed: UIImage?
        while Date() < deadline, !Task.isCancelled {
            if let image = source.latestImage, image !== lastFed, let cgImage = Self.cgImage(of: image) {
                lastFed = image
                lastImage = cgImage
                pictures += 1
                if writer == nil {
                    writer = try FrameWriter(url: videoURL, width: align(cgImage.width), height: align(cgImage.height))
                }
                writer?.append(cgImage, at: Date().timeIntervalSince(start))
            }
            if Date().timeIntervalSince(lastKeepAlive) > keepAliveInterval {
                source.prepareCapture()
                lastKeepAlive = Date()
            }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        let audioURL = audio?.stop()
        guard let writer, let lastImage else { throw RecorderError.noFrames(source.frameDiagnostics) }
        // Close on the last picture at the full length, even if the camera stopped sending early
        writer.append(lastImage, at: TimeInterval(seconds))
        try await writer.finish()
        // What really arrived over Bluetooth – shows whether the high setting helps
        let details = "\(lastImage.width)×\(lastImage.height), \(pictures / max(seconds, 1)) pictures/s"
        guard let audioURL else { return (videoURL, details + ", no sound") }
        let merged = tmp.appendingPathComponent("raybanclaude-\(UUID().uuidString).mp4")
        if await Self.merge(video: videoURL, audio: audioURL, into: merged) {
            try? FileManager.default.removeItem(at: videoURL)
            try? FileManager.default.removeItem(at: audioURL)
            return (merged, details)
        }
        try? FileManager.default.removeItem(at: audioURL)
        return (videoURL, details + ", no sound")
    }

    /// Frames from the glasses can be CIImage-backed (no `cgImage`): render those once.
    private static func cgImage(of image: UIImage) -> CGImage? {
        if let cg = image.cgImage { return cg }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }.cgImage
    }

    // MARK: Sound

    private final class AudioTake {
        let recorder: AVAudioRecorder
        let url: URL
        init(recorder: AVAudioRecorder, url: URL) { self.recorder = recorder; self.url = url }
        func stop() -> URL? {
            recorder.stop()
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return size > 0 ? url : nil
        }
    }

    /// Record the microphone in parallel (AAC). Without permission or input the video simply has no sound.
    private func startAudio(in folder: URL, seconds: Int) -> AudioTake? {
        guard AVAudioApplication.shared.recordPermission == .granted else { return nil }
        let url = folder.appendingPathComponent("raybanclaude-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        guard let recorder = try? AVAudioRecorder(url: url, settings: settings),
              recorder.record(forDuration: TimeInterval(seconds)) else { return nil }
        return AudioTake(recorder: recorder, url: url)
    }

    /// Put the sound under the picture in one MP4
    private static func merge(video: URL, audio: URL, into output: URL) async -> Bool {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        guard let videoTrack = try? await videoAsset.loadTracks(withMediaType: .video).first,
              let audioTrack = try? await audioAsset.loadTracks(withMediaType: .audio).first,
              let duration = try? await videoAsset.load(.duration),
              let audioDuration = try? await audioAsset.load(.duration),
              let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return false }
        do {
            try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: videoTrack, at: .zero)
            try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(duration, audioDuration)),
                                          of: audioTrack, at: .zero)
        } catch {
            return false
        }
        // Copy the picture unchanged; compress it a second time only if that fails
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            try? FileManager.default.removeItem(at: output)
            guard let export = AVAssetExportSession(asset: composition, presetName: preset) else { continue }
            export.outputURL = output
            export.outputFileType = .mp4
            await export.export()
            if export.status == .completed { return true }
        }
        return false
    }

    private func align(_ value: Int) -> Int {
        value - value % dimensionAlignment
    }

    // MARK: Contact sheet for Claude

    /// Sample frames over `seconds` and return one JPEG grid (time runs left to right, top to bottom).
    func contactSheet(from source: any FrameSource, seconds: Int) async throws -> (jpeg: Data, frames: Int, seconds: Int) {
        guard !isRecording else { throw RecorderError.busy }
        isRecording = true
        defer { isRecording = false }
        let duration = Self.clamp(seconds, Self.minClipSeconds, Self.maxClipSeconds)
        guard await source.ensureStreaming() else { throw RecorderError.cameraNotReady }

        let step = Double(duration) / Double(sheetFrames)
        var frames: [(image: UIImage, time: Double)] = []
        let start = Date()
        for index in 0..<sheetFrames {
            let due = Double(index) * step
            let wait = due - Date().timeIntervalSince(start)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            if let image = source.latestImage {
                frames.append((image, Date().timeIntervalSince(start)))
            }
            source.prepareCapture()
        }
        guard !frames.isEmpty else { throw RecorderError.noFrames(source.frameDiagnostics) }
        guard let jpeg = renderSheet(frames) else { throw RecorderError.writerFailed("contact sheet") }
        return (jpeg, frames.count, duration)
    }

    // MARK: Newest video from the photo library

    /// Frames spread over the newest video in Photos (e.g. filmed with the glasses' own button and imported by Meta AI).
    /// Needs read access to the library; iOS asks once. `asset` is returned so its sound can be transcribed.
    func lastVideoSheet() async throws -> (jpeg: Data, frames: Int, seconds: Int, date: Date?, asset: AVAsset) {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { throw RecorderError.noLibraryAccess }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        guard let saved = PHAsset.fetchAssets(with: .video, options: options).firstObject else {
            throw RecorderError.noSavedVideo(limited: status == .limited)
        }
        guard let asset = await Self.loadVideo(saved) else { throw RecorderError.unreadableVideo }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true // upright, however it was filmed
        generator.maximumSize = CGSize(width: sheetCellWidth * 2, height: sheetCellWidth * 2)
        let step = saved.duration / Double(savedVideoFrames)
        var frames: [(image: UIImage, time: Double)] = []
        for index in 0..<savedVideoFrames {
            // Middle of each section: the very first and last pictures are often black or blurred
            let time = CMTime(seconds: (Double(index) + 0.5) * step, preferredTimescale: 600)
            if let picture = try? await generator.image(at: time) {
                frames.append((UIImage(cgImage: picture.image), picture.actualTime.seconds))
            }
        }
        guard !frames.isEmpty, let jpeg = renderSheet(frames) else { throw RecorderError.unreadableVideo }
        return (jpeg, frames.count, Int(saved.duration.rounded()), saved.creationDate, asset)
    }

    /// Loads the video, from iCloud if it is no longer on the iPhone
    private static func loadVideo(_ asset: PHAsset) async -> AVAsset? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { video, _, _ in
                continuation.resume(returning: video)
            }
        }
    }

    private func renderSheet(_ frames: [(image: UIImage, time: Double)]) -> Data? {
        guard let first = frames.first?.image, first.size.width > 0 else { return nil }
        let cellHeight = sheetCellWidth * first.size.height / first.size.width
        let columns = min(sheetColumns, frames.count)
        let rows = (frames.count + columns - 1) / columns
        let size = CGSize(width: sheetCellWidth * CGFloat(columns), height: cellHeight * CGFloat(rows))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sheet = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 22, weight: .bold),
                .foregroundColor: UIColor.white,
                .backgroundColor: UIColor.black.withAlphaComponent(0.6),
            ]
            for (index, frame) in frames.enumerated() {
                let origin = CGPoint(x: CGFloat(index % columns) * sheetCellWidth, y: CGFloat(index / columns) * cellHeight)
                frame.image.draw(in: CGRect(origin: origin, size: CGSize(width: sheetCellWidth, height: cellHeight)))
                let label = String(format: " %d · %.1f s ", index + 1, frame.time)
                label.draw(at: CGPoint(x: origin.x + 6, y: origin.y + 6), withAttributes: attributes)
            }
        }
        return sheet.jpegData(compressionQuality: sheetJPEGQuality)
    }

    private static func clamp(_ value: Int, _ low: Int, _ high: Int) -> Int {
        min(max(value, low), high)
    }
}

/// AVAssetWriter wrapper: H.264 MP4 from CGImages, written on its own queue.
private final class FrameWriter: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let queue = DispatchQueue(label: "raybanclaude.video.writer")
    /// Presentation times in 1/600 s (the usual video timescale)
    private let timescale: Int32 = 600
    private let width: Int
    private let height: Int
    /// Last time handed to the writer – times must strictly increase
    private var lastTime: Int64 = -1
    /// Wait up to 20 × 10 ms for the encoder before giving up on a picture
    private static let maxReadyWaits = 20
    private static let readyWaitMicros: useconds_t = 10_000
    /// 8 Mbit/s: well above the Bluetooth stream, so saving loses almost nothing
    private static let bitRate = 8_000_000

    init(url: URL, width: Int, height: Int) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: Self.bitRate],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw VideoClipRecorder.RecorderError.writerFailed("no video input") }
        writer.add(input)
        guard writer.startWriting() else {
            throw VideoClipRecorder.RecorderError.writerFailed(writer.error?.localizedDescription ?? "start")
        }
        writer.startSession(atSourceTime: .zero)
        self.width = width
        self.height = height
    }

    /// Add a picture shown from `seconds` after the start
    func append(_ image: CGImage, at seconds: TimeInterval) {
        let value = Int64(seconds * Double(timescale))
        queue.async { [self] in
            // Give the encoder a moment instead of dropping the picture (dropped pictures made the first videos short)
            var waits = 0
            while !input.isReadyForMoreMediaData, waits < Self.maxReadyWaits {
                usleep(Self.readyWaitMicros)
                waits += 1
            }
            guard value > lastTime, input.isReadyForMoreMediaData, let buffer = pixelBuffer(from: image) else { return }
            if adaptor.append(buffer, withPresentationTime: CMTime(value: value, timescale: timescale)) {
                lastTime = value
            }
        }
    }

    func finish() async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                input.markAsFinished()
                writer.finishWriting { continuation.resume() }
            }
        }
        if writer.status != .completed {
            throw VideoClipRecorder.RecorderError.writerFailed(writer.error?.localizedDescription ?? "unknown")
        }
    }

    private func pixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}

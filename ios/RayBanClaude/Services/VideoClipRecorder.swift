import AVFoundation
import Photos
import UIKit

/// Short videos from the current camera (glasses or iPhone), built from the live video frames.
///
/// Two uses:
/// - `recordVideo` – "film this": writes an MP4 (no sound) and saves it to the photo library.
/// - `contactSheet` – "watch what happens": samples a few frames over a few seconds and lays them out
///   in one JPEG grid, so Claude (which reads images, not videos) can follow the motion.
///
/// The glasses stream runs at 15 frames/s in medium resolution (see `RayBanManager.streamConfig`),
/// so the video has that quality – the glasses' own recording button still makes better videos.
@MainActor
final class VideoClipRecorder {
    enum RecorderError: LocalizedError {
        case cameraNotReady
        case noFrames
        case writerFailed(String)
        case busy

        var errorDescription: String? {
            switch self {
            case .cameraNotReady: return "Camera not ready – are the glasses connected?"
            case .noFrames: return "No video frames arrived from the camera"
            case .writerFailed(let reason): return "Video could not be written: \(reason)"
            case .busy: return "A video is already being recorded"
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
    private let framesPerSecond: Int32 = 15
    /// Frames in a contact sheet for Claude (enough to see motion, small enough to stay one image)
    private let sheetFrames = 8
    private let sheetColumns = 4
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
        do {
            url = try await writeVideo(from: source, seconds: duration)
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
            return ActionResult(ok: true, message: "Video of \(duration) s saved to the photo library (no sound)")
        } catch {
            print("[Video] Not saved: \(error.localizedDescription)")
            return ActionResult(ok: false, message: "Video could not be saved")
        }
    }

    private func writeVideo(from source: any FrameSource, seconds: Int) async throws -> URL {
        guard !isRecording else { throw RecorderError.busy }
        isRecording = true
        defer { isRecording = false }
        guard await source.ensureStreaming() else { throw RecorderError.cameraNotReady }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("raybanclaude-\(UUID().uuidString).mp4")
        var writer: FrameWriter?
        let frameInterval = 1.0 / Double(framesPerSecond)
        let totalFrames = seconds * Int(framesPerSecond)
        var lastKeepAlive = Date()
        var frameIndex = 0
        while frameIndex < totalFrames, !Task.isCancelled {
            if let image = source.latestImage, let cgImage = image.cgImage {
                if writer == nil {
                    writer = try FrameWriter(url: url, width: align(cgImage.width), height: align(cgImage.height),
                                             framesPerSecond: framesPerSecond)
                }
                writer?.append(cgImage, frame: Int64(frameIndex))
                frameIndex += 1
            }
            if Date().timeIntervalSince(lastKeepAlive) > keepAliveInterval {
                source.prepareCapture()
                lastKeepAlive = Date()
            }
            try? await Task.sleep(nanoseconds: UInt64(frameInterval * 1_000_000_000))
        }
        guard let writer, frameIndex > 0 else { throw RecorderError.noFrames }
        try await writer.finish()
        return url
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
        guard !frames.isEmpty else { throw RecorderError.noFrames }
        guard let jpeg = renderSheet(frames) else { throw RecorderError.writerFailed("contact sheet") }
        return (jpeg, frames.count, duration)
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
    private let timescale: Int32
    private let width: Int
    private let height: Int

    init(url: URL, width: Int, height: Int, framesPerSecond: Int32) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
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
        timescale = framesPerSecond
        self.width = width
        self.height = height
    }

    func append(_ image: CGImage, frame: Int64) {
        queue.async { [self] in
            guard input.isReadyForMoreMediaData, let buffer = pixelBuffer(from: image) else { return }
            adaptor.append(buffer, withPresentationTime: CMTime(value: frame, timescale: timescale))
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

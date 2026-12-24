import CoreMedia
import UIKit
import VideoToolbox

/// Turns the compressed `hvc1` frames of the glasses into pictures.
///
/// With `.hvc1` the SDK delivers compressed HEVC and `makeUIImage()` returns nothing – the app has to decode
/// `sampleBuffer` itself (Meta's camera-streaming guide). One decoder per camera; it must see every frame,
/// because each picture builds on the ones before it.
final class HEVCFrameDecoder: @unchecked Sendable {
    /// HEVC NAL unit types a decoder can start from (BLA, IDR, CRA)
    private static let keyframeTypes: ClosedRange<UInt8> = 16...21
    /// HVCC format: 4-byte big-endian length before every NAL unit
    private static let lengthPrefixSize = 4
    /// Rebuild the decoder after this many errors in a row
    private static let maxFailures = 3

    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var needsKeyframe = true
    private var failures = 0
    private var received = 0
    private var decoded = 0

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// For error messages: tells "nothing arrived" apart from "arrived but could not be decoded"
    var summary: String {
        lock.lock(); defer { lock.unlock() }
        return "\(received) frames received, \(decoded) decoded"
    }

    /// The picture of this frame, or nil (no keyframe yet, or a decoding error)
    func image(from sample: CMSampleBuffer, ready: UIImage?) -> UIImage? {
        lock.lock(); defer { lock.unlock() }
        received += 1
        // `.raw` frames are already pictures
        if let ready {
            decoded += 1
            return ready
        }
        guard CMSampleBufferGetDataBuffer(sample) != nil,
              let newFormat = CMSampleBufferGetFormatDescription(sample) else { return nil }
        if let session, !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: newFormat) {
            reset()
        }
        if session == nil { makeSession(for: newFormat) }
        guard let session else { return nil }
        if needsKeyframe {
            guard Self.isKeyframe(sample) else { return nil }
        }

        // Without the asynchronous flag the handler runs before the call returns
        nonisolated(unsafe) var pixels: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, buffer, _, _ in
            if status == noErr { pixels = buffer }
        }
        guard status == noErr, let pixels else {
            failures += 1
            if failures >= Self.maxFailures { reset() }
            return nil
        }
        failures = 0
        needsKeyframe = false
        var cgImage: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &cgImage)
        guard let cgImage else { return nil }
        decoded += 1
        return UIImage(cgImage: cgImage)
    }

    private func makeSession(for newFormat: CMFormatDescription) {
        // Software decoding: iOS ends hardware sessions as soon as the app goes to the background
        let decoder = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: false] as CFDictionary
        let output = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: newFormat, decoderSpecification: decoder,
            imageBufferAttributes: output, outputCallback: nil, decompressionSessionOut: &created
        )
        guard status == noErr else {
            print("[Glasses] Video decoder not available (\(status))")
            return
        }
        session = created
        needsKeyframe = true
        failures = 0
    }

    private func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        needsKeyframe = true
        failures = 0
    }

    private static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let data = CMSampleBufferGetDataBuffer(sample) else { return false }
        let total = CMBlockBufferGetDataLength(data)
        var offset = 0
        while offset + lengthPrefixSize < total {
            var prefix: UInt32 = 0
            var header: UInt8 = 0
            guard CMBlockBufferCopyDataBytes(data, atOffset: offset, dataLength: lengthPrefixSize, destination: &prefix) == noErr,
                  CMBlockBufferCopyDataBytes(data, atOffset: offset + lengthPrefixSize, dataLength: 1, destination: &header) == noErr
            else { return false }
            // NAL header: 1 bit zero, 6 bits type, 1 bit layer
            if keyframeTypes.contains((header >> 1) & 0x3F) { return true }
            let length = Int(UInt32(bigEndian: prefix))
            guard length > 0 else { return false }
            offset += lengthPrefixSize + length
        }
        return false
    }
}

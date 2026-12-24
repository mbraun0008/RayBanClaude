import AVFoundation
import MediaPlayer
import UIKit

/// Sets the volume by voice ("volume to maximum").
///
/// iOS has no public call for this. The usual way is the slider inside Apple's `MPVolumeView`, which must sit in
/// a window. It can stop working with any iOS version, so the result is always checked against the real volume.
@MainActor
final class VolumeControl {
    static let shared = VolumeControl()

    private let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 100, height: 40))
    /// The slider appears and takes effect a moment later
    private let settleDelay: UInt64 = 300_000_000 // 0.3 s
    private let maxChecks = 5
    /// iOS moves in steps of 1/16 – anything closer counts as reached
    private let tolerance = 7

    private var currentPercent: Int {
        Int((AVAudioSession.sharedInstance().outputVolume * 100).rounded())
    }

    /// Neither value: only read the current volume
    func apply(percent: Int?, change: Int?) async -> ActionResult {
        guard percent != nil || change != nil else {
            return ActionResult(ok: true, message: "Volume: \(currentPercent) %")
        }
        let target = min(max(percent ?? currentPercent + (change ?? 0), 0), 100)
        guard attachToWindow() else {
            return ActionResult(ok: false, message: "Volume can only be changed while the app is open on the screen")
        }
        try? await Task.sleep(nanoseconds: settleDelay)
        guard let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else {
            return ActionResult(ok: false, message: "iOS does not let the app change the volume (now \(currentPercent) %)")
        }
        slider.setValue(Float(target) / 100, animated: false)
        slider.sendActions(for: .valueChanged)
        for _ in 0..<maxChecks {
            try? await Task.sleep(nanoseconds: settleDelay)
            if abs(currentPercent - target) <= tolerance {
                return ActionResult(ok: true, message: "Volume: \(currentPercent) %")
            }
        }
        return ActionResult(ok: false, message: "Volume did not change (still \(currentPercent) %)")
    }

    private func attachToWindow() -> Bool {
        if volumeView.window != nil { return true }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return false }
        volumeView.alpha = 0.01
        volumeView.isUserInteractionEnabled = false
        window.addSubview(volumeView)
        return true
    }
}

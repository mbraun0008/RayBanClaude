import Foundation

/// Estimated time until the glasses are empty
struct BatteryEstimate: Equatable {
    let remaining: TimeInterval
    /// true = from the drain just measured, false = from the manufacturer's figure for typical use
    let isMeasured: Bool

    /// "5 h 30 min", rounded to 10 minutes (it is only an estimate)
    var text: String {
        let minutes = Int((remaining / 600).rounded()) * 10
        if minutes < 10 { return "less than 10 min" }
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// For the status bar: "~5 h" or "~40 min"
    var shortText: String {
        remaining < 3600 ? "~\(max(Int((remaining / 600).rounded()) * 10, 5)) min" : "~\(Int((remaining / 3600).rounded())) h"
    }

    var basis: String {
        isMeasured ? "from the current use" : "from Meta's figure of 8 h for a full charge in typical use"
    }
}

/// Learns from the levels the glasses report how fast they drain. The SDK only gives the level, no remaining time.
struct BatteryEstimator: Codable {
    struct Sample: Codable {
        let date: Date
        let level: Int
    }

    private(set) var samples: [Sample] = []

    /// Meta: up to 8 h of typical use (Ray-Ban Meta Gen 2)
    static let ratedDuration: TimeInterval = 8 * 3600
    /// Longer without a reading: the glasses may have been off or in the case
    private static let maxGap: TimeInterval = 60 * 60
    /// Only the recent use counts
    private static let window: TimeInterval = 2 * 60 * 60
    /// The same level again is only noted this often
    private static let repeatInterval: TimeInterval = 5 * 60
    /// Less than this is too little to calculate with
    private static let minSpan: TimeInterval = 10 * 60
    private static let minDrop = 2
    private static let maxSamples = 150

    mutating func add(level: Int, at date: Date) {
        if let last = samples.last {
            let gap = date.timeIntervalSince(last.date)
            if level > last.level || gap > Self.maxGap || gap < 0 {
                samples = [] // charged, switched off for a while or clock changed
            } else if level == last.level, gap < Self.repeatInterval {
                return
            }
        }
        samples.append(Sample(date: date, level: level))
        samples.removeAll { date.timeIntervalSince($0.date) > Self.window }
        if samples.count > Self.maxSamples { samples.removeFirst(samples.count - Self.maxSamples) }
    }

    func estimate(level: Int) -> BatteryEstimate {
        let share = Double(max(level, 0)) / 100
        guard let perSecond = measuredDrain else {
            return BatteryEstimate(remaining: Self.ratedDuration * share, isMeasured: false)
        }
        // Hardly any use must not promise days
        return BatteryEstimate(remaining: min(Double(max(level, 0)) / perSecond, Self.ratedDuration * 1.5 * share), isMeasured: true)
    }

    /// Percentage points per second, from the first change of level to the last: only at a change is the exact level known
    private var measuredDrain: Double? {
        let changes = zip(samples.dropFirst(), samples).filter { $0.level != $1.level }.map(\.0)
        guard let first = changes.first, let last = changes.last else { return nil }
        let span = last.date.timeIntervalSince(first.date)
        let drop = first.level - last.level
        guard span >= Self.minSpan, drop >= Self.minDrop else { return nil }
        return Double(drop) / span
    }
}

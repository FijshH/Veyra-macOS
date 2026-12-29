// SPDX-License-Identifier: GPL-3.0-only
// End-to-end ML frame-generation latency gate.
//
// On hardware where VideoToolbox ML interpolation exceeds one display refresh period (e.g. ~18.3 ms
// median at 1080p on base M6 Mac mini at 60 Hz / 16.7 ms), generated midframes arrive after the next
// vsync slot and force an uneven 33 ms / 16.7 ms cadence while the HUD still claims "Active 2x".
//
// This gate measures real end-to-end latency (submit -> completion callback) with an EMA. After a
// short warm-up (to skip model load), if the EMA exceeds `thresholdMultiplier * refreshPeriod`, it
// triggers a coordinated bypass so callers disable BOTH frame generation and 60->30 dedup (or switch
// to even 30 fps Hold pacing) rather than silently dropping real content frames.

import Foundation

public struct FrameLatencyGateConfig: Sendable, Equatable {
    /// Bypass when end-to-end ML latency EMA exceeds this multiple of the display refresh interval.
    public var thresholdMultiplier: Double = 1.02
    /// Initial completed midframes ignored so one-time VT model/pipeline warmup does not trip the gate.
    public var warmupSamples: Int = 3
    /// Post-warmup completed midframes required before the EMA can trigger a bypass.
    public var evaluationSamples: Int = 16
    /// EMA smoothing factor for latency samples (0 < emaAlpha <= 1).
    public var emaAlpha: Double = 0.2

    public init(
        thresholdMultiplier: Double = 1.02,
        warmupSamples: Int = 3,
        evaluationSamples: Int = 16,
        emaAlpha: Double = 0.2
    ) {
        self.thresholdMultiplier = thresholdMultiplier
        self.warmupSamples = warmupSamples
        self.evaluationSamples = evaluationSamples
        self.emaAlpha = emaAlpha
    }
}

public final class FrameLatencyGate {
    public var config: FrameLatencyGateConfig
    public var enabled: Bool = true

    public private(set) var totalSamples: Int = 0
    public private(set) var evaluatedSamples: Int = 0
    public private(set) var emaEndToEndMs: Double = 0
    public private(set) var emaProcessMs: Double = 0
    public private(set) var lastEndToEndMs: Double = 0
    public private(set) var lastProcessMs: Double = 0
    public private(set) var isBypassed: Bool = false
    public private(set) var bypassedAtEmaMs: Double = 0
    public private(set) var bypassedRefreshMs: Double = 0
    public private(set) var bypassReason: String?

    public init(config: FrameLatencyGateConfig = FrameLatencyGateConfig()) {
        self.config = config
    }

    public func reset() {
        totalSamples = 0
        evaluatedSamples = 0
        emaEndToEndMs = 0
        emaProcessMs = 0
        lastEndToEndMs = 0
        lastProcessMs = 0
        isBypassed = false
        bypassedAtEmaMs = 0
        bypassedRefreshMs = 0
        bypassReason = nil
    }

    /// Records one completed midframe latency sample.
    /// - Parameters:
    ///   - endToEndMs: Wall time from capture-side dispatch to midframe completion callback.
    ///   - processMs: Internal VideoToolbox `process()` call time (ms).
    ///   - refreshInterval: Display refresh period in seconds (e.g. `1/60` = 0.01667).
    /// - Returns: `true` only on the transition into bypassed state.
    @discardableResult
    public func recordSample(endToEndMs: Double, processMs: Double, refreshInterval: Double) -> Bool {
        guard endToEndMs.isFinite, endToEndMs > 0 else { return false }
        totalSamples += 1
        lastEndToEndMs = endToEndMs
        if processMs.isFinite && processMs > 0 {
            lastProcessMs = processMs
            emaProcessMs = emaProcessMs == 0
                ? processMs
                : emaProcessMs * (1.0 - config.emaAlpha) + processMs * config.emaAlpha
        }

        // Skip the initial warm-up frames so model load / first shader JIT does not skew the EMA.
        if totalSamples <= config.warmupSamples {
            return false
        }

        evaluatedSamples += 1
        emaEndToEndMs = emaEndToEndMs == 0
            ? endToEndMs
            : emaEndToEndMs * (1.0 - config.emaAlpha) + endToEndMs * config.emaAlpha

        guard enabled, !isBypassed, refreshInterval > 0.004 && refreshInterval < 0.05 else {
            return false
        }

        let refreshMs = refreshInterval * 1000.0
        let budgetMs = refreshMs * config.thresholdMultiplier
        if evaluatedSamples >= config.evaluationSamples && emaEndToEndMs > budgetMs {
            isBypassed = true
            bypassedAtEmaMs = emaEndToEndMs
            bypassedRefreshMs = refreshMs
            let hz = Int((1.0 / refreshInterval).rounded())
            bypassReason = String(
                format: "ML %.1f ms > %.1f ms @ %d Hz",
                emaEndToEndMs,
                refreshMs,
                hz
            )
            return true
        }
        return false
    }
}

/// True display-scanout metrics derived from `CAMetalDrawable.presentedTime` timestamps.
/// Uses a contiguous/rolling window (upstream v2.2.4 approach) so reported FPS and 1% Low reflect
/// what actually hit the panel instead of CPU submit rate.
public final class ScanoutMetrics {
    public private(set) var presentedTimes: [Double] = []
    public private(set) var intervalsMs: [Double] = []
    public let maxIntervals = 180

    public init() {}

    public func reset() {
        presentedTimes.removeAll(keepingCapacity: true)
        intervalsMs.removeAll(keepingCapacity: true)
    }

    public func record(presentedTime: Double) {
        guard presentedTime.isFinite && presentedTime > 0 else { return }
        if let last = presentedTimes.last {
            let dtMs = (presentedTime - last) * 1000.0
            if dtMs > 0 && dtMs < 500.0 {
                intervalsMs.append(dtMs)
                if intervalsMs.count > maxIntervals {
                    intervalsMs.removeFirst(intervalsMs.count - maxIntervals)
                }
            } else if dtMs <= 0 || dtMs >= 500.0 {
                // Discontinuity (sleep, display switch, source restart)
                intervalsMs.removeAll(keepingCapacity: true)
            }
        }
        presentedTimes.append(presentedTime)
        let cutoff = presentedTime - 1.2
        if presentedTimes.count > 120 || (presentedTimes.first ?? presentedTime) < cutoff {
            presentedTimes.removeAll { $0 < cutoff }
        }
    }

    /// True scanout FPS over the most recent 1.0 s ending at `now` (or latest recorded present).
    public func scanoutFPS(referenceNow: Double? = nil) -> Double {
        guard let anchor = referenceNow ?? presentedTimes.last else { return 0 }
        let cutoff = anchor - 1.0
        return Double(presentedTimes.reduce(0) { $0 + ($1 >= cutoff && $1 <= anchor + 0.05 ? 1 : 0) })
    }

    /// p99 scanout frame interval (ms) across the rolling window.
    public func p99IntervalMs() -> Double {
        guard !intervalsMs.isEmpty else { return 0 }
        let sorted = intervalsMs.sorted()
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * 0.99)))
        return sorted[idx]
    }

    /// True scanout 1% Low FPS (inverse of p99 present interval, smoothed across worst samples).
    public func onePercentLowFPS() -> Double {
        guard intervalsMs.count >= 10 else { return 0 }
        let sorted = intervalsMs.sorted(by: >)
        let worstCount = max(1, sorted.count / 100)
        var sum = 0.0
        for i in 0..<worstCount { sum += sorted[i] }
        let avgWorstMs = sum / Double(worstCount)
        return avgWorstMs > 0 ? 1000.0 / avgWorstMs : 0
    }

    /// Percentage of intervals strictly above `thresholdMs` (e.g. 22 ms for 60 Hz judder checks).
    public func percentOver(ms thresholdMs: Double) -> Double {
        guard !intervalsMs.isEmpty else { return 0 }
        let over = intervalsMs.reduce(0) { $0 + ($1 > thresholdMs ? 1 : 0) }
        return Double(over) * 100.0 / Double(intervalsMs.count)
    }
}

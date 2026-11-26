// SPDX-License-Identifier: GPL-3.0-only
// Faithful Swift port of Veyra's src/core/SceneCadenceAnalyzer.cpp.
// Detects duplicate frames (Xbox Series S 30fps over 60Hz HDMI capture),
// tolerates camera flashes, and flags hard scene cuts to guard Frame Generation.

import Foundation

public struct CadenceConfig: Sendable {
    public var duplicateSadThreshold: Double = 0.0045
    public var duplicatePtsWindowUs: Double = 25_000.0
    public var flashSadThreshold: Double = 0.14
    public var flashHistogramThreshold: Double = 0.12
    public var sceneCutSadThreshold: Double = 0.18
    public var sceneCutHistogramThreshold: Double = 0.25
    public var replacementSadThreshold: Double = 0.09
    public var replacementHistogramThreshold: Double = 0.55
    public var cadenceBreakPtsJitterUs: Double = 8_000.0

    public init() {}
}

public struct CadenceAnalysisResult: Sendable {
    public var frameId: UInt64 = 0
    public var sadScore: Double = 0
    public var histogramDistance: Double = 0
    public var ptsDeltaUs: Double = 0
    public var isDuplicate: Bool = false
    public var isFlash: Bool = false
    public var isSceneCut: Bool = false
    public var isCadenceBreak: Bool = false
}

public final class SceneCadenceAnalyzer {
    public var config: CadenceConfig
    private var hasBaseline = false
    private var prevHistogram: [Double] = []
    private var prevPtsUs: UInt64 = 0
    private var cadenceIntervals: [Double] = Array(repeating: 0, count: 9)
    private var cadencePosition = 0
    private var cadenceCount = 0

    public private(set) var duplicateCount: UInt64 = 0
    public private(set) var flashCount: UInt64 = 0
    public private(set) var sceneCutCount: UInt64 = 0

    public init(config: CadenceConfig = CadenceConfig()) {
        self.config = config
    }

    public func reset() {
        hasBaseline = false
        prevHistogram.removeAll(keepingCapacity: true)
        prevPtsUs = 0
        cadenceIntervals = Array(repeating: 0, count: 9)
        cadencePosition = 0
        cadenceCount = 0
    }

    private func histogramDistance(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1.0 }
        var sum = 0.0
        for i in 0..<a.count {
            sum += abs(a[i] - b[i])
        }
        return sum * 0.5
    }

    public func analyze(
        frameId: UInt64,
        histogram: [Double],
        sad: Double,
        ptsUs: UInt64,
        sourceStep: UInt64 = 1
    ) -> CadenceAnalysisResult {
        var result = CadenceAnalysisResult(frameId: frameId, sadScore: sad)

        if !hasBaseline {
            prevHistogram = histogram
            prevPtsUs = ptsUs
            hasBaseline = true
            return result
        }

        result.histogramDistance = histogramDistance(histogram, prevHistogram)
        result.ptsDeltaUs = ptsUs > prevPtsUs ? Double(ptsUs - prevPtsUs) : 0

        if sad < config.duplicateSadThreshold && result.ptsDeltaUs < config.duplicatePtsWindowUs {
            result.isDuplicate = true
            duplicateCount += 1
        } else if sad > config.flashSadThreshold && result.histogramDistance < config.flashHistogramThreshold {
            result.isFlash = true
            flashCount += 1
        } else if (sad > config.sceneCutSadThreshold && result.histogramDistance > config.sceneCutHistogramThreshold) ||
                  (sad > config.replacementSadThreshold && result.histogramDistance > config.replacementHistogramThreshold) {
            result.isSceneCut = true
            sceneCutCount += 1
        }

        var cadenceDeltaUs = 0.0
        if result.ptsDeltaUs > 0 && result.ptsDeltaUs < 1e15 {
            cadenceDeltaUs = result.ptsDeltaUs / Double(max(sourceStep, 1))
            if cadenceCount > 0 {
                let slice = cadenceIntervals[0..<cadenceCount].sorted()
                let median = slice[cadenceCount / 2]
                result.isCadenceBreak = cadenceDeltaUs > median * 3.0 + config.cadenceBreakPtsJitterUs
            }
        }

        if !result.isDuplicate {
            prevHistogram = histogram
            prevPtsUs = ptsUs
        }

        if cadenceDeltaUs > 0 && !result.isDuplicate {
            cadenceIntervals[cadencePosition] = cadenceDeltaUs
            cadencePosition = (cadencePosition + 1) % cadenceIntervals.count
            if cadenceCount < cadenceIntervals.count {
                cadenceCount += 1
            }
        }

        return result
    }
}

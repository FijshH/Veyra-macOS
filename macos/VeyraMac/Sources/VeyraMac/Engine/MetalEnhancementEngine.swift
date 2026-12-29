// SPDX-License-Identifier: GPL-3.0-only
// Core Apple Silicon Metal + MetalFX + VideoToolbox ML Enhancement Pipeline for Veyra macOS.
//
// Threading model
//  * capture queue   : submitIncomingFrame (copy into own pool, CPU cadence analysis, pacer submit)
//  * VT ML queue     : midframe completion -> pacer
//  * render thread   : renderTick (display-link driven, never the main thread)
//  * main thread     : settings, screenshots, display headroom / drawable size updates
// Everything shared is guarded by `stateLock`; render-only state lives on the render thread.
//
// GPU model
//  * 3 working sets (slots) + DispatchSemaphore(3): a slot is never rewritten while the GPU may still
//    read it; CVPixelBuffers and CVMetalTextures are retained until the command buffer completes.
//  * A display tick with no new frame and no setting change does ZERO GPU work. If only presentation
//    parameters change (window size, split position), the cached enhanced texture is re-presented.

import Foundation
import Metal
import MetalFX
import CoreVideo
import CoreMedia
import QuartzCore
import AppKit
import simd

// Mirrors structs in VeyraShaders.metal byte-for-byte.
struct FrontEndParamsGPU {
    var width: UInt32
    var height: UInt32
    var sourceMode: UInt32
    var fullRange: UInt32
    var colorSpace: UInt32
    var denoiseEnabled: UInt32
    var gradeEnabled: UInt32
    var writeOriginal: UInt32
    var writeLumaAlpha: UInt32
    var lumaStrength: Float
    var chromaStrength: Float
    var outputGamma: UInt32
}

struct ColorGradeParamsGPU {
    var width: UInt32
    var height: UInt32
    var exposure: Float
    var contrast: Float
    var saturation: Float
    var vibrance: Float
    var temperature: Float
    var tint: Float
    var shadows: Float
    var highlights: Float
    var edrBoost: Float
    var edrHeadroom: Float
    var lutStrength: Float
    var lutEnabled: UInt32
    var lutSize: UInt32
    var pad0: Float = 0
    var lutDomainMin: SIMD4<Float>
    var lutDomainMax: SIMD4<Float>
}

struct DetailParamsGPU {
    var width: UInt32
    var height: UInt32
    var textureAmount: Float
    var clarityAmount: Float
    var dehazeAmount: Float
    var ringRadius: Float
    var writeLumaAlpha: UInt32
    var pad1: Float = 0
}

struct FxaaParamsGPU {
    var width: UInt32
    var height: UInt32
    var invWidth: Float
    var invHeight: Float
    var preset: UInt32
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0
}

struct PostParamsGPU {
    var width: UInt32
    var height: UInt32
    var sharpness: Float
    var hudEnabled: UInt32
    var protectBottomLeft: UInt32
    var protectTopRight: UInt32
    var protectBottomRight: UInt32
    var protectTopLeft: UInt32
    var feather: Float
    var edrBoost: Float
    var edrHeadroom: Float
    var inputGamma: UInt32
}

struct TestPatternParamsGPU {
    var width: UInt32
    var height: UInt32
    var timeSec: Float
    var noiseAmount: Float
}

struct PresentParamsGPU {
    var splitPos: Float
    var splitEnabled: UInt32
    var showOriginal: UInt32
    var edrOutput: UInt32
    var uvScale: SIMD2<Float>
    var uvOffset: SIMD2<Float>
    var enhancedGamma: UInt32
    /// 0 = exact bilinear (1:1), 1 = Catmull-Rom (upscale/warp), 2 = Lanczos-2 AA (downscale).
    var resampleMode: UInt32
    var panoWarp: Float = 0
    var pad1: UInt32 = 0
}

/// One video frame flowing through the pacer (real capture frame or ML midframe).
public final class EngineFrame {
    public let buffer: CVPixelBuffer
    public let seq: UInt64
    public let isInterpolated: Bool
    /// Range of the REAL source this frame came from. Midframes inherit it so both decode identically.
    public let sourceFullRange: Bool
    public let pts: CMTime
    /// Host time (CACurrentMediaTime) the source frame reached Veyra.
    public let arrivalTime: CFTimeInterval

    init(buffer: CVPixelBuffer, seq: UInt64, isInterpolated: Bool, sourceFullRange: Bool, pts: CMTime, arrivalTime: CFTimeInterval = 0) {
        self.buffer = buffer
        self.seq = seq
        self.isInterpolated = isInterpolated
        self.sourceFullRange = sourceFullRange
        self.pts = pts
        self.arrivalTime = arrivalTime
    }
}

public struct BenchmarkReport {
    public var passMs: [(String, Double)] = []
    public var fusedTotalMs: Double = 0
    public var presentMs: Double = 0
    public var passCount: Int = 0
    public var outputSize: (Int, Int) = (0, 0)
    public var fgMs: Double?

    public var summary: String {
        var lines = passMs.map { String(format: "    %-14@ %6.3f ms", $0.0 as NSString, $0.1) }
        lines.append(String(format: "    %-14@ %6.3f ms (single command buffer, %d compute passes)", "TOTAL fused" as NSString, fusedTotalMs, passCount))
        lines.append(String(format: "    %-14@ %6.3f ms", "present" as NSString, presentMs))
        if let fg = fgMs { lines.append(String(format: "    %-14@ %6.3f ms", "VT FG midframe" as NSString, fg)) }
        return lines.joined(separator: "\n")
    }
}

public enum RenderReason {
    case displayLink
    case frameArrival
    case drawableFreed
}

public final class MetalEnhancementEngine: NSObject {
    public static let maxFramesInFlight = 3
    /// CAMetalLayer.maximumDrawableCount. Measured live on M5 + UGREEN 25854 @ 60 fps: 3 drawables gave
    /// a stable 4.5 ms arrival->glass with 0 drops; 2 made nextDrawable() block (5-51 ms spikes, drops).
    public static let maximumDrawableCount = 3

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?

    // Pipelines
    private let frontEndPSO: MTLComputePipelineState
    private let colorDetailPSO: MTLComputePipelineState
    private let fxaaResolvePSO: MTLComputePipelineState
    private let postPSO: MTLComputePipelineState
    private let testPatternPSO: MTLComputePipelineState
    private let presentPSO: MTLRenderPipelineState
    private let texDummyLut: MTLTexture

    // Working sets (render thread only)
    private final class WorkingSet {
        let inW: Int, inH: Int, outW: Int, outH: Int
        let orig: MTLTexture
        let a: MTLTexture
        let b: MTLTexture
        let outA: MTLTexture?
        let outB: MTLTexture?
        var scaler: MTLFXSpatialScaler?
        var scalerMode: MTLFXSpatialScalerColorProcessingMode = .perceptual

        init(inW: Int, inH: Int, outW: Int, outH: Int, orig: MTLTexture, a: MTLTexture, b: MTLTexture, outA: MTLTexture?, outB: MTLTexture?) {
            self.inW = inW; self.inH = inH; self.outW = outW; self.outH = outH
            self.orig = orig; self.a = a; self.b = b; self.outA = outA; self.outB = outB
        }
    }
    private var slots: [WorkingSet?] = Array(repeating: nil, count: MetalEnhancementEngine.maxFramesInFlight)
    private var nextSlot = 0
    private let inFlightSemaphore = DispatchSemaphore(value: MetalEnhancementEngine.maxFramesInFlight)

    private struct ProcessKey: Equatable {
        var frameToken: UInt64
        var settingsGen: UInt64
        var headroomQ: Int
    }
    private struct PresentKey: Equatable {
        var outputToken: UInt64
        var drawableW: Int
        var drawableH: Int
        var splitPos: Float
        var splitEnabled: Bool
        var aspectMode: AspectMode
    }
    private struct CachedOutput {
        let enhanced: MTLTexture
        let original: MTLTexture?
        let slot: Int
        let key: ProcessKey
        let token: UInt64
        let contentW: Int
        let contentH: Int
        let isGamma: Bool
    }
    private struct HudReference {
        let texture: MTLTexture
        let slot: Int
        let seq: UInt64
        let settingsGen: UInt64
    }
    private struct LutState {
        var texture: MTLTexture?
        var size: Int = 2
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
    }
    private struct PipelineOutput {
        let enhanced: MTLTexture
        let original: MTLTexture?
        let contentW: Int
        let contentH: Int
        let srLabel: String
        let computePasses: Int
        let isGamma: Bool
    }

    // Render-thread state
    private var displayedFrame: PacedFrame<EngineFrame>?
    private var displayedToken: UInt64 = 0
    private var cachedOutput: CachedOutput?
    private var outputTokenCounter: UInt64 = 0
    private var hudReference: HudReference?
    private var lastPresentKey: PresentKey?
    private var lastRenderSourceKind: SourceKind?
    private var smoothedHeadroom: Double = 1.0
    private var lastTickTime: CFTimeInterval = 0
    private var testPatternLastStep: CFTimeInterval = 0
    private var testPatternTime: Float = 0
    private var testPatternToken: UInt64 = 1 << 62

    /// Forces a MetalFX colour mode (benchmarks / tests). nil = automatic.
    var scalerModeOverride: MTLFXSpatialScalerColorProcessingMode?
    /// Called (from any thread) when a frame should be rendered immediately (event-driven present).
    public var onFrameReady: (() -> Void)?
    /// Tests: called on the render thread for every newly presented video frame (seq, isInterpolated).
    var onPresentForTest: ((UInt64, Bool) -> Void)?

    // Shared state (stateLock)
    private let stateLock = NSLock()
    private var currentSettings = EnhancementSettings.defaultStartup
    private var settingsGeneration: UInt64 = 1
    private var currentSourceKind: SourceKind = .captureCard
    private var isPaused = false
    private var lut = LutState()
    private var loadedLutPath = ""
    private var targetHeadroom: Double = 1.0
    private var drawableSize: (Int, Int) = (0, 0)
    private var screenshotCallback: ((NSImage?) -> Void)?

    private let pacer = FramePacer<EngineFrame>()
    private let copier = PixelBufferCopier()
    private let cadenceAnalyzer = SceneCadenceAnalyzer()
    private let vtML = VideoToolboxMLProcessor()
    private let fgLatencyGate = FrameLatencyGate()
    private let scanoutMetrics = ScanoutMetrics()
    private let traceLogger = FrameTraceLogger.shared
    private var prevUnique: (frame: EngineFrame, signature: LumaSignature?)?
    private var frameSeq: UInt64 = 0
    private var fgInFlight = false
    private var fgWarmKey: (Int, Int, OSType)?
    private var lastDisplayedHostTime: CFTimeInterval = 0
    private var lastMeasuredRefreshInterval: Double = 1.0 / 60.0

    // Telemetry
    private var telemetry = PipelineTelemetry()
    private var captureFrameTimes: [CFTimeInterval] = []
    private var uniqueFrameTimes: [CFTimeInterval] = []
    private var shownFrameTimes: [CFTimeInterval] = []
    private var lastTelemetryCallback: CFTimeInterval = 0
    private var lastPerfLog: CFTimeInterval = 0
    private var poolDrops: UInt64 = 0
    private var latencySamples: [Double] = []
    private var ptsLatencySamples: [Double] = []
    private var lastSrLabel = "—"
    public var onTelemetryUpdate: ((PipelineTelemetry) -> Void)?
    public var onLutError: ((String?) -> Void)?

    // Capabilities
    public let metal4FXSupported: Bool
    public let metalFXSupported: Bool
    public let vtFrameGenSupported: Bool

    public init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let dev = device, let queue = dev.makeCommandQueue(maxCommandBufferCount: 16) else { return nil }
        self.device = dev
        self.commandQueue = queue
        queue.label = "Veyra.render"

        self.metalFXSupported = MTLFXSpatialScalerDescriptor.supportsDevice(dev)
        if #available(macOS 26.0, *) {
            self.metal4FXSupported = MTLFXSpatialScalerDescriptor.supportsMetal4FX(dev)
        } else {
            self.metal4FXSupported = false
        }
        self.vtFrameGenSupported = VideoToolboxMLProcessor.isFrameInterpolationSupported

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        self.textureCache = cache

        guard let library = Self.loadShaderLibrary(device: dev) else {
            NSLog("[Veyra] Failed to load Metal shader library")
            return nil
        }

        do {
            func makeCompute(_ name: String) throws -> MTLComputePipelineState {
                guard let fn = library.makeFunction(name: name) else {
                    throw NSError(domain: "Veyra", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing kernel \(name)"])
                }
                return try dev.makeComputePipelineState(function: fn)
            }
            self.frontEndPSO = try makeCompute("frontEnd")
            self.colorDetailPSO = try makeCompute("colorDetail")
            self.fxaaResolvePSO = try makeCompute("fxaaResolve")
            self.postPSO = try makeCompute("postProcess")
            self.testPatternPSO = try makeCompute("generateTestPattern")

            let rpDesc = MTLRenderPipelineDescriptor()
            rpDesc.vertexFunction = library.makeFunction(name: "presentVertex")
            rpDesc.fragmentFunction = library.makeFunction(name: "presentFragment")
            rpDesc.colorAttachments[0].pixelFormat = .rgba16Float
            self.presentPSO = try dev.makeRenderPipelineState(descriptor: rpDesc)
        } catch {
            NSLog("[Veyra] Failed to create Metal pipelines: %@", error.localizedDescription)
            return nil
        }
        guard frontEndPSO.maxTotalThreadsPerThreadgroup >= 256 else {
            NSLog("[Veyra] frontEnd kernel cannot run 16x16 threadgroups")
            return nil
        }

        // 2x2x2 identity dummy 3D LUT so binding slot is always valid
        let dummyDesc = MTLTextureDescriptor()
        dummyDesc.textureType = .type3D
        dummyDesc.pixelFormat = .rgba32Float
        dummyDesc.width = 2
        dummyDesc.height = 2
        dummyDesc.depth = 2
        dummyDesc.usage = .shaderRead
        dummyDesc.storageMode = .shared
        guard let dummy = dev.makeTexture(descriptor: dummyDesc) else { return nil }
        self.texDummyLut = dummy

        super.init()

        telemetry.deviceName = dev.name
        telemetry.metal4Supported = metal4FXSupported
        telemetry.metalFXSupported = metalFXSupported
        telemetry.vtFrameGenSupported = vtFrameGenSupported
    }

    private static func loadShaderLibrary(device: MTLDevice) -> MTLLibrary? {
        if let defaultLib = device.makeDefaultLibrary(), defaultLib.makeFunction(name: "frontEnd") != nil {
            return defaultLib
        }
        let opts = MTLCompileOptions()
        // Relaxed (not fast) math keeps IEEE inf/NaN semantics so sanitize() guards actually work.
        opts.mathMode = .relaxed
        // Check Bundle.main first (for packaged Veyra.app) before touching Bundle.module
        // so standalone .app execution never triggers SwiftPM's Bundle.module fatalError.
        let mainCandidates: [URL?] = [
            Bundle.main.url(forResource: "VeyraShaders", withExtension: "metal"),
            Bundle.main.resourceURL?.appendingPathComponent("VeyraMac_VeyraMac.bundle/VeyraShaders.metal")
        ]
        for urlOpt in mainCandidates {
            if let url = urlOpt, let src = try? String(contentsOf: url, encoding: .utf8) {
                do {
                    return try device.makeLibrary(source: src, options: opts)
                } catch {
                    NSLog("[Veyra] Shader compile failed: %@", error.localizedDescription)
                }
            }
        }
        if let modUrl = Bundle.module.url(forResource: "VeyraShaders", withExtension: "metal"),
           let src = try? String(contentsOf: modUrl, encoding: .utf8) {
            do {
                return try device.makeLibrary(source: src, options: opts)
            } catch {
                NSLog("[Veyra] Shader compile failed: %@", error.localizedDescription)
            }
        }
        return nil
    }

    // MARK: - Public control (any thread)

    public func updateSettings(_ settings: EnhancementSettings) {
        stateLock.lock()
        let old = currentSettings
        currentSettings = settings
        if Self.processingRelevant(old) != Self.processingRelevant(settings) {
            settingsGeneration &+= 1
        }
        if old.frameGen != settings.frameGen || old.masterEnabled != settings.masterEnabled
            || old.deduplicate60To30 != settings.deduplicate60To30
            || old.autoBypassSlowFrameGen != settings.autoBypassSlowFrameGen
            || old.frameGenFallback != settings.frameGenFallback {
            pacer.reset()
            pacer.holdCadence = false
            fgLatencyGate.enabled = settings.autoBypassSlowFrameGen
            if old.frameGen != settings.frameGen || old.masterEnabled != settings.masterEnabled
                || old.autoBypassSlowFrameGen != settings.autoBypassSlowFrameGen {
                fgLatencyGate.reset()
                prevUnique = nil
                cadenceAnalyzer.reset()
                traceLogger.log(event: "RESET", hostTime: CACurrentMediaTime(), refreshMs: lastMeasuredRefreshInterval * 1000.0, note: "settings")
            }
        }
        stateLock.unlock()

        if settings.lutPath != loadedLutPath {
            reloadLUT(path: settings.lutPath)
        }
    }

    /// Manually resets the ML FG latency gate so the user can re-probe after transient GPU load.
    public func retryFrameGeneration() {
        stateLock.lock()
        fgLatencyGate.reset()
        pacer.reset()
        pacer.holdCadence = false
        prevUnique = nil
        cadenceAnalyzer.reset()
        traceLogger.log(event: "RESET", hostTime: CACurrentMediaTime(), refreshMs: lastMeasuredRefreshInterval * 1000.0, note: "manual_retry")
        stateLock.unlock()
    }

    /// Settings with presentation-only / non-video fields normalised away.
    static func processingRelevant(_ s: EnhancementSettings) -> EnhancementSettings {
        var n = s
        n.splitPosition = 0
        n.audioMonitoringEnabled = false
        n.audioVolume = 0
        n.showTelemetryHUD = false
        n.preferredCaptureDeviceID = ""
        n.preferredCaptureDeviceName = ""
        n.preferredCaptureFormatID = ""
        n.preferredCaptureWidth = 0
        n.preferredCaptureHeight = 0
        n.preferredCaptureFPS = 0
        n.preferredAudioDeviceID = ""
        n.preferredAudioDeviceName = ""
        return n
    }

    public func setSourceKind(_ kind: SourceKind) {
        stateLock.lock()
        currentSourceKind = kind
        pacer.reset()
        pacer.holdCadence = false
        fgLatencyGate.reset()
        scanoutMetrics.reset()
        prevUnique = nil
        cadenceAnalyzer.reset()
        lastDisplayedHostTime = 0
        stateLock.unlock()
    }

    public func setPaused(_ paused: Bool) {
        stateLock.lock()
        isPaused = paused
        stateLock.unlock()
    }

    public func captureScreenshot(completion: @escaping (NSImage?) -> Void) {
        stateLock.lock()
        screenshotCallback = completion
        stateLock.unlock()
    }

    /// Current display EDR headroom (main thread samples NSScreen). Smoothed on the render thread.
    public func setDisplayHeadroom(_ value: Double) {
        stateLock.lock()
        targetHeadroom = max(1.0, value.isFinite ? value : 1.0)
        stateLock.unlock()
    }

    public func setDrawableSize(width: Int, height: Int) {
        stateLock.lock()
        drawableSize = (width, height)
        stateLock.unlock()
    }

    public func setDisplayRefreshInterval(_ interval: Double) {
        guard interval > 0.004 && interval < 0.05 else { return }
        stateLock.lock()
        let prevInterval = lastMeasuredRefreshInterval
        lastMeasuredRefreshInterval = interval
        pacer.displayInterval = interval
        // Reset the latency gate if display refresh changed meaningfully (e.g. 60 Hz -> 120 Hz ProMotion).
        if abs(interval - prevInterval) > 0.0015 {
            fgLatencyGate.reset()
            scanoutMetrics.reset()
        }
        stateLock.unlock()
    }

    private func reloadLUT(path: String) {
        if path.isEmpty {
            stateLock.lock()
            lut = LutState()
            loadedLutPath = ""
            settingsGeneration &+= 1
            stateLock.unlock()
            onLutError?(nil)
            return
        }
        do {
            let parsed = try CubeLUT.parse(fileAt: path)
            guard let tex = parsed.makeMetalTexture(device: device) else {
                onLutError?("Metal 3D texture creation failed")
                return
            }
            stateLock.lock()
            lut = LutState(texture: tex, size: parsed.size, domainMin: parsed.domainMin, domainMax: parsed.domainMax)
            loadedLutPath = path
            settingsGeneration &+= 1
            stateLock.unlock()
            onLutError?(nil)
        } catch {
            stateLock.lock()
            lut = LutState()
            loadedLutPath = path
            settingsGeneration &+= 1
            stateLock.unlock()
            onLutError?(error.localizedDescription)
        }
    }

    // MARK: - Capture ingest (capture queue)

    /// Called by CaptureCardManager / video file player whenever a new frame arrives.
    public func submitIncomingFrame(_ source: CVPixelBuffer, presentationTime: CMTime) {
        let arrival = CACurrentMediaTime()
        stateLock.lock()
        if isPaused {
            stateLock.unlock()
            return
        }
        let settings = currentSettings
        captureFrameTimes.append(arrival)
        stateLock.unlock()

        let userFgEnabled = settings.masterEnabled && settings.frameGen == .vtLowLatency2x && vtFrameGenSupported
        stateLock.lock()
        fgLatencyGate.enabled = settings.autoBypassSlowFrameGen
        let gateBypassed = userFgEnabled && settings.autoBypassSlowFrameGen && fgLatencyGate.isBypassed
        let fgEnabled = userFgEnabled && !gateBypassed
        let dedupEnabled = gateBypassed ? (settings.frameGenFallback == .hold30) : settings.deduplicate60To30
        let holdMode = gateBypassed && settings.frameGenFallback == .hold30
        stateLock.unlock()
        let wantAnalysis = dedupEnabled || fgEnabled
        guard let (buffer, signature) = copier.copy(source, wantSignature: wantAnalysis) else {
            stateLock.lock()
            poolDrops += 1
            stateLock.unlock()
            return
        }
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let ptsSec = presentationTime.isValid ? CMTimeGetSeconds(presentationTime) : arrival
        let ptsUs = UInt64(max(0, ptsSec) * 1_000_000.0)

        stateLock.lock()
        var isDuplicate = false
        var isSceneCut = false
        if wantAnalysis, let sig = signature {
            if let prev = prevUnique, let prevSig = prev.signature,
               CVPixelBufferGetWidth(prev.frame.buffer) == w, CVPixelBufferGetHeight(prev.frame.buffer) == h {
                let res = cadenceAnalyzer.analyze(
                    frameId: frameSeq + 1,
                    histogram: sig.histogram,
                    sad: sig.sad(against: prevSig),
                    ptsUs: ptsUs
                )
                isDuplicate = dedupEnabled && res.isDuplicate
                isSceneCut = res.isSceneCut
            } else {
                cadenceAnalyzer.reset()
                _ = cadenceAnalyzer.analyze(frameId: frameSeq + 1, histogram: sig.histogram, sad: 0, ptsUs: ptsUs)
            }
        }
        if isDuplicate {
            let refreshMs = lastMeasuredRefreshInterval * 1000.0
            stateLock.unlock()
            traceLogger.log(event: "DUP", hostTime: arrival, ptsSec: ptsSec, seq: frameSeq, refreshMs: refreshMs)
            return
        }

        frameSeq &+= 1
        let seq = frameSeq
        uniqueFrameTimes.append(arrival)
        pacer.noteRealTimestamp(ptsSec)
        let frame = EngineFrame(
            buffer: buffer,
            seq: seq,
            isInterpolated: false,
            sourceFullRange: fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            pts: presentationTime,
            arrivalTime: arrival
        )
        let previous = prevUnique?.frame
        prevUnique = (frame, signature)

        var doFG = false
        if fgEnabled, !isSceneCut, !fgInFlight, pacer.interpolationUseful,
           let prev = previous, prev.seq == seq - 1,
           CVPixelBufferGetWidth(prev.buffer) == w, CVPixelBufferGetHeight(prev.buffer) == h,
           vtML.prepareInputBuffer(prev.buffer) != nil, vtML.prepareInputBuffer(buffer) != nil {
            doFG = true
            fgInFlight = true
        }
        // Without active frame generation or Hold-30 mode, every frame is shown immediately
        // (event-driven) and only the newest pending frame is kept: lowest capture-to-glass latency.
        let eventDriven = !(fgEnabled && pacer.interpolationUseful) && !holdMode
        pacer.latestOnly = eventDriven
        pacer.holdCadence = holdMode
        pacer.submitReal(frame, seq: seq, now: arrival, interpolationRequested: doFG)
        var warm = false
        if fgEnabled, fgWarmKey == nil || fgWarmKey! != (w, h, fmt) {
            let changed = fgWarmKey != nil
            fgWarmKey = (w, h, fmt)
            warm = true
            if changed {
                fgLatencyGate.reset()
            }
        }
        let refreshMs = lastMeasuredRefreshInterval * 1000.0
        stateLock.unlock()

        traceLogger.log(
            event: "REAL",
            hostTime: arrival,
            ptsSec: ptsSec,
            seq: seq,
            refreshMs: refreshMs,
            note: doFG ? "fg" : (holdMode ? "hold30" : (isSceneCut ? "cut" : ""))
        )

        if warm {
            vtML.ensureStarted(width: w, height: h, format: fmt)
        }
        if eventDriven {
            onFrameReady?()
        }
        guard doFG, let prev = previous else { return }

        let prevPTS = prev.pts.isValid ? prev.pts : CMTimeMake(value: 0, timescale: 60)
        let currPTS = presentationTime.isValid ? presentationTime : CMTimeMake(value: 2, timescale: 60)
        let fullRange = frame.sourceFullRange
        let midPTS = CMTimeMultiplyByFloat64(CMTimeAdd(prevPTS, currPTS), multiplier: 0.5)
        let submitHost = CACurrentMediaTime()
        vtML.interpolateMidframe(previous: prev.buffer, current: buffer, prevPTS: prevPTS, currPTS: currPTS) { [weak self] interp, processMs in
            guard let self = self else { return }
            let now = CACurrentMediaTime()
            let endToEndMs = (now - submitHost) * 1000.0
            self.stateLock.lock()
            self.fgInFlight = false
            let refreshInterval = self.lastMeasuredRefreshInterval
            let triggeredBypass = self.fgLatencyGate.recordSample(
                endToEndMs: endToEndMs,
                processMs: processMs,
                refreshInterval: refreshInterval
            )
            self.telemetry.fgMs = self.fgLatencyGate.emaEndToEndMs > 0 ? self.fgLatencyGate.emaEndToEndMs : endToEndMs
            self.telemetry.fgProcessMs = self.fgLatencyGate.emaProcessMs > 0 ? self.fgLatencyGate.emaProcessMs : processMs
            let accepted: Bool
            if let interp {
                let mid = EngineFrame(buffer: interp, seq: seq, isInterpolated: true, sourceFullRange: fullRange, pts: midPTS, arrivalTime: arrival)
                accepted = self.pacer.submitInterpolated(mid, beforeSeq: seq, now: now)
            } else {
                self.pacer.interpolationFailed(beforeSeq: seq)
                accepted = false
            }
            if triggeredBypass {
                let reason = self.fgLatencyGate.bypassReason ?? "ML latency > refresh"
                self.pacer.reset()
                self.pacer.holdCadence = self.currentSettings.frameGenFallback == .hold30
                self.prevUnique = nil
                self.cadenceAnalyzer.reset()
                let fallbackDesc = self.currentSettings.frameGenFallback == .hold30 ? "Hold 30fps" : "60fps passthrough"
                NSLog("[Veyra] Auto-bypassing ML FG (%@) -> %@", reason, fallbackDesc)
                self.traceLogger.log(
                    event: "BYPASS",
                    hostTime: now,
                    seq: seq,
                    fgEndToEndMs: self.fgLatencyGate.emaEndToEndMs,
                    fgProcessMs: self.fgLatencyGate.emaProcessMs,
                    refreshMs: refreshInterval * 1000.0,
                    note: "\(reason) -> \(fallbackDesc)"
                )
            }
            self.stateLock.unlock()

            self.traceLogger.log(
                event: interp == nil ? "MID_FAIL" : (accepted ? "MID" : "MID_LATE"),
                hostTime: now,
                ptsSec: CMTimeGetSeconds(midPTS),
                seq: seq,
                isInterpolated: true,
                fgEndToEndMs: endToEndMs,
                fgProcessMs: processMs,
                refreshMs: refreshInterval * 1000.0
            )
        }
    }

    // MARK: - Rendering (render thread)

    /// Called once per display refresh from the render thread. Acquires a drawable only if
    /// something must be presented.
    public func renderTick(layer: CAMetalLayer, targetTime: CFTimeInterval, reason: RenderReason = .displayLink) {
        stateLock.lock()
        let settings = currentSettings
        let gen = settingsGeneration
        let sourceKind = currentSourceKind
        let paused = isPaused
        let lutState = lut
        let headroomTarget = targetHeadroom
        let (dw, dh) = drawableSize
        let framePending = sourceKind != .testPattern && pacer.hasPresentable(now: targetTime)
        let pendingShot = screenshotCallback
        screenshotCallback = nil
        stateLock.unlock()

        let now = targetTime
        let dt = lastTickTime == 0 ? 0 : min(max(now - lastTickTime, 0), 0.25)
        lastTickTime = now
        // EDR headroom on non-XDR panels ramps with brightness / EDR engagement. Follow it slowly
        // (time constant ~0.8 s) and quantise, so highlight gain never pumps frame-to-frame.
        smoothedHeadroom += (headroomTarget - smoothedHeadroom) * (dt > 0 ? (1 - exp(-dt / 0.8)) : 1)
        let headroomQ = settings.masterEnabled && settings.edrBoost > 0.001 ? Int((smoothedHeadroom * 50).rounded()) : 50

        if lastRenderSourceKind != sourceKind {
            if sourceKind == .testPattern { displayedFrame = nil }
            lastRenderSourceKind = sourceKind
        }
        let useTestPattern = sourceKind == .testPattern || (displayedFrame == nil && !framePending)
        var frameToken = displayedToken
        if useTestPattern {
            if !paused && (now - testPatternLastStep) >= (1.0 / 30.0) - 0.002 {
                testPatternLastStep = now
                testPatternTime += Float(1.0 / 30.0)
                testPatternToken &+= 1
                stateLock.lock()
                captureFrameTimes.append(now)
                uniqueFrameTimes.append(now)
                stateLock.unlock()
            }
            frameToken = testPatternToken
        }

        let splitOn = settings.masterEnabled && settings.splitCompare
        var presentKey = PresentKey(
            outputToken: cachedOutput?.token ?? 0,
            drawableW: dw, drawableH: dh,
            splitPos: splitOn ? settings.splitPosition : 0,
            splitEnabled: splitOn,
            aspectMode: settings.aspectMode
        )
        let keyIfUnchanged = ProcessKey(frameToken: frameToken, settingsGen: gen, headroomQ: headroomQ)
        if !framePending && cachedOutput?.key == keyIfUnchanged && pendingShot == nil && presentKey == lastPresentKey {
            publishTelemetryIfDue(now: now, settings: settings)
            return
        }
        guard dw > 0, dh > 0, let cb = commandQueue.makeCommandBuffer() else {
            if let shot = pendingShot { stateLock.lock(); screenshotCallback = shot; stateLock.unlock() }
            return
        }

        // Late latching: acquire the drawable FIRST (this may wait for the display to release one),
        // THEN take the newest frame, so a frame that arrived while we waited is never shown stale.
        guard let drawable = layer.nextDrawable() else {
            lastPresentKey = nil
            if let shot = pendingShot { stateLock.lock(); screenshotCallback = shot; stateLock.unlock() }
            return
        }
        var newFrame: PacedFrame<EngineFrame>?
        if sourceKind != .testPattern {
            stateLock.lock()
            newFrame = pacer.dequeue(now: max(targetTime, CACurrentMediaTime()))
            stateLock.unlock()
        }
        if let f = newFrame {
            displayedFrame = f
            displayedToken &+= 1
            if !useTestPattern { frameToken = displayedToken }
        }
        let processKey = ProcessKey(frameToken: useTestPattern ? testPatternToken : frameToken, settingsGen: gen, headroomQ: headroomQ)
        let needsProcess = cachedOutput?.key != processKey
        cb.label = "Veyra.frame"
        if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }

        var retained: [Any] = []
        var processed = false
        var computePasses = 0
        if needsProcess {
            // Bound CPU run-ahead and guarantee a slot is not rewritten while the GPU uses it.
            if inFlightSemaphore.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                if let shot = pendingShot { stateLock.lock(); screenshotCallback = shot; stateLock.unlock() }
                return
            }
            let slot = nextSlot
            nextSlot = (nextSlot + 1) % Self.maxFramesInFlight
            if hudReference?.slot == slot { hudReference = nil }

            let frame = useTestPattern ? nil : displayedFrame?.frame
            var hud: HudReference?
            if let f = frame, f.isInterpolated, let ref = hudReference, ref.seq == f.seq - 1, ref.settingsGen == gen {
                hud = ref
            }
            if let out = encodePipeline(
                frame: frame,
                settings: settings,
                headroom: Float(Double(headroomQ) / 50.0),
                lutState: lutState,
                slotIndex: slot,
                hud: hud,
                cbFor: { _ in cb },
                retained: &retained
            ) {
                outputTokenCounter &+= 1
                cachedOutput = CachedOutput(
                    enhanced: out.enhanced, original: out.original, slot: slot, key: processKey,
                    token: outputTokenCounter, contentW: out.contentW, contentH: out.contentH, isGamma: out.isGamma
                )
                if let f = frame, !f.isInterpolated {
                    hudReference = HudReference(texture: out.enhanced, slot: slot, seq: f.seq, settingsGen: gen)
                }
                lastSrLabel = out.srLabel
                computePasses = out.computePasses
                processed = true
            } else {
                inFlightSemaphore.signal()
            }
        }

        guard let cached = cachedOutput else {
            cb.commit()
            return
        }
        presentKey.outputToken = cached.token

        encodePresent(cb: cb, target: drawable.texture, cached: cached, settings: settings)
        lastPresentKey = presentKey

        var shotTex: MTLTexture?
        if pendingShot != nil {
            shotTex = encodeScreenshotCopy(cb: cb, source: cached.enhanced)
        }

        let isNewContent = processed && newFrame != nil || processed && useTestPattern
        let shownFrame = processed && !useTestPattern ? displayedFrame?.frame : nil
        let arrivalTime = shownFrame?.arrivalTime ?? 0
        let ptsSeconds = shownFrame.map { $0.pts.isValid ? CMTimeGetSeconds($0.pts) : 0 } ?? 0
        let shownSeq = shownFrame?.seq ?? 0
        let shownInterp = shownFrame?.isInterpolated ?? false
        drawable.addPresentedHandler { [weak self] presented in
            guard let self = self else { return }
            let glass = presented.presentedTime
            self.stateLock.lock()
            if glass > 0 {
                self.scanoutMetrics.record(presentedTime: glass)
            }
            let prevGlass = self.lastDisplayedHostTime
            if glass > 0 && isNewContent {
                self.lastDisplayedHostTime = glass
            }
            if glass > 0 && arrivalTime > 0 {
                let ms = (glass - arrivalTime) * 1000
                if ms > 0 && ms < 500 { self.latencySamples.append(ms) }
                let ptsMs = (glass - ptsSeconds) * 1000
                if ptsSeconds > 0 && ptsMs > 0 && ptsMs < 500 { self.ptsLatencySamples.append(ptsMs) }
                if self.latencySamples.count > 60 { self.latencySamples.removeFirst(self.latencySamples.count - 60) }
                if self.ptsLatencySamples.count > 60 { self.ptsLatencySamples.removeFirst(self.ptsLatencySamples.count - 60) }
            }
            let refreshMs = self.lastMeasuredRefreshInterval * 1000.0
            self.stateLock.unlock()
            if glass > 0 && isNewContent && shownSeq > 0 {
                let intervalMs = prevGlass > 0 ? (glass - prevGlass) * 1000.0 : 0
                self.traceLogger.log(
                    event: "PRESENT",
                    hostTime: glass,
                    ptsSec: ptsSeconds,
                    seq: shownSeq,
                    isInterpolated: shownInterp,
                    intervalMs: intervalMs,
                    refreshMs: refreshMs
                )
            }
        }
        let sema = inFlightSemaphore
        let outW = cached.enhanced.width
        let outH = cached.enhanced.height
        let contentW = cached.contentW
        let contentH = cached.contentH
        let srLabel = lastSrLabel
        let passes = computePasses
        cb.addCompletedHandler { [weak self] finished in
            if processed { sema.signal() }
            withExtendedLifetime(retained) {}
            guard let self = self else { return }
            if let callback = pendingShot {
                let image = shotTex.flatMap { Self.textureToNSImage($0) }
                DispatchQueue.main.async { callback(image) }
            }
            let gpuMs = (finished.gpuEndTime - finished.gpuStartTime) * 1000.0
            let finishNow = CACurrentMediaTime()
            self.stateLock.lock()
            if isNewContent { self.shownFrameTimes.append(finishNow) }
            self.telemetry.inputResolution = "\(contentW)×\(contentH)"
            self.telemetry.outputResolution = "\(outW)×\(outH)"
            self.telemetry.srBackend = srLabel
            if processed && gpuMs.isFinite && gpuMs >= 0 {
                self.telemetry.totalGpuMs = self.telemetry.totalGpuMs == 0 ? gpuMs : self.telemetry.totalGpuMs * 0.85 + gpuMs * 0.15
                self.telemetry.gpuPasses = passes + 1
            }
            self.stateLock.unlock()
        }
        cb.present(drawable)
        cb.commit()
        if isNewContent, let f = shownFrame, let hook = onPresentForTest {
            hook(f.seq, f.isInterpolated)
        }

        publishTelemetryIfDue(now: now, settings: settings)
    }

    /// Tests / diagnostics: runs the full pipeline + present pass for one buffer into an offscreen
    /// linear RGBA16F target the size of the enhanced output and returns the pixels.
    func debugRenderOffscreen(buffer: CVPixelBuffer, settings: EnhancementSettings, isInterpolated: Bool = false,
                              slot: Int = 0, headroom: Float = 1.0) -> (pixels: [Float16], width: Int, height: Int, passes: Int, gamma: Bool)? {
        let frame = EngineFrame(buffer: buffer, seq: 1, isInterpolated: isInterpolated,
                                sourceFullRange: CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                pts: .zero)
        guard let cb = commandQueue.makeCommandBuffer() else { return nil }
        var retained: [Any] = []
        stateLock.lock()
        let lutState = lut
        stateLock.unlock()
        guard let out = encodePipeline(frame: frame, settings: settings, headroom: headroom, lutState: lutState,
                                       slotIndex: slot, hud: nil, cbFor: { _ in cb }, retained: &retained) else { return nil }
        let w = out.enhanced.width
        let h = out.enhanced.height
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let target = device.makeTexture(descriptor: desc) else { return nil }
        let cached = CachedOutput(enhanced: out.enhanced, original: out.original, slot: slot,
                                  key: ProcessKey(frameToken: 0, settingsGen: 0, headroomQ: 0), token: 0,
                                  contentW: w, contentH: h, isGamma: out.isGamma)
        encodePresent(cb: cb, target: target, cached: cached, settings: settings)
        cb.commit()
        cb.waitUntilCompleted()
        withExtendedLifetime(retained) {}
        var px = [Float16](repeating: 0, count: w * h * 4)
        target.getBytes(&px, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return (px, w, h, out.computePasses, out.isGamma)
    }

    // MARK: - Pipeline encoding

    private func ensureSlot(_ index: Int, inW: Int, inH: Int, outW: Int, outH: Int, wantScaler: Bool,
                            scalerMode: MTLFXSpatialScalerColorProcessingMode) -> WorkingSet? {
        if let s = slots[index], s.inW == inW, s.inH == inH, s.outW == outW, s.outH == outH {
            if wantScaler && (s.scaler == nil || s.scalerMode != scalerMode) && (outW > inW || outH > inH) {
                s.scaler = makeScaler(inW: inW, inH: inH, outW: outW, outH: outH, mode: scalerMode)
                s.scalerMode = scalerMode
            }
            return s
        }
        let rw: MTLTextureUsage = [.shaderRead, .shaderWrite]
        let rwt: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let orig = makeTexture(w: inW, h: inH, usage: rw),
              let a = makeTexture(w: inW, h: inH, usage: rw),
              let b = makeTexture(w: inW, h: inH, usage: rw) else { return nil }
        var outA: MTLTexture?
        var outB: MTLTexture?
        if outW != inW || outH != inH {
            outA = makeTexture(w: outW, h: outH, usage: rwt)
            outB = makeTexture(w: outW, h: outH, usage: rwt)
            if outA == nil || outB == nil { return nil }
        }
        let set = WorkingSet(inW: inW, inH: inH, outW: outW, outH: outH, orig: orig, a: a, b: b, outA: outA, outB: outB)
        if wantScaler && (outW > inW || outH > inH) {
            set.scaler = makeScaler(inW: inW, inH: inH, outW: outW, outH: outH, mode: scalerMode)
            set.scalerMode = scalerMode
        }
        slots[index] = set
        if hudReference?.slot == index { hudReference = nil }
        return set
    }

    private func makeScaler(inW: Int, inH: Int, outW: Int, outH: Int, mode: MTLFXSpatialScalerColorProcessingMode) -> MTLFXSpatialScaler? {
        guard metalFXSupported else { return nil }
        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = inW
        desc.inputHeight = inH
        desc.outputWidth = outW
        desc.outputHeight = outH
        desc.colorTextureFormat = .rgba16Float
        desc.outputTextureFormat = .rgba16Float
        // .perceptual: sRGB-gamma input (pure upscaler path, cleanest edges, no linear-light halos)
        // .linear    : linear SDR input (filters active)
        // .hdr       : linear input with EDR highlights > 1.0 (EDR boost active)
        desc.colorProcessingMode = mode
        return desc.makeSpatialScaler(device: device)
    }

    private func makeTexture(w: Int, h: Int, usage: MTLTextureUsage) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = usage
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    private func makePlaneTexture(buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, retained: inout [Any]) -> MTLTexture? {
        guard let cache = textureCache else { return nil }
        let isPlanar = CVPixelBufferIsPlanar(buffer)
        let w = isPlanar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
        let h = isPlanar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer, nil, format, w, h, plane, &cvTex)
        guard status == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else { return nil }
        // The MTLTexture is only valid while its CVMetalTexture is alive: keep it until GPU completion.
        retained.append(cvTex)
        return tex
    }

    private func dispatch2D(_ enc: MTLComputeCommandEncoder, pso: MTLComputePipelineState, w: Int, h: Int) {
        enc.setComputePipelineState(pso)
        let tw = pso.threadExecutionWidth
        let th = max(1, min(pso.maxTotalThreadsPerThreadgroup / tw, 8))
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    static func targetSize(inW: Int, inH: Int, settings: EnhancementSettings, metal4: Bool) -> (Int, Int, String) {
        if !settings.masterEnabled { return (inW, inH, "Bypass") }
        // Currently encodes through the Metal 3 MTLFXSpatialScaler API (same spatial scaler kernel;
        // Metal 4 readiness is reported separately in the Hardware tab).
        let fxPrefix = "MetalFX Spatial"
        switch settings.superResolution {
        case .off:
            return (inW, inH, "Native")
        case .metalFXSpatial1440p:
            switch settings.aspectMode {
            case .fit:
                if inW < 2560 || inH < 1440 {
                    return (2560, 1440, "\(fxPrefix) (1440p)")
                }
                return (inW, inH, "Native (≥1440p)")
            case .fillCrop:
                // 16:9 upscaled to 1600p tall so 16:10 crop maps 1:1 onto 2560x1600 Retina
                if inW < 2844 || inH < 1600 {
                    return (2844, 1600, "\(fxPrefix) (16:10 Crop)")
                }
                return (inW, inH, "Native (≥1600p)")
            case .panoramic:
                // Full 1600p height + wide 2844px width so center 1:1 and curved edges stay super sharp
                if inW < 2844 || inH < 1600 {
                    return (2844, 1600, "\(fxPrefix) (16:10 Pano)")
                }
                return (inW, inH, "Native (≥1600p)")
            case .smartHybrid:
                if inW < 2702 || inH < 1600 {
                    return (2702, 1600, "\(fxPrefix) (16:10 Smart)")
                }
                return (inW, inH, "Native (≥1600p)")
            case .stretch:
                if inW < 2560 || inH < 1600 {
                    return (2560, 1600, "\(fxPrefix) (16:10 Stretch)")
                }
                return (inW, inH, "Native (≥1600p)")
            }
        case .metalFXSpatial4K:
            if inW < 3840 || inH < 2160 {
                return (3840, 2160, "\(fxPrefix) (4K)")
            }
            return (inW, inH, "Native (≥4K)")
        case .vtLowLatencyML:
            if let scale = VideoToolboxMLProcessor.supportedSRScaleFactor(width: inW, height: inH) {
                let scaleStr = abs(scale - round(scale)) < 0.01 ? String(format: "%.0f×", scale) : String(format: "%.2f×", scale)
                return (inW, inH, "VT ML SR (\(scaleStr))")
            }
            if inW < 2560 || inH < 1440 {
                return (2560, 1440, "\(fxPrefix) (1440p, VT limit)")
            }
            return (inW, inH, "Native (VT limit)")
        }
    }

    static func gradeIsNeutral(_ s: EnhancementSettings, lutActive: Bool) -> Bool {
        // edrBoost is applied post-MetalFX inside postProcess so it never forces .hdr scaling mode.
        abs(s.exposure) < 0.001 && abs(s.contrast - 1) < 0.001 && abs(s.saturation - 1) < 0.001 &&
        abs(s.vibrance) < 0.001 && abs(s.temperature) < 0.001 && abs(s.tint) < 0.001 &&
        abs(s.shadows) < 0.001 && abs(s.highlights) < 0.001 && !lutActive
    }

    // swiftlint:disable:next function_body_length
    private func encodePipeline(
        frame: EngineFrame?,
        settings: EnhancementSettings,
        headroom: Float,
        lutState: LutState,
        slotIndex: Int,
        hud: HudReference?,
        cbFor: (String) -> MTLCommandBuffer,
        retained: inout [Any]
    ) -> PipelineOutput? {
        // Optional VideoToolbox Low-Latency ML Super Resolution (≤720p / hardware-supported dims).
        // When the input exceeds hardware limits, targetSize falls back cleanly to MetalFX Spatial.
        var effectiveFrame = frame
        var activeSrOverride: String?
        if settings.masterEnabled && settings.superResolution == .vtLowLatencyML,
           let f = frame,
           let vtRes = vtML.upscaleLowLatency(buffer: f.buffer, presentationTime: f.pts) {
            effectiveFrame = EngineFrame(
                buffer: vtRes.buffer,
                seq: f.seq,
                isInterpolated: f.isInterpolated,
                sourceFullRange: f.sourceFullRange,
                pts: f.pts,
                arrivalTime: f.arrivalTime
            )
            let scaleStr = abs(vtRes.scaleFactor - round(vtRes.scaleFactor)) < 0.01
                ? String(format: "%.0f×", vtRes.scaleFactor)
                : String(format: "%.2f×", vtRes.scaleFactor)
            activeSrOverride = String(format: "VT ML SR (%@ · %.1f ms)", scaleStr, vtRes.elapsedMs)
        }

        let inW = effectiveFrame.map { CVPixelBufferGetWidth($0.buffer) } ?? 1920
        let inH = effectiveFrame.map { CVPixelBufferGetHeight($0.buffer) } ?? 1080
        let rawTarget = Self.targetSize(inW: inW, inH: inH, settings: settings, metal4: metal4FXSupported)
        let targetW = activeSrOverride != nil ? inW : rawTarget.0
        let targetH = activeSrOverride != nil ? inH : rawTarget.1
        let srLabel = activeSrOverride ?? rawTarget.2
        let wantScaler = settings.masterEnabled && activeSrOverride == nil && (targetW > inW || targetH > inH)
        let master = settings.masterEnabled
        let lutActive = master && lutState.texture != nil && settings.lutStrength > 0.001
        let denoise = master && settings.denoiseEnabled && (settings.denoiseLuma > 0.001 || settings.denoiseChroma > 0.001)
        let grade = master && !Self.gradeIsNeutral(settings, lutActive: lutActive)
        let detail = master && (abs(settings.textureDetail) > 0.001 || abs(settings.clarity) > 0.001 || abs(settings.dehaze) > 0.001)
        let fxaa = master && settings.fxaaQuality != .off
        let split = master && settings.splitCompare
        let mode = scalerModeOverride ?? Self.autoScalerMode(grade: grade, detail: detail, fxaa: fxaa, edrBoost: settings.edrBoost)
        // Gamma working space when nothing linear-light runs before the scaler (pure upscaler path).
        let gammaPath = mode == .perceptual && !grade && !detail && !fxaa
        guard let slot = ensureSlot(slotIndex, inW: inW, inH: inH, outW: targetW, outH: targetH,
                                    wantScaler: wantScaler, scalerMode: mode) else {
            return nil
        }
        var passes = 0

        // ---- Source binding --------------------------------------------------------------
        var sourceMode: UInt32 = 2
        var srcTex: MTLTexture = slot.orig
        var uvTex: MTLTexture = slot.orig
        var fullRange = false
        if let f = effectiveFrame {
            retained.append(f)
            let fmt = CVPixelBufferGetPixelFormatType(f.buffer)
            if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                guard let y = makePlaneTexture(buffer: f.buffer, plane: 0, format: .r8Unorm, retained: &retained),
                      let uv = makePlaneTexture(buffer: f.buffer, plane: 1, format: .rg8Unorm, retained: &retained) else { return nil }
                srcTex = y
                uvTex = uv
                sourceMode = 0
                // Range follows the REAL source buffer (midframes inherit it) or the user override.
                fullRange = settings.fullRange || f.sourceFullRange
            } else {
                guard let bgra = makePlaneTexture(buffer: f.buffer, plane: 0, format: .bgra8Unorm, retained: &retained) else { return nil }
                srcTex = bgra
                uvTex = bgra
                sourceMode = 1
            }
        } else {
            let cb = cbFor("testPattern")
            guard let enc = cb.makeComputeCommandEncoder() else { return nil }
            enc.label = "testPattern"
            var tp = TestPatternParamsGPU(width: UInt32(inW), height: UInt32(inH), timeSec: testPatternTime, noiseAmount: 0.045)
            enc.setTexture(slot.orig, index: 0)
            enc.setBytes(&tp, length: MemoryLayout<TestPatternParamsGPU>.stride, index: 0)
            dispatch2D(enc, pso: testPatternPSO, w: inW, h: inH)
            enc.endEncoding()
            passes += 1
        }

        let writeOriginal = split && sourceMode != 2

        // ---- Pass 1: fused ingest + denoise + grade ------------------------------------
        do {
            let cb = cbFor("frontEnd")
            guard let enc = cb.makeComputeCommandEncoder() else { return nil }
            enc.label = "frontEnd"
            var fp = FrontEndParamsGPU(
                width: UInt32(inW), height: UInt32(inH),
                sourceMode: sourceMode,
                fullRange: fullRange ? 1 : 0,
                colorSpace: UInt32(settings.colorSpace.rawValue),
                denoiseEnabled: denoise ? 1 : 0,
                gradeEnabled: grade ? 1 : 0,
                writeOriginal: writeOriginal ? 1 : 0,
                writeLumaAlpha: (fxaa && !detail) ? 1 : 0,
                lumaStrength: settings.denoiseLuma,
                chromaStrength: settings.denoiseChroma,
                outputGamma: gammaPath ? 1 : 0
            )
            var gp = ColorGradeParamsGPU(
                width: UInt32(inW), height: UInt32(inH),
                exposure: settings.exposure, contrast: settings.contrast,
                saturation: settings.saturation, vibrance: settings.vibrance,
                temperature: settings.temperature, tint: settings.tint,
                shadows: settings.shadows, highlights: settings.highlights,
                edrBoost: settings.edrBoost, edrHeadroom: headroom,
                lutStrength: settings.lutStrength,
                lutEnabled: lutActive ? 1 : 0,
                lutSize: UInt32(lutState.size),
                lutDomainMin: SIMD4<Float>(lutState.domainMin, 0),
                lutDomainMax: SIMD4<Float>(lutState.domainMax, 0)
            )
            enc.setComputePipelineState(frontEndPSO)
            enc.setTexture(srcTex, index: 0)
            enc.setTexture(uvTex, index: 1)
            enc.setTexture(lutActive ? (lutState.texture ?? texDummyLut) : texDummyLut, index: 2)
            enc.setTexture(slot.a, index: 3)
            enc.setTexture(writeOriginal ? slot.orig : slot.b, index: 4)
            enc.setBytes(&fp, length: MemoryLayout<FrontEndParamsGPU>.stride, index: 0)
            enc.setBytes(&gp, length: MemoryLayout<ColorGradeParamsGPU>.stride, index: 1)
            enc.dispatchThreadgroups(
                MTLSize(width: (inW + 15) / 16, height: (inH + 15) / 16, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
            )
            enc.endEncoding()
            passes += 1
        }
        var cur: MTLTexture = slot.a
        func other(_ t: MTLTexture) -> MTLTexture { t === slot.a ? slot.b : slot.a }

        // ---- Pass 2: detail (skipped when neutral) ------------------------------------
        if detail {
            let cb = cbFor("colorDetail")
            guard let enc = cb.makeComputeCommandEncoder() else { return nil }
            enc.label = "colorDetail"
            let dst = other(cur)
            var dtp = DetailParamsGPU(
                width: UInt32(inW), height: UInt32(inH),
                textureAmount: settings.textureDetail, clarityAmount: settings.clarity,
                dehazeAmount: settings.dehaze, ringRadius: 2.5,
                writeLumaAlpha: fxaa ? 1 : 0
            )
            enc.setTexture(cur, index: 0)
            enc.setTexture(dst, index: 1)
            enc.setBytes(&dtp, length: MemoryLayout<DetailParamsGPU>.stride, index: 0)
            dispatch2D(enc, pso: colorDetailPSO, w: inW, h: inH)
            enc.endEncoding()
            cur = dst
            passes += 1
        }

        // ---- Pass 3: FXAA (luma already in alpha) -------------------------------------
        if fxaa {
            let cb = cbFor("fxaa")
            guard let enc = cb.makeComputeCommandEncoder() else { return nil }
            enc.label = "fxaa"
            let dst = other(cur)
            var fp = FxaaParamsGPU(
                width: UInt32(inW), height: UInt32(inH),
                invWidth: 1.0 / Float(inW), invHeight: 1.0 / Float(inH),
                preset: UInt32(settings.fxaaQuality.rawValue)
            )
            enc.setTexture(cur, index: 0)
            enc.setTexture(dst, index: 1)
            enc.setBytes(&fp, length: MemoryLayout<FxaaParamsGPU>.stride, index: 0)
            dispatch2D(enc, pso: fxaaResolvePSO, w: inW, h: inH)
            enc.endEncoding()
            cur = dst
            passes += 1
        }

        // ---- Pass 4: MetalFX spatial upscale -----------------------------------------
        if wantScaler, let scaler = slot.scaler, let outA = slot.outA {
            let cb = cbFor("metalFX")
            scaler.colorTexture = cur
            scaler.inputContentWidth = inW
            scaler.inputContentHeight = inH
            scaler.outputTexture = outA
            scaler.encode(commandBuffer: cb)
            cur = outA
            passes += 1
        }

        // ---- Pass 5: sharpen + HUD protection + post-MetalFX EDR boost (one pass) -----
        let anyHud = settings.hudProtectBottomLeft || settings.hudProtectTopRight ||
                     settings.hudProtectBottomRight || settings.hudProtectTopLeft
        var hudTex: MTLTexture?
        if master, anyHud, let ref = hud, ref.texture.width == cur.width, ref.texture.height == cur.height, ref.slot != slotIndex {
            hudTex = ref.texture
        }
        let sharpen = master && settings.sharpen > 0.001
        let edrActive = master && settings.edrBoost > 0.001
        var outputIsGamma = gammaPath
        if sharpen || hudTex != nil || edrActive {
            let dst: MTLTexture
            if cur === slot.outA, let ob = slot.outB { dst = ob }
            else if cur === slot.outB, let oa = slot.outA { dst = oa }
            else { dst = other(cur) }
            let cb = cbFor("post")
            guard let enc = cb.makeComputeCommandEncoder() else { return nil }
            enc.label = "post"
            var pp = PostParamsGPU(
                width: UInt32(cur.width), height: UInt32(cur.height),
                sharpness: sharpen ? settings.sharpen : 0,
                hudEnabled: hudTex != nil ? 1 : 0,
                protectBottomLeft: settings.hudProtectBottomLeft ? 1 : 0,
                protectTopRight: settings.hudProtectTopRight ? 1 : 0,
                protectBottomRight: settings.hudProtectBottomRight ? 1 : 0,
                protectTopLeft: settings.hudProtectTopLeft ? 1 : 0,
                feather: 0.012,
                edrBoost: edrActive ? settings.edrBoost : 0,
                edrHeadroom: headroom,
                inputGamma: gammaPath ? 1 : 0
            )
            enc.setTexture(cur, index: 0)
            enc.setTexture(hudTex ?? cur, index: 1)
            enc.setTexture(dst, index: 2)
            enc.setBytes(&pp, length: MemoryLayout<PostParamsGPU>.stride, index: 0)
            dispatch2D(enc, pso: postPSO, w: cur.width, h: cur.height)
            enc.endEncoding()
            cur = dst
            passes += 1
            if edrActive && gammaPath {
                outputIsGamma = false
            }
        }

        let original: MTLTexture? = split ? slot.orig : nil
        return PipelineOutput(enhanced: cur, original: original, contentW: inW, contentH: inH, srLabel: srLabel,
                              computePasses: passes, isGamma: outputIsGamma)
    }

    static func autoScalerMode(grade: Bool, detail: Bool, fxaa: Bool, edrBoost: Float) -> MTLFXSpatialScalerColorProcessingMode {
        // EDR boost now runs post-MetalFX in postProcess, so MetalFX never drops to the 29.0 dB .hdr
        // tone-mapping mode — staying in .perceptual (32.9 dB) or .linear (32.6 dB) instead.
        _ = edrBoost
        if !grade && !detail && !fxaa { return .perceptual }
        return .linear
    }

    static func presentUVTransform(
        srcW: Int, srcH: Int, dstW: Int, dstH: Int, mode: AspectMode
    ) -> (scale: SIMD2<Float>, offset: SIMD2<Float>, panoWarp: Float) {
        let srcAspect = Float(max(srcW, 1)) / Float(max(srcH, 1))
        let dstAspect = Float(max(dstW, 1)) / Float(max(dstH, 1))
        switch mode {
        case .fit:
            if dstAspect > srcAspect {
                let wRatio = srcAspect / dstAspect
                return (SIMD2<Float>(wRatio, 1.0), SIMD2<Float>((1.0 - wRatio) * 0.5, 0.0), 0)
            } else {
                let hRatio = dstAspect / srcAspect
                return (SIMD2<Float>(1.0, hRatio), SIMD2<Float>(0.0, (1.0 - hRatio) * 0.5), 0)
            }
        case .panoramic:
            // Non-linear center-preserving 16:10 fill: u(x) = (1 - w)*x + w*x^3 with (1 - w) = minRatio.
            // Keeps center 1:1 undistorted and curves outer edges smoothly so 0% of the HUD is cropped.
            if abs(dstAspect - srcAspect) < 0.005 {
                return (SIMD2<Float>(1.0, 1.0), SIMD2<Float>(0.0, 0.0), 0)
            } else if dstAspect < srcAspect {
                let c = min(max(dstAspect / srcAspect, 0.5), 1.0)
                return (SIMD2<Float>(1.0, 1.0), SIMD2<Float>(0.0, 0.0), 1.0 - c)
            } else {
                let c = min(max(srcAspect / dstAspect, 0.5), 1.0)
                return (SIMD2<Float>(1.0, 1.0), SIMD2<Float>(0.0, 0.0), -(1.0 - c))
            }
        case .fillCrop:
            if dstAspect > srcAspect {
                let hRatio = dstAspect / srcAspect
                return (SIMD2<Float>(1.0, hRatio), SIMD2<Float>(0.0, (1.0 - hRatio) * 0.5), 0)
            } else {
                let wRatio = srcAspect / dstAspect
                return (SIMD2<Float>(wRatio, 1.0), SIMD2<Float>((1.0 - wRatio) * 0.5, 0.0), 0)
            }
        case .smartHybrid:
            if dstAspect > srcAspect {
                let hRatio = 1.0 + (dstAspect / srcAspect - 1.0) * 0.5
                return (SIMD2<Float>(1.0, hRatio), SIMD2<Float>(0.0, (1.0 - hRatio) * 0.5), 0)
            } else {
                let wRatio = 1.0 + (srcAspect / dstAspect - 1.0) * 0.5
                return (SIMD2<Float>(wRatio, 1.0), SIMD2<Float>((1.0 - wRatio) * 0.5, 0.0), 0)
            }
        case .stretch:
            return (SIMD2<Float>(1.0, 1.0), SIMD2<Float>(0.0, 0.0), 0)
        }
    }

    static func selectResampleMode(scaleRatioX: Float, scaleRatioY: Float, panoWarp: Float) -> UInt32 {
        if abs(panoWarp) > 0.0001 {
            return 1 // Catmull-Rom for panoramic non-linear warp
        }
        if abs(scaleRatioX - 1) <= 0.015 && abs(scaleRatioY - 1) <= 0.015 {
            return 0 // Exact 1:1 bilinear
        }
        if scaleRatioX < 0.985 || scaleRatioY < 0.985 {
            return 2 // Lanczos-2 AA downscale (upstream v2.2.2)
        }
        return 1 // Catmull-Rom bicubic upscale
    }

    private func encodePresent(cb: MTLCommandBuffer, target: MTLTexture, cached: CachedOutput, settings: EnhancementSettings) {
        let (uvScale, uvOffset, panoWarp) = Self.presentUVTransform(
            srcW: cached.contentW, srcH: cached.contentH,
            dstW: target.width, dstH: target.height,
            mode: settings.aspectMode
        )
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        // The fullscreen triangle writes every pixel (letterbox included) — no clear needed.
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let renc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        renc.label = "present"
        let split = settings.masterEnabled && settings.splitCompare && cached.original != nil
        // Exact bilinear when the content maps ~1:1 onto drawable pixels (fullscreen 1440p / 16:10 Retina),
        // Lanczos-2 AA when downscaling (upstream v2.2.2), Catmull-Rom bicubic for upscaling / panoramic warp.
        let shownW = Float(target.width) * uvScale.x
        let shownH = Float(target.height) * uvScale.y
        let scaleRatioX = shownW / Float(max(cached.enhanced.width, 1))
        let scaleRatioY = shownH / Float(max(cached.enhanced.height, 1))
        let resampleMode = Self.selectResampleMode(scaleRatioX: scaleRatioX, scaleRatioY: scaleRatioY, panoWarp: panoWarp)
        var pp = PresentParamsGPU(
            splitPos: settings.splitPosition,
            splitEnabled: split ? 1 : 0,
            showOriginal: 0,
            edrOutput: 1,
            uvScale: uvScale,
            uvOffset: uvOffset,
            enhancedGamma: cached.isGamma ? 1 : 0,
            resampleMode: resampleMode,
            panoWarp: panoWarp
        )
        renc.setRenderPipelineState(presentPSO)
        renc.setFragmentTexture(cached.enhanced, index: 0)
        renc.setFragmentTexture(cached.original ?? cached.enhanced, index: 1)
        renc.setFragmentBytes(&pp, length: MemoryLayout<PresentParamsGPU>.stride, index: 0)
        renc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        renc.endEncoding()
    }

    private func encodeScreenshotCopy(cb: MTLCommandBuffer, source: MTLTexture) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: source.width, height: source.height, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let staging = device.makeTexture(descriptor: desc), let blit = cb.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: source, to: staging)
        blit.endEncoding()
        return staging
    }

    // MARK: - Telemetry

    private func publishTelemetryIfDue(now: CFTimeInterval, settings: EnhancementSettings) {
        stateLock.lock()
        guard now - lastTelemetryCallback >= 0.25 else {
            stateLock.unlock()
            return
        }
        lastTelemetryCallback = now
        let cutoff = now - 1.0
        captureFrameTimes.removeAll { $0 < cutoff }
        uniqueFrameTimes.removeAll { $0 < cutoff }
        shownFrameTimes.removeAll { $0 < cutoff }
        telemetry.captureFPS = Double(captureFrameTimes.count)
        telemetry.uniqueContentFPS = Double(uniqueFrameTimes.count)
        telemetry.presentedFPS = Double(shownFrameTimes.count)
        telemetry.edrHeadroom = smoothedHeadroom
        telemetry.duplicateFramesSkipped = cadenceAnalyzer.duplicateCount
        telemetry.sceneCutsDetected = cadenceAnalyzer.sceneCutCount
        telemetry.pacerDrops = pacer.droppedFrames + poolDrops
        telemetry.displayRefreshHz = lastMeasuredRefreshInterval > 0 ? 1.0 / lastMeasuredRefreshInterval : 60.0
        telemetry.scanoutFPS = scanoutMetrics.scanoutFPS(referenceNow: now)
        telemetry.scanoutOnePercentLowFPS = scanoutMetrics.onePercentLowFPS()
        telemetry.presentP99Ms = scanoutMetrics.p99IntervalMs()
        if !latencySamples.isEmpty {
            let sorted = latencySamples.sorted()
            telemetry.latencyMs = sorted[sorted.count / 2]
        }
        if !ptsLatencySamples.isEmpty {
            let sorted = ptsLatencySamples.sorted()
            telemetry.captureToGlassMs = sorted[sorted.count / 2]
        }
        let fgUseful = pacer.interpolationUseful
        let contentMs = pacer.contentInterval * 1000
        let lateFG = pacer.lateInterpolations
        let isBypassed = settings.masterEnabled && settings.frameGen == .vtLowLatency2x && settings.autoBypassSlowFrameGen && fgLatencyGate.isBypassed
        telemetry.fgBypassed = isBypassed
        if !settings.masterEnabled || settings.frameGen == .off {
            telemetry.fgStatus = "Off"
        } else if !vtFrameGenSupported {
            telemetry.fgStatus = "Unsupported on this Mac"
        } else if isBypassed {
            let reason = fgLatencyGate.bypassReason ?? "ML latency > refresh"
            let action = settings.frameGenFallback == .hold30 ? "Hold 30 fps" : "Bypassed"
            telemetry.fgStatus = "\(action) (\(reason))"
        } else if let err = vtML.lastError {
            telemetry.fgStatus = "Error: \(err)"
        } else if vtML.isStarting {
            telemetry.fgStatus = "Loading Apple ML model…"
        } else if !fgUseful {
            telemetry.fgStatus = String(format: "Standby (content %.0f fps — needs ≤40 fps; enable 60→30 dedup)", 1000 / max(contentMs, 1))
        } else if vtML.isReady {
            telemetry.fgStatus = String(format: "Active 2× (%.1f ms, %llu late)", telemetry.fgMs, lateFG)
        } else {
            telemetry.fgStatus = "Standby (waiting for NV12 frames)"
        }
        let snap = telemetry
        let logDue = now - lastPerfLog >= 10.0
        if logDue { lastPerfLog = now }
        stateLock.unlock()

        if logDue {
            NSLog("[Veyra] perf cap=%.0f content=%.0f shown=%.0f scanout=%.0f low1%%=%.0f p99=%.1fms gpu=%.2fms lat=%.1fms ptsLat=%.1fms fgE2E=%.1fms fgProc=%.1fms passes=%d out=%@ sr=%@ fg=%@ drops=%llu dup=%llu edr=%.2f",
                  snap.captureFPS, snap.uniqueContentFPS, snap.presentedFPS, snap.scanoutFPS, snap.scanoutOnePercentLowFPS, snap.presentP99Ms,
                  snap.totalGpuMs, snap.latencyMs, snap.captureToGlassMs, snap.fgMs, snap.fgProcessMs, snap.gpuPasses,
                  snap.outputResolution, snap.srBackend, snap.fgStatus, snap.pacerDrops, snap.duplicateFramesSkipped, snap.edrHeadroom)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onTelemetryUpdate?(snap)
        }
    }

    // MARK: - Benchmark (offscreen, not concurrent with renderTick)

    /// Measures per-pass GPU time (each pass in its own command buffer) and the fused single-command-buffer
    /// total for the given frame + settings, plus the present pass into a `drawableW x drawableH` target.
    public func benchmark(buffer: CVPixelBuffer, settings: EnhancementSettings, iterations: Int = 30,
                          drawableW: Int = 2560, drawableH: Int = 1440, headroom: Float = 1.0) -> BenchmarkReport? {
        stateLock.lock()
        let lutState = lut
        stateLock.unlock()
        let frame = EngineFrame(
            buffer: buffer, seq: 1, isInterpolated: false,
            sourceFullRange: CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            pts: .zero
        )
        let targetDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: drawableW, height: drawableH, mipmapped: false)
        targetDesc.usage = [.renderTarget, .shaderRead]
        targetDesc.storageMode = .private
        guard let target = device.makeTexture(descriptor: targetDesc) else { return nil }

        var report = BenchmarkReport()
        var perPass: [String: Double] = [:]
        var order: [String] = []
        var fused = 0.0
        var present = 0.0
        let warmup = 5
        for iter in 0..<(warmup + iterations) {
            let slot = iter % Self.maxFramesInFlight
            // (a) per-pass command buffers
            var cbs: [(String, MTLCommandBuffer)] = []
            var retained: [Any] = []
            guard encodePipeline(frame: frame, settings: settings, headroom: headroom, lutState: lutState, slotIndex: slot, hud: nil,
                                 cbFor: { label in
                                     let cb = self.commandQueue.makeCommandBuffer()!
                                     cb.label = label
                                     cbs.append((label, cb))
                                     return cb
                                 }, retained: &retained) != nil else { return nil }
            cbs.forEach { $0.1.commit() }
            cbs.last?.1.waitUntilCompleted()
            cbs.forEach { $0.1.waitUntilCompleted() }

            // (b) fused single command buffer + present
            guard let fusedCB = commandQueue.makeCommandBuffer(), let presentCB = commandQueue.makeCommandBuffer() else { return nil }
            var retained2: [Any] = []
            guard let out = encodePipeline(frame: frame, settings: settings, headroom: headroom, lutState: lutState, slotIndex: slot, hud: nil,
                                           cbFor: { _ in fusedCB }, retained: &retained2) else { return nil }
            fusedCB.commit()
            let cached = CachedOutput(enhanced: out.enhanced, original: out.original, slot: slot,
                                      key: ProcessKey(frameToken: 0, settingsGen: 0, headroomQ: 0), token: 0,
                                      contentW: out.contentW, contentH: out.contentH, isGamma: out.isGamma)
            encodePresent(cb: presentCB, target: target, cached: cached, settings: settings)
            presentCB.commit()
            presentCB.waitUntilCompleted()
            withExtendedLifetime(retained) {}
            withExtendedLifetime(retained2) {}

            if iter >= warmup {
                for (label, cb) in cbs {
                    if perPass[label] == nil { order.append(label) }
                    perPass[label, default: 0] += (cb.gpuEndTime - cb.gpuStartTime) * 1000
                }
                fused += (fusedCB.gpuEndTime - fusedCB.gpuStartTime) * 1000
                present += (presentCB.gpuEndTime - presentCB.gpuStartTime) * 1000
                report.passCount = out.computePasses
                report.outputSize = (out.enhanced.width, out.enhanced.height)
            }
        }
        let n = Double(iterations)
        report.passMs = order.map { ($0, perPass[$0]! / n) }
        report.fusedTotalMs = fused / n
        report.presentMs = present / n
        return report
    }

    /// Measures one VTLowLatencyFrameInterpolation midframe (ms), or nil if unsupported.
    public func benchmarkFrameGeneration(previous: CVPixelBuffer, current: CVPixelBuffer, iterations: Int = 10) -> Double? {
        guard vtFrameGenSupported else { return nil }
        var total = 0.0
        var count = 0
        for i in 0..<(iterations + 2) {
            final class Box: @unchecked Sendable { var ms = 0.0; var ok = false }
            let box = Box()
            let sema = DispatchSemaphore(value: 0)
            vtML.interpolateMidframe(previous: previous, current: current,
                                     prevPTS: CMTimeMake(value: Int64(i * 2), timescale: 60),
                                     currPTS: CMTimeMake(value: Int64(i * 2 + 2), timescale: 60)) { buf, elapsed in
                box.ms = elapsed
                box.ok = buf != nil
                sema.signal()
            }
            sema.wait()
            if !box.ok { return nil }
            if i >= 2 { total += box.ms; count += 1 }
        }
        return count > 0 ? total / Double(count) : nil
    }

    // Exposed for tests: pacer & latency gate access under the engine lock.
    func withPacer<T>(_ body: (FramePacer<EngineFrame>) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(pacer)
    }

    func withLatencyGate<T>(_ body: (FrameLatencyGate) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(fgLatencyGate)
    }

    private static func textureToNSImage(_ tex: MTLTexture) -> NSImage? {
        let w = tex.width
        let h = tex.height
        var float16Buf = [UInt16](repeating: 0, count: w * h * 4)
        tex.getBytes(&float16Buf, bytesPerRow: w * 4 * 2, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)

        var rgba8 = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            for c in 0..<3 {
                let lin = Float(Float16(bitPattern: float16Buf[i * 4 + c]))
                let clamped = min(max(lin.isNaN ? 0 : lin, 0), 1)
                let srgb = clamped <= 0.0031308 ? clamped * 12.92 : (1.055 * pow(clamped, 1.0 / 2.4) - 0.055)
                rgba8[i * 4 + c] = UInt8(min(max(srgb * 255.0 + 0.5, 0), 255))
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba8) as CFData),
              let cg = CGImage(
                  width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: w, height: h))
    }

    public func shutdown() {
        traceLogger.flush()
        vtML.shutdown()
    }
}

// SPDX-License-Identifier: GPL-3.0-only
// Apple Silicon VideoToolbox ML Frame Interpolation & Super Resolution (macOS 26/27+)
// Verified on Apple M5: VTLowLatencyFrameInterpolation processes 1920x1080 420v in ~10.8 ms.

import Foundation
import CoreVideo
import CoreMedia
import VideoToolbox

public final class VideoToolboxMLProcessor: @unchecked Sendable {
    public static let minimumDestinationBuffers = 6

    // Status is written on the ML queue and read from the render/telemetry threads.
    private let statusLock = NSLock()
    private var _isReady = false
    private var _isStarting = false
    private var _lastError: String?
    private var _lastProcessMs: Double = 0

    public var isReady: Bool { statusLock.lock(); defer { statusLock.unlock() }; return _isReady }
    public var isStarting: Bool { statusLock.lock(); defer { statusLock.unlock() }; return _isStarting }
    public var lastError: String? { statusLock.lock(); defer { statusLock.unlock() }; return _lastError }
    public var lastProcessMs: Double { statusLock.lock(); defer { statusLock.unlock() }; return _lastProcessMs }

    private func setStatus(ready: Bool? = nil, starting: Bool? = nil, error: String?? = nil, ms: Double? = nil) {
        statusLock.lock()
        if let r = ready { _isReady = r }
        if let s = starting { _isStarting = s }
        if let e = error { _lastError = e }
        if let m = ms { _lastProcessMs = m }
        statusLock.unlock()
    }

    private let queue = DispatchQueue(label: "com.veyra.vt.ml", qos: .userInteractive)
    private var processor: AnyObject?
    private var configuredWidth: Int = 0
    private var configuredHeight: Int = 0
    private var configuredFormat: OSType = 0
    private var dstPool: CVPixelBufferPool?
    private var isShutDown = false
    // Avoid re-running an expensive failing startSession() on every frame.
    private var failedConfig: (Int, Int, OSType)?
    private var failedAt: CFAbsoluteTime = 0

    // Low-latency ML Super Resolution (VTLowLatencySuperResolutionScaler, macOS 26/27+)
    private let srQueue = DispatchQueue(label: "com.veyra.vt.sr", qos: .userInteractive)
    private var srProcessor: AnyObject?
    private var srConfigKey: (Int, Int, OSType, Int)?
    private var srDstPool: CVPixelBufferPool?
    private var srFailedKey: (Int, Int, OSType)?
    private var srFailedAt: CFAbsoluteTime = 0
    private var _lastSrError: String?
    public var lastSrError: String? { statusLock.lock(); defer { statusLock.unlock() }; return _lastSrError }

    private func setSrError(_ err: String?) {
        statusLock.lock()
        _lastSrError = err
        statusLock.unlock()
    }

    public static var isFrameInterpolationSupported: Bool {
        if #available(macOS 26.0, *) {
            return VTLowLatencyFrameInterpolationConfiguration.isSupported
        }
        return false
    }

    public static var isLowLatencySRSupported: Bool {
        if #available(macOS 26.0, *) {
            return VTLowLatencySuperResolutionScalerConfiguration.isSupported
        }
        return false
    }

    public init() {}

    deinit {
        shutdown()
    }

    /// Starts the ML session ahead of time so the first interpolation does not stall on model load.
    public func ensureStarted(width: Int, height: Int, format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
        queue.async { [weak self] in
            self?.ensureStartedLocked(width: width, height: height, format: format)
        }
    }

    private func ensureStartedLocked(width: Int, height: Int, format: OSType) {
        guard !isShutDown else { return }
        guard width > 0, height > 0 else { return }
        if processor != nil && configuredWidth == width && configuredHeight == height && configuredFormat == format { return }
        if let f = failedConfig, f == (width, height, format), CFAbsoluteTimeGetCurrent() - failedAt < 5.0 { return }

        guard #available(macOS 26.0, *) else {
            setStatus(ready: false, error: .some("Requires macOS 26.0+"))
            return
        }
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported else {
            setStatus(ready: false, error: .some("Hardware frame interpolation unsupported"))
            return
        }

        if #available(macOS 27.0, *) {
            let maxDim = VTLowLatencyFrameInterpolationConfiguration.maximumDimension(forSpatialScaleFactor: 1) ?? 1920
            let maxPix = VTLowLatencyFrameInterpolationConfiguration.maximumPixelCount(forSpatialScaleFactor: 1) ?? (1920 * 1080)
            if width > maxDim || height > maxDim || (width * height) > maxPix {
                endSessionLocked()
                setStatus(ready: false, error: .some("Resolution \(width)x\(height) exceeds VT ML FG limit (\(maxDim)px)"))
                return
            }
        }

        endSessionLocked()
        setStatus(ready: false, starting: true, error: .some(nil))
        configuredWidth = width
        configuredHeight = height
        configuredFormat = format

        guard let cfg = VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: width,
            frameHeight: height,
            numberOfInterpolatedFrames: 1
        ) else {
            failedConfig = (width, height, format)
            failedAt = CFAbsoluteTimeGetCurrent()
            setStatus(ready: false, starting: false, error: .some("Failed to build VT FI config for \(width)x\(height)"))
            return
        }

        let proc = VTFrameProcessor()
        do {
            try proc.startSession(configuration: cfg)
            processor = proc
            // Destination buffers use the SAME pixel format (and therefore range) as the source,
            // so real and interpolated frames decode identically (no brightness pumping).
            dstPool = makePool(width: width, height: height, format: format, baseAttrs: cfg.destinationPixelBufferAttributes)
            setStatus(ready: dstPool != nil, starting: false, error: .some(dstPool == nil ? "Destination pool creation failed" : nil))
            failedConfig = nil
        } catch {
            processor = nil
            failedConfig = (width, height, format)
            failedAt = CFAbsoluteTimeGetCurrent()
            setStatus(ready: false, starting: false, error: .some(error.localizedDescription))
        }
    }

    private func makePool(width: Int, height: Int, format: OSType, baseAttrs: [String: Any]) -> CVPixelBufferPool? {
        var attrs = baseAttrs
        attrs[kCVPixelBufferWidthKey as String] = width
        attrs[kCVPixelBufferHeightKey as String] = height
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = format
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        if attrs[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
        }
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: Self.minimumDestinationBuffers
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, attrs as CFDictionary, &pool) == kCVReturnSuccess,
              let created = pool else {
            return nil
        }
        // Pre-allocate the minimum set so the first interpolations do not hit IOSurface allocation.
        var warm: [CVPixelBuffer] = []
        for _ in 0..<Self.minimumDestinationBuffers {
            var b: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, created, &b) == kCVReturnSuccess, let b {
                warm.append(b)
            }
        }
        warm.removeAll()
        return created
    }

    /// Returns the buffer if it can be fed to VTLowLatencyFrameInterpolation zero-copy (biplanar 420, IOSurface).
    public func prepareInputBuffer(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        if (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
           CVPixelBufferGetIOSurface(buffer) != nil {
            return buffer
        }
        return nil
    }

    /// Runs hardware-accelerated ML midpoint interpolation (phase 0.5) between `previous` and `current`.
    /// Runs asynchronously on the dedicated ML queue and delivers the interpolated `CVPixelBuffer`.
    /// The returned buffer comes from a pool; it is only recycled after every reference (pacer queue,
    /// in-flight GPU command buffers) has been released.
    public func interpolateMidframe(
        previous: CVPixelBuffer,
        current: CVPixelBuffer,
        prevPTS: CMTime,
        currPTS: CMTime,
        completion: @escaping @Sendable (CVPixelBuffer?, Double) -> Void
    ) {
        let w = CVPixelBufferGetWidth(current)
        let h = CVPixelBufferGetHeight(current)
        let fmt = CVPixelBufferGetPixelFormatType(current)
        let prevRef = UncheckedSendablePixelBuffer(previous)
        let currRef = UncheckedSendablePixelBuffer(current)

        queue.async { [weak self] in
            guard let self = self, !self.isShutDown else {
                completion(nil, 0)
                return
            }
            self.ensureStartedLocked(width: w, height: h, format: fmt)
            guard #available(macOS 26.0, *),
                  let proc = self.processor as? VTFrameProcessor,
                  let pool = self.dstPool else {
                completion(nil, 0)
                return
            }

            var outBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer) == kCVReturnSuccess,
                  let dst = outBuffer else {
                completion(nil, 0)
                return
            }

            let midPTS = CMTimeMultiplyByFloat64(CMTimeAdd(prevPTS, currPTS), multiplier: 0.5)
            guard let fPrev = VTFrameProcessorFrame(buffer: prevRef.buffer, presentationTimeStamp: prevPTS),
                  let fCurr = VTFrameProcessorFrame(buffer: currRef.buffer, presentationTimeStamp: currPTS),
                  let fOut = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: midPTS),
                  let params = VTLowLatencyFrameInterpolationParameters(
                      sourceFrame: fCurr,
                      previousFrame: fPrev,
                      interpolationPhase: [0.5],
                      destinationFrames: [fOut]
                  ) else {
                completion(nil, 0)
                return
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            let sema = DispatchSemaphore(value: 0)
            var outErr: Error?
            proc.process(parameters: params) { _, err in
                outErr = err
                sema.signal()
            }
            sema.wait()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

            if let err = outErr {
                self.setStatus(error: .some(err.localizedDescription), ms: elapsedMs)
                completion(nil, elapsedMs)
            } else {
                CVBufferPropagateAttachments(currRef.buffer, dst)
                self.setStatus(error: .some(nil), ms: elapsedMs)
                completion(dst, elapsedMs)
            }
        }
    }

    public func shutdown() {
        queue.sync {
            isShutDown = true
            endSessionLocked()
        }
        srQueue.sync {
            endSrSessionLocked()
        }
    }

    // MARK: - Low-Latency ML Super Resolution (VTLowLatencySuperResolutionScaler)

    /// Returns the best supported integer/float scale factor for `width × height` (prefers 2.0×),
    /// or `nil` if the system or input dimensions are unsupported.
    public static func supportedSRScaleFactor(width: Int, height: Int) -> Float? {
        guard #available(macOS 26.0, *),
              VTLowLatencySuperResolutionScalerConfiguration.isSupported else {
            return nil
        }
        let factors = VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(
            frameWidth: width,
            frameHeight: height
        )
        guard !factors.isEmpty else { return nil }
        if let twoX = factors.first(where: { abs($0 - 2.0) < 0.01 }) {
            return twoX
        }
        return factors.max()
    }

    /// Synchronously runs Apple's low-latency ML super-resolution scaler on a biplanar 420 IOSurface
    /// buffer (e.g. 720p -> 1440p). Returns the upscaled CVPixelBuffer, scale factor, and process ms.
    public func upscaleLowLatency(
        buffer: CVPixelBuffer,
        presentationTime: CMTime = .zero
    ) -> (buffer: CVPixelBuffer, scaleFactor: Float, elapsedMs: Double)? {
        guard prepareInputBuffer(buffer) != nil else { return nil }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        let inputRef = UncheckedSendablePixelBuffer(buffer)

        return srQueue.sync { () -> (CVPixelBuffer, Float, Double)? in
            guard !isShutDown else { return nil }
            guard #available(macOS 26.0, *) else {
                setSrError("Requires macOS 26.0+")
                return nil
            }
            guard let scale = Self.supportedSRScaleFactor(width: w, height: h) else {
                let maxDim: Int
                if #available(macOS 27.0, *) {
                    maxDim = VTLowLatencySuperResolutionScalerConfiguration.maximumDimension(forSpatialScaleFactor: 2.0)
                        ?? VTLowLatencySuperResolutionScalerConfiguration.maximumDimensions.map { Int($0.width) } ?? 1280
                } else {
                    maxDim = VTLowLatencySuperResolutionScalerConfiguration.maximumDimensions.map { Int($0.width) } ?? 1280
                }
                setSrError("Input \(w)×\(h) exceeds VT ML SR limit (\(maxDim)px)")
                return nil
            }
            if let f = srFailedKey, f == (w, h, fmt), CFAbsoluteTimeGetCurrent() - srFailedAt < 5.0 {
                return nil
            }
            let scaleQ = Int((scale * 100.0).rounded())
            if srProcessor == nil || srConfigKey == nil || srConfigKey! != (w, h, fmt, scaleQ) {
                endSrSessionLocked()
                let cfg = VTLowLatencySuperResolutionScalerConfiguration(
                    frameWidth: w,
                    frameHeight: h,
                    scaleFactor: scale
                )
                let proc = VTFrameProcessor()
                do {
                    try proc.startSession(configuration: cfg)
                    let outW = Int((Double(w) * Double(scale)).rounded())
                    let outH = Int((Double(h) * Double(scale)).rounded())
                    guard let pool = makePool(
                        width: outW,
                        height: outH,
                        format: fmt,
                        baseAttrs: cfg.destinationPixelBufferAttributes
                    ) else {
                        proc.endSession()
                        srFailedKey = (w, h, fmt)
                        srFailedAt = CFAbsoluteTimeGetCurrent()
                        setSrError("VT ML SR destination pool creation failed")
                        return nil
                    }
                    srProcessor = proc
                    srDstPool = pool
                    srConfigKey = (w, h, fmt, scaleQ)
                    srFailedKey = nil
                    setSrError(nil)
                } catch {
                    srFailedKey = (w, h, fmt)
                    srFailedAt = CFAbsoluteTimeGetCurrent()
                    setSrError(error.localizedDescription)
                    return nil
                }
            }

            guard let proc = srProcessor as? VTFrameProcessor,
                  let pool = srDstPool else { return nil }
            var outOpt: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outOpt) == kCVReturnSuccess,
                  let dst = outOpt else {
                return nil
            }
            guard let fSrc = VTFrameProcessorFrame(buffer: inputRef.buffer, presentationTimeStamp: presentationTime),
                  let fDst = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: presentationTime) else {
                return nil
            }
            let params = VTLowLatencySuperResolutionScalerParameters(sourceFrame: fSrc, destinationFrame: fDst)
            let t0 = CFAbsoluteTimeGetCurrent()
            let sema = DispatchSemaphore(value: 0)
            var outErr: Error?
            proc.process(parameters: params) { _, err in
                outErr = err
                sema.signal()
            }
            sema.wait()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            if let err = outErr {
                setSrError(err.localizedDescription)
                return nil
            }
            CVBufferPropagateAttachments(inputRef.buffer, dst)
            setSrError(nil)
            return (dst, scale, elapsedMs)
        }
    }

    private func endSrSessionLocked() {
        if #available(macOS 26.0, *), let proc = srProcessor as? VTFrameProcessor {
            proc.endSession()
        }
        srProcessor = nil
        srDstPool = nil
        srConfigKey = nil
    }

    private func endSessionLocked() {
        if #available(macOS 26.0, *), let proc = processor as? VTFrameProcessor {
            proc.endSession()
        }
        processor = nil
        dstPool = nil
        configuredWidth = 0
        configuredHeight = 0
        configuredFormat = 0
        setStatus(ready: false, starting: false)
    }
}

private struct UncheckedSendablePixelBuffer: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}

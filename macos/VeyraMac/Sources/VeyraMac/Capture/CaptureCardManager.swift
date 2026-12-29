// SPDX-License-Identifier: GPL-3.0-only
// Ultra-low-latency UVC Capture Card (UGREEN 25854, Elgato, AVerMedia, etc.) + Video File Source.

import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

public struct CaptureDeviceInfo: Identifiable, Hashable {
    public let id: String
    public let name: String
    public let isExternalCaptureCard: Bool
}

public struct CaptureFormatPreset: Identifiable, Hashable {
    public let id: String
    public let width: Int32
    public let height: Int32
    public let maxFPS: Double
    public var label: String { "\(width)×\(height) @ \(Int(round(maxFPS)))fps" }

    /// Finds the best matching format preset for a saved preference (exact ID first, then exact
    /// dimensions + closest FPS, then closest resolution). Returns nil only if `formats` is empty.
    public static func matchSaved(
        in formats: [CaptureFormatPreset],
        formatID: String,
        width: Int32,
        height: Int32,
        fps: Double
    ) -> CaptureFormatPreset? {
        guard !formats.isEmpty else { return nil }
        if !formatID.isEmpty, let exact = formats.first(where: { $0.id == formatID }) {
            return exact
        }
        if width > 0 && height > 0 {
            let sameRes = formats.filter { $0.width == width && $0.height == height }
            if !sameRes.isEmpty {
                if fps > 0 {
                    return sameRes.min { abs($0.maxFPS - fps) < abs($1.maxFPS - fps) }
                }
                return sameRes.max { $0.maxFPS < $1.maxFPS }
            }
        }
        return nil
    }
}

public final class CaptureCardManager: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let videoQueue = DispatchQueue(label: "com.veyra.capture.video", qos: .userInteractive)
    private var currentInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?

    // Saved capture request for automatic reconnect / runtime-error recovery (upstream v2.2.2/v2.2.7)
    private struct CaptureRequest {
        var deviceID: String
        var width: Int32
        var height: Int32
        var fps: Double
    }
    private var activeRequest: CaptureRequest?
    private var disconnectRequested = false
    private var notificationObservers: [NSObjectProtocol] = []

    // Local Video File playback
    private var player: AVPlayer?
    private var videoItemOutput: AVPlayerItemVideoOutput?
    private var fileTimer: DispatchSourceTimer?
    private var fileLoopObserver: Any?

    public var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    public var onStatusChange: ((String) -> Void)?
    public var onFormatChange: ((String) -> Void)?
    public var onDeviceEvent: ((String) -> Void)?
    public private(set) var activeFormatSummary = "—"
    private var droppedFrames: UInt64 = 0

    public override init() {
        super.init()
        registerDeviceObservers()
    }

    deinit {
        for obs in notificationObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        notificationObservers.removeAll()
    }

    private func registerDeviceObservers() {
        let nc = NotificationCenter.default
        let disconnected = nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let dev = note.object as? AVCaptureDevice else { return }
            self.videoQueue.async { [weak self] in
                guard let self, let req = self.activeRequest, req.deviceID == dev.uniqueID else { return }
                NSLog("[Veyra] Capture device disconnected: %@", dev.localizedName)
                DispatchQueue.main.async {
                    self.onFormatChange?("Disconnected")
                    self.onStatusChange?("Capture card disconnected: \(dev.localizedName)")
                    self.onDeviceEvent?("Capture card disconnected — waiting to reconnect…")
                }
            }
        }
        let connected = nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let dev = note.object as? AVCaptureDevice else { return }
            self.videoQueue.async { [weak self] in
                guard let self, !self.disconnectRequested, let req = self.activeRequest, req.deviceID == dev.uniqueID else { return }
                NSLog("[Veyra] Capture device reconnected: %@ — restoring %dx%d @ %.0f fps", dev.localizedName, req.width, req.height, req.fps)
                self.startCaptureLocked(deviceID: req.deviceID, width: req.width, height: req.height, fps: req.fps)
                DispatchQueue.main.async {
                    self.onDeviceEvent?("Reconnected \(dev.localizedName) (\(req.width)×\(req.height) @ \(Int(round(req.fps)))fps)")
                }
            }
        }
        let runtimeError = nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            guard let self else { return }
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let desc = err?.localizedDescription ?? "Unknown capture runtime error"
            NSLog("[Veyra] Capture session runtime error: %@", desc)
            self.videoQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.disconnectRequested, let req = self.activeRequest else { return }
                self.startCaptureLocked(deviceID: req.deviceID, width: req.width, height: req.height, fps: req.fps)
            }
            DispatchQueue.main.async {
                self.onStatusChange?("Capture error — recovering: \(desc)")
            }
        }
        notificationObservers = [disconnected, connected, runtimeError]
    }

    public func discoverVideoDevices() -> [CaptureDeviceInfo] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video,
            position: .unspecified
        )
        let mapped = discovery.devices.map { dev -> CaptureDeviceInfo in
            let lower = dev.localizedName.lowercased()
            let isCard = dev.deviceType == .external ||
                lower.contains("ugreen") ||
                lower.contains("capture") ||
                lower.contains("elgato") ||
                lower.contains("avermedia") ||
                lower.contains("cam link") ||
                lower.contains("hdmi") ||
                lower.contains("uvc")
            return CaptureDeviceInfo(id: dev.uniqueID, name: dev.localizedName, isExternalCaptureCard: isCard)
        }
        // Always sort external capture cards (like UGREEN 25854) first!
        return mapped.sorted { lhs, rhs in
            if lhs.isExternalCaptureCard != rhs.isExternalCaptureCard {
                return lhs.isExternalCaptureCard
            }
            return lhs.name < rhs.name
        }
    }

    public func availableFormats(forDeviceID deviceID: String) -> [CaptureFormatPreset] {
        guard let dev = AVCaptureDevice(uniqueID: deviceID) else { return [] }
        var seen = Set<String>()
        var result: [CaptureFormatPreset] = []
        for fmt in dev.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let maxFps = fmt.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
            let roundedFps = round(maxFps)
            let key = "\(dims.width)x\(dims.height)@\(Int(roundedFps))"
            if seen.insert(key).inserted {
                result.append(CaptureFormatPreset(id: key, width: dims.width, height: dims.height, maxFPS: roundedFps))
            }
        }
        return result.sorted {
            if $0.width != $1.width { return $0.width > $1.width }
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.maxFPS > $1.maxFPS
        }
    }

    public func startCapture(deviceID: String, preferredWidth: Int32 = 1920, preferredHeight: Int32 = 1080, preferredFPS: Double = 60) {
        stopFilePlayback()
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.disconnectRequested = false
            self.activeRequest = CaptureRequest(deviceID: deviceID, width: preferredWidth, height: preferredHeight, fps: preferredFPS)
            self.startCaptureLocked(deviceID: deviceID, width: preferredWidth, height: preferredHeight, fps: preferredFPS)
        }
    }

    private func startCaptureLocked(deviceID: String, width: Int32, height: Int32, fps: Double) {
        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        if let oldIn = currentInput {
            session.removeInput(oldIn)
            currentInput = nil
        }
        if let oldOut = videoOutput {
            session.removeOutput(oldOut)
            videoOutput = nil
        }

        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.onStatusChange?("Capture device not found") }
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) {
                session.addInput(input)
                currentInput = input
            }

            let output = AVCaptureVideoDataOutput()
            // Request native 420v NV12 so VideoToolbox ML Frame Interpolation runs zero-copy!
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(output) {
                session.addOutput(output)
                videoOutput = output
            }

            // Pick best matching format (prefer NV12 420v, matching resolution & FPS).
            // UGREEN 25854 exposes DISCRETE ranges per format (60.0002 / 50 / 30 / 20 / 10 fps), so the
            // exact matching range must be chosen and its own CMTime used.
            var bestFormat: AVCaptureDevice.Format?
            var bestRange: AVFrameRateRange?
            var bestScore = Int.min
            for fmt in device.formats {
                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                let sub = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
                for range in fmt.videoSupportedFrameRateRanges {
                    let score = Self.score(width: dims.width, height: dims.height, subtype: sub,
                                           maxRate: range.maxFrameRate, wantW: width, wantH: height, wantFPS: fps)
                    if score > bestScore {
                        bestScore = score
                        bestFormat = fmt
                        bestRange = range
                    }
                }
            }

            // IMPORTANT (macOS): AVCaptureSession re-applies its preset's default frame rate when it
            // starts (the UGREEN 25854 falls back to 20 fps = 1000000/20000000) unless the device stays
            // locked for configuration until startRunning() returns. Measured on this device:
            // unlock-before-start = 19.75 fps, lock-held-through-start = 59.69 fps.
            try device.lockForConfiguration()
            if let chosen = bestFormat {
                device.activeFormat = chosen
                if let range = bestRange {
                    // Use the EXACT CMTime reported by AVFrameRateRange (e.g. 1000000/60000240 on UGREEN 25854);
                    // a rounded 1/60 CMTime throws NSInvalidArgumentException on AVCaptureDALDevice.
                    device.activeVideoMinFrameDuration = range.minFrameDuration
                    device.activeVideoMaxFrameDuration = range.minFrameDuration
                }
            }
            session.commitConfiguration()
            session.startRunning()
            device.unlockForConfiguration()

            // Verify the negotiated rate and re-apply once if the session still overrode it.
            if let range = bestRange, CMTimeCompare(device.activeVideoMinFrameDuration, range.minFrameDuration) != 0 {
                NSLog("[Veyra] Capture frame duration overridden (%.3f fps), re-applying %.3f fps",
                      1.0 / max(CMTimeGetSeconds(device.activeVideoMinFrameDuration), 1e-6), range.maxFrameRate)
                if (try? device.lockForConfiguration()) != nil {
                    device.activeVideoMinFrameDuration = range.minFrameDuration
                    device.activeVideoMaxFrameDuration = range.minFrameDuration
                    device.unlockForConfiguration()
                }
            }

            let activeDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let activeFPS = 1.0 / max(CMTimeGetSeconds(device.activeVideoMinFrameDuration), 1e-6)
            let sub = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
            let fmtName = Self.fourCC(sub)
            let summary = String(format: "%d×%d %@ @ %.2f fps", activeDims.width, activeDims.height, fmtName, activeFPS)
            NSLog("[Veyra] Capture active: %@ — %@ (requested %d×%d @ %.0f)", device.localizedName, summary, width, height, fps)
            activeFormatSummary = summary
            let msg = "Live: \(device.localizedName) (\(summary))"
            DispatchQueue.main.async {
                self.onFormatChange?(summary)
                self.onStatusChange?(msg)
            }
        } catch {
            session.commitConfiguration()
            DispatchQueue.main.async { self.onStatusChange?("Capture error: \(error.localizedDescription)") }
        }
    }

    /// Format/range score: exact resolution, native NV12 (420v), then the frame rate closest to the request
    /// (never a lower discrete rate like 20 fps when 60 is available).
    static func score(width: Int32, height: Int32, subtype: FourCharCode, maxRate: Double,
                      wantW: Int32, wantH: Int32, wantFPS: Double) -> Int {
        var score = 0
        if width == wantW && height == wantH { score += 10_000 }
        else if width == 1920 && height == 1080 { score += 5_000 }
        if subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange { score += 3_000 }
        else if subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange { score += 2_000 }
        // Closest rate wins; rates above the request are preferred over rates below it.
        let diff = maxRate - wantFPS
        score += diff >= -0.5 ? 1_000 - Int(min(abs(diff), 100) * 5) : 500 - Int(min(abs(diff), 100) * 5)
        return score
    }

    static func fourCC(_ v: FourCharCode) -> String {
        let bytes = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        return String(bytes: bytes, encoding: .ascii) ?? "\(v)"
    }

    public func stopCapture() {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.disconnectRequested = true
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onFrame?(pb, pts)
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        droppedFrames += 1
        if droppedFrames == 1 || droppedFrames % 120 == 0 {
            NSLog("[Veyra] AVCapture dropped %llu late frame(s)", droppedFrames)
        }
    }

    // MARK: - Local Video File Playback

    public func startFilePlayback(url: URL) {
        stopCapture()
        stopFilePlayback()

        let item = AVPlayerItem(url: url)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(out)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.actionAtItemEnd = .none

        fileLoopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak avPlayer] _ in
            avPlayer?.seek(to: .zero)
            avPlayer?.play()
        }

        self.player = avPlayer
        self.videoItemOutput = out
        avPlayer.play()

        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(8))
        timer.setEventHandler { [weak self] in
            guard let self = self, let out = self.videoItemOutput else { return }
            let itemTime = out.itemTime(forHostTime: CACurrentMediaTime())
            if itemTime.isValid && out.hasNewPixelBuffer(forItemTime: itemTime) {
                var displayTime = CMTime.zero
                if let pb = out.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &displayTime) {
                    self.onFrame?(pb, displayTime)
                }
            }
        }
        timer.resume()
        self.fileTimer = timer
        DispatchQueue.main.async { self.onStatusChange?("Playing: \(url.lastPathComponent)") }
    }

    public func setFilePaused(_ paused: Bool) {
        if paused { player?.pause() } else { player?.play() }
    }

    public func stopFilePlayback() {
        fileTimer?.cancel()
        fileTimer = nil
        if let obs = fileLoopObserver {
            NotificationCenter.default.removeObserver(obs)
            fileLoopObserver = nil
        }
        player?.pause()
        player = nil
        videoItemOutput = nil
    }
}

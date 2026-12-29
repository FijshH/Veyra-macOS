// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum SourceKind: String, CaseIterable, Codable, Identifiable {
    case captureCard = "Capture Card"
    case mediaFile = "Video File"
    case testPattern = "Test Pattern (30fps)"
    public var id: String { rawValue }
}

public enum FxaaQuality: Int, CaseIterable, Codable, Identifiable {
    case off = 0
    case medium = 3
    case high = 4
    case ultra = 5

    public var id: Int { rawValue }
    public var label: String {
        switch self {
        case .off: return "Off"
        case .medium: return "Medium (Preset 3)"
        case .high: return "High (Preset 4)"
        case .ultra: return "Ultra (Preset 5)"
        }
    }
}

public enum SuperResolutionMode: String, CaseIterable, Codable, Identifiable {
    case off = "Off (Native)"
    case metalFXSpatial1440p = "MetalFX Spatial → 1440p (Retina)"
    case metalFXSpatial4K = "MetalFX Spatial → 4K (2160p)"
    case vtLowLatencyML = "VideoToolbox ML SR (≤720p)"

    public var id: String { rawValue }
}

public enum FrameGenMode: String, CaseIterable, Codable, Identifiable {
    case off = "Off (Lowest Latency)"
    case vtLowLatency2x = "Apple VT ML Frame Gen 2× (30→60fps)"

    public var id: String { rawValue }
}

public enum FrameGenFallbackMode: String, CaseIterable, Codable, Identifiable {
    case passthrough = "Bypass FG & Dedup (60fps Passthrough)"
    case hold30 = "Hold 30fps Evenly (No ML, Zero Judder)"

    public var id: String { rawValue }
}

public enum AspectMode: String, CaseIterable, Codable, Identifiable {
    case fit = "Fit (16:9 Native)"
    case panoramic = "Panoramic 16:10 (1:1 Center · Zero Crop)"
    case smartHybrid = "Smart 16:10 (50/50 Hybrid)"
    case fillCrop = "Fill Crop (16:10 · Zero Stretch)"
    case stretch = "Stretch (16:10 · Zero Crop)"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .fit: return "16:9 Fit"
        case .panoramic: return "16:10 Pano"
        case .smartHybrid: return "16:10 Smart"
        case .fillCrop: return "16:10 Crop"
        case .stretch: return "16:10 Stretch"
        }
    }

    public var next: AspectMode {
        let all = Self.allCases
        let idx = all.firstIndex(of: self) ?? 0
        return all[(idx + 1) % all.count]
    }
}

public enum CaptureColorSpace: Int, CaseIterable, Codable, Identifiable {
    case rec709 = 0
    case rec601 = 1
    case rec2020 = 2

    public var id: Int { rawValue }
    public var label: String {
        switch self {
        case .rec709: return "Rec.709 (Xbox / HDMI SDR)"
        case .rec601: return "Rec.601"
        case .rec2020: return "Rec.2020 (HDR Signal)"
        }
    }
}

public struct EnhancementSettings: Codable, Equatable {
    /// Bump when defaults change in a way existing users must receive (see `migrated()`).
    public static let currentSchemaVersion = 4
    public var schemaVersion: Int = EnhancementSettings.currentSchemaVersion

    // Master bypass
    public var masterEnabled: Bool = true
    public var splitCompare: Bool = false
    public var splitPosition: Float = 0.5

    // Capture & Cadence
    public var colorSpace: CaptureColorSpace = .rec709
    public var fullRange: Bool = false
    public var deduplicate60To30: Bool = false // only needed for 30->60 Frame Generation

    // Denoise (Veyra Bilateral Mean)
    public var denoiseEnabled: Bool = false
    public var denoiseLuma: Float = 0.22
    public var denoiseChroma: Float = 0.35

    // Anti-Aliasing (Veyra FXAA)
    public var fxaaQuality: FxaaQuality = .off

    // Super Resolution & Sharpening
    public var superResolution: SuperResolutionMode = .metalFXSpatial1440p
    public var sharpen: Float = 0.0

    // Frame Generation (VideoToolbox Low-Latency ML)
    public var frameGen: FrameGenMode = .off
    /// Automatically bypass BOTH FG and 60->30 dedup if end-to-end ML latency exceeds the display
    /// refresh period (prevents 33/16.7 ms judder on hardware like base M6 at 60 Hz — issue #3).
    public var autoBypassSlowFrameGen: Bool = true
    public var frameGenFallback: FrameGenFallbackMode = .passthrough
    public var hudProtectBottomLeft: Bool = true   // GTA 6 minimap
    public var hudProtectTopRight: Bool = true     // GTA 6 wanted stars / ammo
    public var hudProtectBottomRight: Bool = false
    public var hudProtectTopLeft: Bool = false

    // Color Grade & Detail (Veyra ColorGrade + ColorDetail) — neutral = pass skipped entirely
    public var exposure: Float = 0.0
    public var contrast: Float = 1.0
    public var saturation: Float = 1.0
    public var vibrance: Float = 0.0
    public var temperature: Float = 0.0
    public var tint: Float = 0.0
    public var shadows: Float = 0.0
    public var highlights: Float = 0.0
    public var textureDetail: Float = 0.0
    public var clarity: Float = 0.0
    public var dehaze: Float = 0.0
    public var edrBoost: Float = 0.0

    // 3D LUT (.cube)
    public var lutPath: String = ""
    public var lutStrength: Float = 1.0

    // Audio monitoring
    public var audioMonitoringEnabled: Bool = true
    public var audioVolume: Float = 0.85

    // Display & UI
    public var showTelemetryHUD: Bool = true
    /// VSync on: tear-free, presents on the next refresh. Off: presents immediately (may tear).
    public var displaySync: Bool = true
    /// Cinema / fullscreen: never show the floating Original/Split/Controls bar.
    public var hideFloatingBarInCinema: Bool = false
    /// Screen fill / aspect mode for 16:10 MacBook Retina displays.
    public var aspectMode: AspectMode = .fit

    // Persisted capture device & format preferences (issue #2)
    public var preferredCaptureDeviceID: String = ""
    public var preferredCaptureDeviceName: String = ""
    public var preferredCaptureFormatID: String = ""
    public var preferredCaptureWidth: Int32 = 0
    public var preferredCaptureHeight: Int32 = 0
    public var preferredCaptureFPS: Double = 0
    public var preferredAudioDeviceID: String = ""
    public var preferredAudioDeviceName: String = ""

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, masterEnabled, splitCompare, splitPosition, colorSpace, fullRange, deduplicate60To30
        case denoiseEnabled, denoiseLuma, denoiseChroma, fxaaQuality, superResolution, sharpen, frameGen
        case autoBypassSlowFrameGen, frameGenFallback
        case hudProtectBottomLeft, hudProtectTopRight, hudProtectBottomRight, hudProtectTopLeft
        case exposure, contrast, saturation, vibrance, temperature, tint, shadows, highlights
        case textureDetail, clarity, dehaze, edrBoost, lutPath, lutStrength
        case audioMonitoringEnabled, audioVolume, showTelemetryHUD, displaySync, hideFloatingBarInCinema, aspectMode
        case preferredCaptureDeviceID, preferredCaptureDeviceName, preferredCaptureFormatID
        case preferredCaptureWidth, preferredCaptureHeight, preferredCaptureFPS
        case preferredAudioDeviceID, preferredAudioDeviceName
    }

    /// Tolerant decoding: a missing/unknown key keeps its default instead of discarding the whole file.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EnhancementSettings()
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? def }
        schemaVersion = v(.schemaVersion, 1)
        masterEnabled = v(.masterEnabled, d.masterEnabled)
        splitCompare = v(.splitCompare, d.splitCompare)
        splitPosition = v(.splitPosition, d.splitPosition)
        colorSpace = v(.colorSpace, d.colorSpace)
        fullRange = v(.fullRange, d.fullRange)
        deduplicate60To30 = v(.deduplicate60To30, d.deduplicate60To30)
        denoiseEnabled = v(.denoiseEnabled, d.denoiseEnabled)
        denoiseLuma = v(.denoiseLuma, d.denoiseLuma)
        denoiseChroma = v(.denoiseChroma, d.denoiseChroma)
        fxaaQuality = v(.fxaaQuality, d.fxaaQuality)
        superResolution = v(.superResolution, d.superResolution)
        sharpen = v(.sharpen, d.sharpen)
        frameGen = v(.frameGen, d.frameGen)
        autoBypassSlowFrameGen = v(.autoBypassSlowFrameGen, d.autoBypassSlowFrameGen)
        frameGenFallback = v(.frameGenFallback, d.frameGenFallback)
        hudProtectBottomLeft = v(.hudProtectBottomLeft, d.hudProtectBottomLeft)
        hudProtectTopRight = v(.hudProtectTopRight, d.hudProtectTopRight)
        hudProtectBottomRight = v(.hudProtectBottomRight, d.hudProtectBottomRight)
        hudProtectTopLeft = v(.hudProtectTopLeft, d.hudProtectTopLeft)
        exposure = v(.exposure, d.exposure)
        contrast = v(.contrast, d.contrast)
        saturation = v(.saturation, d.saturation)
        vibrance = v(.vibrance, d.vibrance)
        temperature = v(.temperature, d.temperature)
        tint = v(.tint, d.tint)
        shadows = v(.shadows, d.shadows)
        highlights = v(.highlights, d.highlights)
        textureDetail = v(.textureDetail, d.textureDetail)
        clarity = v(.clarity, d.clarity)
        dehaze = v(.dehaze, d.dehaze)
        edrBoost = v(.edrBoost, d.edrBoost)
        lutPath = v(.lutPath, d.lutPath)
        lutStrength = v(.lutStrength, d.lutStrength)
        audioMonitoringEnabled = v(.audioMonitoringEnabled, d.audioMonitoringEnabled)
        audioVolume = v(.audioVolume, d.audioVolume)
        showTelemetryHUD = v(.showTelemetryHUD, d.showTelemetryHUD)
        displaySync = v(.displaySync, d.displaySync)
        hideFloatingBarInCinema = v(.hideFloatingBarInCinema, d.hideFloatingBarInCinema)
        aspectMode = v(.aspectMode, d.aspectMode)
        preferredCaptureDeviceID = v(.preferredCaptureDeviceID, d.preferredCaptureDeviceID)
        preferredCaptureDeviceName = v(.preferredCaptureDeviceName, d.preferredCaptureDeviceName)
        preferredCaptureFormatID = v(.preferredCaptureFormatID, d.preferredCaptureFormatID)
        preferredCaptureWidth = v(.preferredCaptureWidth, d.preferredCaptureWidth)
        preferredCaptureHeight = v(.preferredCaptureHeight, d.preferredCaptureHeight)
        preferredCaptureFPS = v(.preferredCaptureFPS, d.preferredCaptureFPS)
        preferredAudioDeviceID = v(.preferredAudioDeviceID, d.preferredAudioDeviceID)
        preferredAudioDeviceName = v(.preferredAudioDeviceName, d.preferredAudioDeviceName)
    }

    /// Upgrades settings saved by older builds. Schema < 3 (v2.2.1 macOS preview) defaulted to a heavy
    /// filter chain; those users are moved to the Pure Upscaler default, keeping audio/UI preferences.
    public func migrated() -> EnhancementSettings {
        var s = self
        if schemaVersion < 3 {
            var fresh = EnhancementSettings.defaultStartup
            fresh.audioMonitoringEnabled = audioMonitoringEnabled
            fresh.audioVolume = audioVolume
            fresh.showTelemetryHUD = showTelemetryHUD
            fresh.colorSpace = colorSpace
            fresh.fullRange = fullRange
            s = fresh
        }
        s.schemaVersion = Self.currentSchemaVersion
        return s.sanitized()
    }

    /// Clamps every slider to its UI range and replaces non-finite values.
    public func sanitized() -> EnhancementSettings {
        var s = self
        func c(_ x: Float, _ lo: Float, _ hi: Float, _ def: Float) -> Float { x.isFinite ? min(max(x, lo), hi) : def }
        s.splitPosition = c(s.splitPosition, 0.02, 0.98, 0.5)
        s.denoiseLuma = c(s.denoiseLuma, 0, 1, 0.22)
        s.denoiseChroma = c(s.denoiseChroma, 0, 1, 0.35)
        s.sharpen = c(s.sharpen, 0, 1, 0)
        s.exposure = c(s.exposure, -2, 2, 0)
        s.contrast = c(s.contrast, 0.5, 2, 1)
        s.saturation = c(s.saturation, 0, 2, 1)
        s.vibrance = c(s.vibrance, -1, 1, 0)
        s.temperature = c(s.temperature, -1, 1, 0)
        s.tint = c(s.tint, -1, 1, 0)
        s.shadows = c(s.shadows, -1, 1, 0)
        s.highlights = c(s.highlights, -1, 1, 0)
        s.textureDetail = c(s.textureDetail, -1, 1, 0)
        s.clarity = c(s.clarity, -1, 1, 0)
        s.dehaze = c(s.dehaze, -1, 1, 0)
        s.edrBoost = c(s.edrBoost, 0, 1, 0)
        s.lutStrength = c(s.lutStrength, 0, 1, 1)
        s.audioVolume = c(s.audioVolume, 0, 1, 0.85)
        if !s.preferredCaptureFPS.isFinite || s.preferredCaptureFPS < 0 || s.preferredCaptureFPS > 240 {
            s.preferredCaptureFPS = 0
        }
        if s.preferredCaptureWidth < 0 || s.preferredCaptureHeight < 0 {
            s.preferredCaptureWidth = 0
            s.preferredCaptureHeight = 0
        }
        return s
    }

    // Curated presets

    /// Default: Pure Upscaler · Ultra-Low Latency.
    /// NV12 -> one convert pass -> MetalFX Spatial 1440p (1:1 Retina) -> present. No FG, no dedup,
    /// no denoise/FXAA/sharpen/grade — every disabled stage costs zero GPU passes.
    public static var pureUpscaler: EnhancementSettings {
        EnhancementSettings()
    }

    public static var defaultStartup: EnhancementSettings { pureUpscaler }

    /// Opt-in: 30 -> 60 fps Apple ML frame generation with Veyra's enhancement chain (adds ~1 frame latency).
    public static var gta6XboxSeriesS60fps: EnhancementSettings {
        var s = EnhancementSettings()
        s.deduplicate60To30 = true
        s.denoiseEnabled = true
        s.denoiseLuma = 0.20
        s.denoiseChroma = 0.35
        s.fxaaQuality = .high
        s.superResolution = .metalFXSpatial1440p
        s.sharpen = 0.45
        s.frameGen = .vtLowLatency2x
        s.hudProtectBottomLeft = true
        s.hudProtectTopRight = true
        s.contrast = 1.06
        s.saturation = 1.08
        s.vibrance = 0.15
        s.shadows = 0.06
        s.temperature = 0.02
        s.textureDetail = 0.20
        s.clarity = 0.18
        s.dehaze = 0.14
        s.edrBoost = 0.40
        return s
    }

    /// Veyra enhancement chain without frame generation.
    public static var gta6LowLatency: EnhancementSettings {
        var s = EnhancementSettings.gta6XboxSeriesS60fps
        s.frameGen = .off
        s.deduplicate60To30 = false
        s.denoiseEnabled = false
        s.fxaaQuality = .medium
        s.superResolution = .metalFXSpatial1440p
        s.sharpen = 0.50
        return s
    }

    public static var cinemaHDR: EnhancementSettings {
        var s = EnhancementSettings()
        s.deduplicate60To30 = false
        s.frameGen = .off
        s.denoiseEnabled = true
        s.denoiseLuma = 0.15
        s.denoiseChroma = 0.25
        s.fxaaQuality = .ultra
        s.superResolution = .metalFXSpatial4K
        s.sharpen = 0.30
        s.contrast = 1.10
        s.saturation = 1.12
        s.vibrance = 0.20
        s.clarity = 0.22
        s.dehaze = 0.16
        s.edrBoost = 0.65
        return s
    }

    public static var passthrough: EnhancementSettings {
        var s = EnhancementSettings()
        s.masterEnabled = false
        s.superResolution = .off
        return s
    }
}

public struct PipelineTelemetry: Equatable {
    public var inputResolution: String = "—"
    public var outputResolution: String = "—"
    public var captureFPS: Double = 0
    public var uniqueContentFPS: Double = 0
    public var presentedFPS: Double = 0
    public var totalGpuMs: Double = 0
    public var gpuPasses: Int = 0
    /// Smoothed end-to-end ML FG latency (submit -> completion callback) in ms.
    public var fgMs: Double = 0
    /// Smoothed internal VideoToolbox `process()` duration in ms.
    public var fgProcessMs: Double = 0
    /// True when the latency gate automatically bypassed ML FG (and dedup in passthrough mode).
    public var fgBypassed: Bool = false
    /// Median Veyra arrival -> on-glass (CAMetalDrawable presentedTime) latency.
    public var latencyMs: Double = 0
    /// Median capture timestamp (sample-buffer PTS, host clock) -> on-glass latency.
    public var captureToGlassMs: Double = 0
    /// True display-scanout FPS measured from CAMetalDrawable.presentedTime (upstream v2.2.4).
    public var scanoutFPS: Double = 0
    /// True display-scanout 1% Low FPS (inverse of worst 1% present intervals).
    public var scanoutOnePercentLowFPS: Double = 0
    /// p99 scanout present interval in ms.
    public var presentP99Ms: Double = 0
    /// Measured display refresh rate in Hz.
    public var displayRefreshHz: Double = 60.0
    public var pacerDrops: UInt64 = 0
    public var srBackend: String = "Off"
    public var fgStatus: String = "Off"
    public var captureFormat: String = "—"
    public var metal4Supported: Bool = false
    public var metalFXSupported: Bool = false
    public var vtFrameGenSupported: Bool = false
    public var edrHeadroom: Double = 1.0
    public var deviceName: String = ""
    public var duplicateFramesSkipped: UInt64 = 0
    public var sceneCutsDetected: UInt64 = 0

    public init() {}
}

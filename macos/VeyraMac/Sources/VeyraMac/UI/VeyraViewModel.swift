// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers

@MainActor
public final class VeyraViewModel: ObservableObject {
    @Published public var settings: EnhancementSettings {
        didSet {
            guard settings != oldValue else { return }
            engine?.updateSettings(settings)
            scheduleSave()
            if settings.audioVolume != oldValue.audioVolume {
                audioMonitor.setVolume(settings.audioVolume)
            }
        }
    }
    @Published public var sourceKind: SourceKind = .captureCard
    @Published public var cinemaMode: Bool = false {
        didSet {
            guard cinemaMode != oldValue else { return }
            if cinemaMode { pointerActivity() } else { floatingBarHideTask?.cancel(); floatingBarVisible = true }
        }
    }
    @Published public var isPaused: Bool = false
    @Published public var telemetry = PipelineTelemetry()
    @Published public var statusMessage: String = "Initializing…"
    @Published public var lutError: String?
    @Published public var toastMessage: String?

    @Published public var videoDevices: [CaptureDeviceInfo] = []
    @Published public var selectedVideoDeviceID: String = ""
    @Published public var availableFormats: [CaptureFormatPreset] = []
    @Published public var selectedFormatID: String = ""

    @Published public var audioDevices: [AudioInputDeviceInfo] = []
    @Published public var selectedAudioDeviceID: String = ""

    @Published public var selectedVideoFileURL: URL?
    @Published public var captureFormat: String = "—"
    /// Cinema floating bar visibility (auto-hides after pointer inactivity).
    @Published public var floatingBarVisible: Bool = true
    private var floatingBarHideTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    public let engine: MetalEnhancementEngine?
    private let captureManager = CaptureCardManager()
    private let audioMonitor = AudioMonitorEngine()

    nonisolated private static var settingsURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Veyra", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }

    public init() {
        let loaded = Self.loadSettings() ?? EnhancementSettings.defaultStartup
        self.settings = loaded
        self.engine = MetalEnhancementEngine()
        Self.writeSettings(loaded) // persist migrated schema immediately

        self.engine?.updateSettings(loaded)
        self.engine?.onTelemetryUpdate = { [weak self] snap in
            Task { @MainActor in
                self?.telemetry = snap
            }
        }
        self.engine?.onLutError = { [weak self] err in
            Task { @MainActor in
                self?.lutError = err
            }
        }

        captureManager.onFrame = { [weak self] pb, pts in
            self?.engine?.submitIncomingFrame(pb, presentationTime: pts)
        }
        captureManager.onStatusChange = { [weak self] msg in
            Task { @MainActor in
                self?.statusMessage = msg
            }
        }
        captureManager.onFormatChange = { [weak self] fmt in
            Task { @MainActor in
                self?.captureFormat = fmt
            }
        }
        captureManager.onDeviceEvent = { [weak self] msg in
            Task { @MainActor in
                self?.showToast(msg)
            }
        }

        refreshDevicesAndStart()
    }

    public func refreshDevicesAndStart() {
        videoDevices = captureManager.discoverVideoDevices()
        audioDevices = audioMonitor.discoverAudioInputDevices()

        // Prefer the user's saved capture card (exact ID first, then name) before falling back
        // to the first external capture card (fixes issue #2 format/device reset across restarts).
        let preferredCard = videoDevices.first(where: {
            !settings.preferredCaptureDeviceID.isEmpty && $0.id == settings.preferredCaptureDeviceID
        }) ?? videoDevices.first(where: {
            !settings.preferredCaptureDeviceName.isEmpty && $0.name == settings.preferredCaptureDeviceName
        }) ?? videoDevices.first(where: \.isExternalCaptureCard) ?? videoDevices.first

        if let card = preferredCard {
            selectedVideoDeviceID = card.id
            availableFormats = captureManager.availableFormats(forDeviceID: card.id)
            let savedFormat = CaptureFormatPreset.matchSaved(
                in: availableFormats,
                formatID: settings.preferredCaptureFormatID,
                width: settings.preferredCaptureWidth,
                height: settings.preferredCaptureHeight,
                fps: settings.preferredCaptureFPS
            )
            let chosenFormat = savedFormat
                ?? availableFormats.first(where: { $0.width == 1920 && $0.height == 1080 && $0.maxFPS >= 59 })
                ?? availableFormats.first(where: { $0.width == 1920 && $0.height == 1080 })
                ?? availableFormats.first
            if let fmt = chosenFormat {
                selectedFormatID = fmt.id
            }
        }

        let preferredAudio = audioDevices.first(where: {
            !settings.preferredAudioDeviceID.isEmpty && $0.id == settings.preferredAudioDeviceID
        }) ?? audioDevices.first(where: {
            !settings.preferredAudioDeviceName.isEmpty && $0.name == settings.preferredAudioDeviceName
        }) ?? audioDevices.first(where: \.isCaptureCard) ?? audioDevices.first

        if let audio = preferredAudio {
            selectedAudioDeviceID = audio.id
        }

        // Request camera/mic permissions if needed, then start capture or test pattern
        if !selectedVideoDeviceID.isEmpty && videoDevices.contains(where: { $0.id == selectedVideoDeviceID && ($0.isExternalCaptureCard || $0.id == settings.preferredCaptureDeviceID) }) {
            sourceKind = .captureCard
            startSelectedCapture()
        } else {
            sourceKind = .testPattern
            engine?.setSourceKind(.testPattern)
            statusMessage = "30fps Test Pattern (plug in capture card & click Refresh)"
        }
    }

    public func switchSource(_ kind: SourceKind) {
        sourceKind = kind
        engine?.setSourceKind(kind)
        switch kind {
        case .captureCard:
            captureManager.stopFilePlayback()
            if selectedVideoDeviceID.isEmpty {
                refreshDevicesAndStart()
            } else {
                startSelectedCapture()
            }
        case .mediaFile:
            captureManager.stopCapture()
            audioMonitor.stop()
            if let url = selectedVideoFileURL {
                captureManager.startFilePlayback(url: url)
            } else {
                openVideoFilePanel()
            }
        case .testPattern:
            captureManager.stopCapture()
            captureManager.stopFilePlayback()
            audioMonitor.stop()
            statusMessage = "Built-in 30fps Motion Test Pattern"
        }
    }

    public func startSelectedCapture() {
        guard !selectedVideoDeviceID.isEmpty else {
            statusMessage = "No capture device selected"
            return
        }
        let fmt = availableFormats.first(where: { $0.id == selectedFormatID })
        let w = fmt?.width ?? (settings.preferredCaptureWidth > 0 ? settings.preferredCaptureWidth : 1920)
        let h = fmt?.height ?? (settings.preferredCaptureHeight > 0 ? settings.preferredCaptureHeight : 1080)
        let fps = fmt?.maxFPS ?? (settings.preferredCaptureFPS > 0 ? settings.preferredCaptureFPS : 60.0)

        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            Task { @MainActor in
                guard let self = self else { return }
                if !granted {
                    self.statusMessage = "Camera permission denied — allow Veyra in System Settings → Privacy"
                    return
                }
                self.engine?.setSourceKind(.captureCard)
                self.captureManager.startCapture(
                    deviceID: self.selectedVideoDeviceID,
                    preferredWidth: w,
                    preferredHeight: h,
                    preferredFPS: fps
                )
            }
        }

        if settings.audioMonitoringEnabled && !selectedAudioDeviceID.isEmpty {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self = self, granted else { return }
                    self.audioMonitor.startMonitoring(
                        deviceID: self.selectedAudioDeviceID,
                        volume: self.settings.audioVolume,
                        enabled: self.settings.audioMonitoringEnabled
                    )
                }
            }
        }
    }

    public func selectVideoDevice(_ id: String) {
        selectedVideoDeviceID = id
        if let dev = videoDevices.first(where: { $0.id == id }) {
            settings.preferredCaptureDeviceID = dev.id
            settings.preferredCaptureDeviceName = dev.name
        }
        availableFormats = captureManager.availableFormats(forDeviceID: id)
        let chosen = CaptureFormatPreset.matchSaved(
            in: availableFormats,
            formatID: settings.preferredCaptureFormatID,
            width: settings.preferredCaptureWidth,
            height: settings.preferredCaptureHeight,
            fps: settings.preferredCaptureFPS
        )
        ?? availableFormats.first(where: { $0.width == 1920 && $0.height == 1080 && $0.maxFPS >= 59 })
        ?? availableFormats.first
        if let f = chosen {
            selectedFormatID = f.id
            settings.preferredCaptureFormatID = f.id
            settings.preferredCaptureWidth = f.width
            settings.preferredCaptureHeight = f.height
            settings.preferredCaptureFPS = f.maxFPS
        }
        Self.writeSettings(settings)
        if sourceKind == .captureCard {
            startSelectedCapture()
        }
    }

    public func selectFormat(_ id: String) {
        selectedFormatID = id
        if let fmt = availableFormats.first(where: { $0.id == id }) {
            if let dev = videoDevices.first(where: { $0.id == selectedVideoDeviceID }) {
                settings.preferredCaptureDeviceID = dev.id
                settings.preferredCaptureDeviceName = dev.name
            }
            settings.preferredCaptureFormatID = fmt.id
            settings.preferredCaptureWidth = fmt.width
            settings.preferredCaptureHeight = fmt.height
            settings.preferredCaptureFPS = fmt.maxFPS
            Self.writeSettings(settings)
        }
        if sourceKind == .captureCard {
            startSelectedCapture()
        }
    }

    public func selectAudioDevice(_ id: String) {
        selectedAudioDeviceID = id
        if let dev = audioDevices.first(where: { $0.id == id }) {
            settings.preferredAudioDeviceID = dev.id
            settings.preferredAudioDeviceName = dev.name
            Self.writeSettings(settings)
        }
        if sourceKind == .captureCard && settings.audioMonitoringEnabled {
            audioMonitor.startMonitoring(deviceID: id, volume: settings.audioVolume, enabled: true)
        }
    }

    public func retryFrameGeneration() {
        engine?.retryFrameGeneration()
        showToast("Re-probing Apple ML Frame Generation…")
    }

    public func cycleSuperResolution() {
        let modes: [SuperResolutionMode] = [.off, .metalFXSpatial1440p, .metalFXSpatial4K]
        let idx = modes.firstIndex(of: settings.superResolution) ?? 0
        let next = modes[(idx + 1) % modes.count]
        settings.superResolution = next
        showToast("SR: \(next.rawValue)")
    }

    public func setAudioMonitoring(_ enabled: Bool) {
        settings.audioMonitoringEnabled = enabled
        audioMonitor.setEnabled(enabled, activeDeviceID: selectedAudioDeviceID.isEmpty ? nil : selectedAudioDeviceID)
    }

    public func togglePause() {
        isPaused.toggle()
        engine?.setPaused(isPaused)
        if sourceKind == .mediaFile {
            captureManager.setFilePaused(isPaused)
        }
    }

    public func applyPreset(_ preset: EnhancementSettings, name: String) {
        var next = preset
        // Preserve user's audio, display aspect, capture preferences & LUT path unless passthrough
        next.audioMonitoringEnabled = settings.audioMonitoringEnabled
        next.audioVolume = settings.audioVolume
        next.showTelemetryHUD = settings.showTelemetryHUD
        next.displaySync = settings.displaySync
        next.aspectMode = settings.aspectMode
        next.hideFloatingBarInCinema = settings.hideFloatingBarInCinema
        next.autoBypassSlowFrameGen = settings.autoBypassSlowFrameGen
        next.frameGenFallback = settings.frameGenFallback
        next.preferredCaptureDeviceID = settings.preferredCaptureDeviceID
        next.preferredCaptureDeviceName = settings.preferredCaptureDeviceName
        next.preferredCaptureFormatID = settings.preferredCaptureFormatID
        next.preferredCaptureWidth = settings.preferredCaptureWidth
        next.preferredCaptureHeight = settings.preferredCaptureHeight
        next.preferredCaptureFPS = settings.preferredCaptureFPS
        next.preferredAudioDeviceID = settings.preferredAudioDeviceID
        next.preferredAudioDeviceName = settings.preferredAudioDeviceName
        if !settings.lutPath.isEmpty && name != "Original" {
            next.lutPath = settings.lutPath
            next.lutStrength = settings.lutStrength
        }
        settings = next
        showToast("Preset applied: \(name)")
    }

    public func cycleAspectMode() {
        let next = settings.aspectMode.next
        settings.aspectMode = next
        showToast("Aspect: \(next.rawValue)")
    }

    public func openVideoFilePanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie, .video]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            selectedVideoFileURL = url
            sourceKind = .mediaFile
            engine?.setSourceKind(.mediaFile)
            captureManager.startFilePlayback(url: url)
        }
    }

    public func openLutFilePanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            settings.lutPath = url.path
            showToast("Loaded 3D LUT: \(url.lastPathComponent)")
        }
    }

    public func clearLut() {
        settings.lutPath = ""
        lutError = nil
    }

    public func takeScreenshot() {
        engine?.captureScreenshot { [weak self] image in
            guard let self = self, let image = image,
                  let tiff = image.tiffRepresentation else {
                self?.showToast("Screenshot failed")
                return
            }
            // Move PNG encoding & disk write off the main thread (upstream v2.2.2) so capture never hitches.
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else {
                    Task { @MainActor in self?.showToast("Screenshot encoding failed") }
                    return
                }
                let pics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first!
                let dir = pics.appendingPathComponent("Veyra", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
                let url = dir.appendingPathComponent("Veyra_\(formatter.string(from: Date())).png")
                do {
                    try png.write(to: url, options: .atomic)
                    let name = url.lastPathComponent
                    Task { @MainActor in
                        self?.showToast("Saved PNG → ~/Pictures/Veyra/\(name)")
                    }
                } catch {
                    let msg = error.localizedDescription
                    Task { @MainActor in
                        self?.showToast("Save error: \(msg)")
                    }
                }
            }
        }
    }

    public func shutdown() {
        saveTask?.cancel()
        Self.writeSettings(settings)
        captureManager.stopCapture()
        captureManager.stopFilePlayback()
        audioMonitor.stop()
        engine?.shutdown()
    }

    private func showToast(_ text: String) {
        toastMessage = text
        Task {
            try? await Task.sleep(for: .seconds(3))
            if toastMessage == text {
                toastMessage = nil
            }
        }
    }

    // MARK: - Cinema floating bar / fullscreen overlays

    /// Pointer moved over the viewport: show the floating bar, then auto-hide after 2 s of inactivity.
    public func pointerActivity() {
        guard cinemaMode, !settings.hideFloatingBarInCinema else { return }
        if !floatingBarVisible { floatingBarVisible = true }
        floatingBarHideTask?.cancel()
        floatingBarHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.cinemaMode else { return }
            self.floatingBarVisible = false
        }
    }

    /// Pointer over the floating bar itself: never hide it under the cursor.
    public func floatingBarHovered(_ inside: Bool) {
        if inside {
            floatingBarHideTask?.cancel()
            floatingBarVisible = true
        } else {
            pointerActivity()
        }
    }

    public func toggleFloatingBarHidden() {
        settings.hideFloatingBarInCinema.toggle()
        floatingBarVisible = !settings.hideFloatingBarInCinema
        if !settings.hideFloatingBarInCinema { pointerActivity() }
    }

    public func toggleTelemetryHUD() {
        settings.showTelemetryHUD.toggle()
    }

    /// ⌘⇧C: leave cinema mode and bring every control back.
    public func showAllControls() {
        cinemaMode = false
        floatingBarVisible = true
        settings.hideFloatingBarInCinema = false
    }

    // MARK: - Persistence

    /// Debounced: slider drags no longer write JSON to disk on every tick.
    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = settings
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            Self.writeSettings(snapshot)
        }
    }

    private static func writeSettings(_ s: EnhancementSettings) {
        if let data = try? JSONEncoder().encode(s) {
            try? data.write(to: Self.settingsURL, options: .atomic)
        }
    }

    nonisolated static func loadSettings(from url: URL? = nil) -> EnhancementSettings? {
        guard let data = try? Data(contentsOf: url ?? settingsURL),
              let decoded = try? JSONDecoder().decode(EnhancementSettings.self, from: data) else { return nil }
        return decoded.migrated()
    }
}

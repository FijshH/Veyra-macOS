// SPDX-License-Identifier: GPL-3.0-only
// Ultra-low-latency CoreAudio capture-card audio monitoring (UGREEN 25854 -> Mac speakers/headphones).

import Foundation
import AVFoundation
import CoreAudio

public struct AudioInputDeviceInfo: Identifiable, Hashable {
    public let id: String
    public let name: String
    public let deviceID: AudioDeviceID
    public let isCaptureCard: Bool
}

public final class AudioMonitorEngine: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var session: AVCaptureSession?
    private var previewOutput: AVCaptureAudioPreviewOutput?
    private let queue = DispatchQueue(label: "com.veyra.audio.monitor", qos: .userInteractive)
    private var currentVolume: Float = 0.85
    private var isEnabled: Bool = true

    public func discoverAudioInputDevices() -> [AudioInputDeviceInfo] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .microphone],
            mediaType: .audio,
            position: .unspecified
        )
        let mapped = discovery.devices.map { dev -> AudioInputDeviceInfo in
            let lower = dev.localizedName.lowercased()
            let isCard = lower.contains("ugreen") || lower.contains("capture") ||
                lower.contains("elgato") || lower.contains("avermedia") || lower.contains("hdmi")
            return AudioInputDeviceInfo(id: dev.uniqueID, name: dev.localizedName, deviceID: 0, isCaptureCard: isCard)
        }
        return mapped.sorted { lhs, rhs in
            if lhs.isCaptureCard != rhs.isCaptureCard { return lhs.isCaptureCard }
            return lhs.name < rhs.name
        }
    }

    public func startMonitoring(deviceID: String, volume: Float, enabled: Bool) {
        currentVolume = volume
        isEnabled = enabled
        queue.async { [weak self] in
            self?.startLocked(deviceID: deviceID)
        }
    }

    private func startLocked(deviceID: String) {
        stopLocked()
        guard isEnabled else { return }
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { return }

        let cap = AVCaptureSession()
        cap.beginConfiguration()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            if cap.canAddInput(input) {
                cap.addInput(input)
            }
            let preview = AVCaptureAudioPreviewOutput()
            preview.volume = currentVolume
            if cap.canAddOutput(preview) {
                cap.addOutput(preview)
                self.previewOutput = preview
            }
            cap.commitConfiguration()
            cap.startRunning()
            self.session = cap
        } catch {
            cap.commitConfiguration()
            NSLog("[Veyra Audio] Failed to start monitoring: %@", error.localizedDescription)
        }
    }

    public func setVolume(_ volume: Float) {
        currentVolume = min(max(volume, 0), 1)
        queue.async { [weak self] in
            guard let self = self else { return }
            self.previewOutput?.volume = self.isEnabled ? self.currentVolume : 0
        }
    }

    public func setEnabled(_ enabled: Bool, activeDeviceID: String?) {
        isEnabled = enabled
        queue.async { [weak self] in
            guard let self = self else { return }
            if !enabled {
                self.stopLocked()
            } else if let devID = activeDeviceID {
                self.startLocked(deviceID: devID)
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func stopLocked() {
        if let cap = session, cap.isRunning {
            cap.stopRunning()
        }
        session = nil
        previewOutput = nil
    }
}

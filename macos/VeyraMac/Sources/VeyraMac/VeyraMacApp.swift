// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit

@main
public struct VeyraMacApp: App {
    @StateObject private var vm = VeyraViewModel()

    public init() {}

    public var body: some Scene {
        WindowGroup("Veyra · Real-time GPU Video Enhancement") {
            ContentView(vm: vm)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    vm.shutdown()
                }
        }
        .defaultSize(width: 1440, height: 860)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open Video File…") { vm.openVideoFilePanel() }
                    .keyboardShortcut("o", modifiers: [.command])
                Button("Load 3D .cube LUT…") { vm.openLutFilePanel() }
                    .keyboardShortcut("l", modifiers: [.command])
                Button("Save Screenshot (PNG)") { vm.takeScreenshot() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandMenu("Enhancement") {
                Button("Toggle Master Enhancement") { vm.settings.masterEnabled.toggle() }
                    .keyboardShortcut("m", modifiers: [.command])
                Button("Cycle Aspect / 16:10 Screen Fill") { vm.cycleAspectMode() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                Button("Toggle Split-Screen Compare") { vm.settings.splitCompare.toggle() }
                    .keyboardShortcut("b", modifiers: [.command])
                Button("Toggle Frame Generation (30→60)") {
                    vm.settings.frameGen = (vm.settings.frameGen == .off) ? .vtLowLatency2x : .off
                }
                .keyboardShortcut("g", modifiers: [.command])
                Button(vm.cinemaMode ? "Show All Controls" : "Enter Cinema Mode") {
                    if vm.cinemaMode { vm.showAllControls() } else { vm.cinemaMode = true; vm.pointerActivity() }
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                Button("Hide / Show Floating Bar (Cinema)") { vm.toggleFloatingBarHidden() }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Button("Hide / Show Telemetry HUD") { vm.toggleTelemetryHUD() }
                    .keyboardShortcut("t", modifiers: [.command])
                Toggle("Display Sync (VSync)", isOn: $vm.settings.displaySync)
                Button("Pause / Resume Preview") { vm.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command])
            }
        }
    }
}

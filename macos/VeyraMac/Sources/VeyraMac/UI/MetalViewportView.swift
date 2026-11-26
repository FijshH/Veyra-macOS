// SPDX-License-Identifier: GPL-3.0-only
// Low-latency CAMetalLayer viewport.
//  * Rendering never runs on the main thread (SwiftUI/telemetry updates cannot delay video).
//  * Frame arrival triggers an immediate render (event-driven present) when frame generation is off;
//    a display link on its own thread drives paced presentation (frame generation, test pattern).
//  * Late-latched presentation (drawable acquired before the newest frame is taken); VSync can be disabled.

import SwiftUI
import AppKit
import QuartzCore
import Metal

public struct MetalViewportView: NSViewRepresentable {
    public let engine: MetalEnhancementEngine?
    public let displaySync: Bool

    public init(engine: MetalEnhancementEngine?, displaySync: Bool = true) {
        self.engine = engine
        self.displaySync = displaySync
    }

    public func makeNSView(context: Context) -> VeyraMetalView {
        let v = VeyraMetalView(engine: engine)
        v.setDisplaySync(displaySync)
        return v
    }

    public func updateNSView(_ nsView: VeyraMetalView, context: Context) {
        nsView.setDisplaySync(displaySync)
    }

    public static func dismantleNSView(_ nsView: VeyraMetalView, coordinator: ()) {
        nsView.stopRendering()
    }
}

public final class VeyraMetalView: NSView {
    private let engine: MetalEnhancementEngine?
    private let metalLayer = CAMetalLayer()
    private let renderQueue = DispatchQueue(label: "com.veyra.render", qos: .userInteractive)
    private let scheduleLock = NSLock()
    private var renderScheduled = false
    private var pendingReason: RenderReason = .displayLink

    private var displayLink: CADisplayLink?
    private var linkThread: Thread?
    private var headroomTimer: Timer?

    init(engine: MetalEnhancementEngine?) {
        self.engine = engine
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        engine?.onFrameReady = { [weak self] in
            self?.scheduleRender(.frameArrival)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func makeBackingLayer() -> CALayer {
        metalLayer.device = engine?.device ?? MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.framebufferOnly = true
        // VEYRA_MAX_DRAWABLES=2 overrides the default of 3 (diagnostics / A-B latency testing).
        let override = Int(ProcessInfo.processInfo.environment["VEYRA_MAX_DRAWABLES"] ?? "") ?? 0
        metalLayer.maximumDrawableCount = (2...3).contains(override) ? override : MetalEnhancementEngine.maximumDrawableCount
        metalLayer.displaySyncEnabled = true
        metalLayer.presentsWithTransaction = false
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.isOpaque = true
        metalLayer.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        metalLayer.needsDisplayOnBoundsChange = false
        return metalLayer
    }

    public override var isOpaque: Bool { true }
    public override var wantsUpdateLayer: Bool { true }
    public override func updateLayer() {}

    func setDisplaySync(_ enabled: Bool) {
        if metalLayer.displaySyncEnabled != enabled {
            metalLayer.displaySyncEnabled = enabled
        }
    }

    // MARK: - Geometry

    public override func layout() {
        super.layout()
        updateDrawableSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let w = max(1, Int((bounds.width * scale).rounded()))
        let h = max(1, Int((bounds.height * scale).rounded()))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.contentsScale = scale
        if Int(metalLayer.drawableSize.width) != w || Int(metalLayer.drawableSize.height) != h {
            metalLayer.drawableSize = CGSize(width: w, height: h)
        }
        CATransaction.commit()
        engine?.setDrawableSize(width: w, height: h)
        scheduleRender(.displayLink)
    }

    // MARK: - Lifecycle

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startRendering()
            updateDrawableSize()
        } else {
            stopRendering()
        }
    }

    private func startRendering() {
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink = link
        // Run the display link on its own high-priority thread so main-thread work never delays ticks.
        let thread = Thread {
            link.add(to: .current, forMode: .default)
            while !Thread.current.isCancelled {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.5))
            }
        }
        thread.name = "com.veyra.displaylink"
        thread.qualityOfService = .userInteractive
        thread.start()
        linkThread = thread

        sampleHeadroom()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.sampleHeadroom() }
        RunLoop.main.add(timer, forMode: .common)
        headroomTimer = timer
    }

    func stopRendering() {
        displayLink?.invalidate()
        displayLink = nil
        linkThread?.cancel()
        linkThread = nil
        headroomTimer?.invalidate()
        headroomTimer = nil
    }

    private func sampleHeadroom() {
        guard let screen = window?.screen else { return }
        engine?.setDisplayHeadroom(Double(screen.maximumExtendedDynamicRangeColorComponentValue))
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        let interval = link.targetTimestamp - link.timestamp
        engine?.setDisplayRefreshInterval(interval)
        scheduleRender(.displayLink)
    }

    // MARK: - Render scheduling (coalesced onto one serial render queue)

    private func scheduleRender(_ reason: RenderReason) {
        scheduleLock.lock()
        if reason != .displayLink { pendingReason = reason }
        if renderScheduled {
            scheduleLock.unlock()
            return
        }
        renderScheduled = true
        scheduleLock.unlock()

        renderQueue.async { [weak self] in
            guard let self = self else { return }
            self.scheduleLock.lock()
            self.renderScheduled = false
            let r = self.pendingReason
            self.pendingReason = .displayLink
            self.scheduleLock.unlock()
            autoreleasepool {
                self.engine?.renderTick(layer: self.metalLayer, targetTime: CACurrentMediaTime(), reason: r)
            }
        }
    }
}

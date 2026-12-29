# Veyra for macOS 27.x (Apple Silicon · Metal 4 · MetalFX · VideoToolbox ML · OBS Studio 33)

Native macOS port of [Likely7/Veyra-NRVideo](https://github.com/Likely7/Veyra-NRVideo) built specifically for **Apple Silicon** (tested on **MacBook Air M5, 24 GB RAM, macOS 27.2.1** with **UGREEN 25854** capture card, **Xbox Series S**, and **OBS Studio 33.0.3**).

## What's Included

### 1. Native `Veyra.app` (`dist/Veyra.app`)
Full real-time GPU enhancement & low-latency capture player using **Metal / MetalFX / VideoToolbox ML**:

- **Direct Low-Latency Capture Card (`AVCaptureSession` NV12 `420v`)**: Auto-detects UVC capture cards (like `UGREEN 25854`) + CoreAudio low-latency game audio monitoring.
- **Xbox Series S 60→30 Cadence Deduplication**: Ports Veyra's `SceneCadenceAnalyzer` with a CPU luma-signature SAD + histogram analysis (no GPU stall on the capture thread) to strip duplicate frames when a 30fps console game (such as GTA 6 on Xbox Series S) arrives over 60Hz HDMI.
- **Apple ML Frame Generation (30→60fps)**: Uses macOS 26/27 `VTLowLatencyFrameInterpolation` directly on native `420v` NV12 capture buffers (**~10.8 ms** measured on Apple M5 at 1920×1080) with scene-cut guarding and **HUD Protection** masks (GTA 6 bottom-left minimap & top-right wanted stars/ammo stay crisp).
- **Apple MetalFX Spatial Super Resolution**: Real-time `MTLFXSpatialScaler` (1080p → 2560×1440 native Liquid Retina 16:9 in **~1.7 ms** on Apple M5, or 4K 2160p).
- **Authentic Veyra Metal Compute Shaders**:
  - `VideoDenoise` (Bilateral Mean luma & chroma denoise)
  - `ColorGrade` (Exposure, Contrast, Saturation, Vibrance, Temperature, Tint, Shadows, Highlights, **3D `.cube` LUT** tetrahedral interpolation, and **Auto-HDR Retina EDR** highlight expansion)
  - `ColorDetail` (Texture, Clarity, Dark-Channel Dehaze)
  - `FXAA 3.11` (Presets 3 / 4 / 5 — Medium / High / Ultra)
  - `RCAS` Contrast-Adaptive Sharpening
- **Cinema & Professional Modes**, interactive **Before/After Split-Screen**, **Presets** (`Pure Upscaler · Ultra-Low Latency` (default), `GTA 6 · Enhanced`, `GTA 6 · 60fps ML Frame Gen`, `Cinema HDR`, `Original`), live GPU telemetry HUD, local video file playback, and PNG screenshots (`~/Pictures/Veyra/`).

### 2. Native OBS Studio 33.x Plugin (`veyra-filter.plugin`)
Installed automatically to `~/Library/Application Support/obs-studio/plugins/veyra-filter.plugin`.
Adds **Veyra Enhancement** directly inside OBS Studio's Video Filters for your capture card source:
- Bilateral Video Denoise
- 3D `.cube` LUT + strength
- Exposure, Contrast, Saturation, Vibrance, Temperature, Shadows, Highlights
- FXAA Anti-Aliasing
- Contrast-Adaptive Sharpen (RCAS)
- Split-Screen Before / After comparison

## Build & Install

Requires **full Xcode** (not just Command Line Tools — SwiftUI macros require Xcode) and **Swift 6.2+**:

```bash
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -runFirstLaunch
cd ~/Projects/Veyra-macOS
chmod +x macos/build-all.sh macos/package-dmg.sh macos/obs-plugin/build-obs-plugin.sh
./macos/build-all.sh
```

Launch with Apple's native Metal Performance HUD (also compatible with GPTK / Metal 4 diagnostics) or optional per-frame CSV tracing:

```bash
MTL_HUD_ENABLED=1 open ~/Projects/Veyra-macOS/dist/Veyra.app
VEYRA_FRAME_LOG=/tmp/veyra-trace.csv open ~/Projects/Veyra-macOS/dist/Veyra.app
```

## Recommended Setup for GTA 6 on Xbox Series S + MacBook Air M5

- **Lowest latency, MetalFX 1440p (default)**:
  1. Close or deactivate the capture source in OBS Studio (macOS UVC capture cards can only be streamed by one app at a time).
  2. Open `dist/Veyra.app` → select **UGREEN 25854**. Veyra locks the card at `1920×1080 420v @ 60.00 fps` (the session is kept
     locked through `startRunning()`; otherwise macOS falls back to the card's 20 fps default). The negotiated rate is shown in
     *Source → Negotiated*.
  3. The default **Pure Upscaler · Ultra-Low Latency** preset runs NV12 → one convert pass → MetalFX Spatial 1440p → present
     (~1 ms GPU + present on M5) and shows each frame as soon as it arrives. HUD shows `LAT→GLASS` / `CAP→GLASS`.
  4. Optional: **GTA 6 · 60fps ML Frame Gen** (30→60 with strict A → M(A,B) → B pacing, adds ~1 frame of latency).
  4. To record or stream in OBS Studio at the same time, add a **macOS Screen Capture → Window Capture** of `Veyra` in OBS!
- **Playing directly inside OBS Studio**:
  1. Restart OBS Studio 33.x.
  2. Right-click `Xbox Capture Card` → **Filters** → **+** → **Veyra Enhancement**.

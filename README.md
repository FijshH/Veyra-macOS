> [!NOTE]
> **Original Project Attribution:** **Veyra for macOS** is an independent, native Apple Silicon / Metal port of [**Likely7/Veyra-NRVideo**](https://github.com/Likely7/Veyra-NRVideo) (originally built for Windows 11 & DirectX 12 by [Likely7](https://github.com/Likely7)). Released under **GPL-3.0** in full compliance with upstream ([LICENSE](LICENSE), [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).

<div align="center">

<img src="assets/veyra-wordmark-sun.gif" alt="Veyra for macOS — Real-Time MetalFX Video Upscaler & Capture Card Viewer" width="440">

# Veyra for macOS

### Native Apple Silicon Real-Time MetalFX Upscaler, ML Frame Generation & Ultra-Low-Latency Capture Card Viewer for macOS

**MetalFX 1440p / 4K · Apple VideoToolbox ML 30→60fps Frame Gen · 16:10 MacBook Retina Fill · Xbox / PS5 / Switch HDMI Capture · OBS Studio 33+ Plugin**

[![macOS](https://img.shields.io/badge/macOS-15%20%E2%80%93%2027.x-black?style=for-the-badge&logo=apple)](https://developer.apple.com/macos/)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-M1%20%E2%80%93%20M6-0A84FF?style=for-the-badge&logo=apple)](https://developer.apple.com/metal/)
[![MetalFX](https://img.shields.io/badge/MetalFX-Metal%204%20Ready-FF9F0A?style=for-the-badge)](https://developer.apple.com/documentation/metalfx)
[![OBS Studio](https://img.shields.io/badge/OBS%20Studio-33.x%20Plugin-302E31?style=for-the-badge&logo=obsstudio)](macos/obs-plugin)
[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-green?style=for-the-badge)](LICENSE)

</div>

---

## Why Veyra for macOS?

Play **Xbox Series S / Series X, PlayStation 5, Nintendo Switch**, or local video directly on your **MacBook Air / MacBook Pro / Mac Studio** using any USB HDMI capture card (UGREEN, Elgato, AVerMedia, Genki, generic UVC) — with **sharper-than-OBS MetalFX upscaling**, **lower software latency than OBS Studio's OpenGL preview**, native **16:10 Retina fullscreen modes**, and optional **hardware Apple ML 30→60fps Frame Generation**.

- **Built natively for Apple Silicon** (Swift + SwiftUI + Metal + MetalFX + VideoToolbox + CoreAudio) — zero Electron, zero Rosetta, zero OpenGL translation overhead.
- **Measured on MacBook Air M5 (24 GB, macOS 27.2.1):**
  - **Pure MetalFX Spatial 1080p → 1440p Retina:** **~0.81 ms** GPU compute (**2 passes**), **~1.0 ms** present, **4.3–4.7 ms** stable arrival-to-glass latency, **0 dropped frames** at 60 fps.
  - **Pure MetalFX Spatial 1080p → 4K:** **~1.58 ms** GPU compute.
  - **Apple VideoToolbox Low-Latency ML Frame Gen (1080p 30→60fps):** **~9.8 ms** per midframe directly on native `420v` NV12 capture buffers.

---

## Key Features

### 1. Native `Veyra.app` — Ultra-Low-Latency Capture & GPU Enhancement
| Feature | Details |
| --- | --- |
| **Pure Upscaler Fast Path (Default)** | Zero-copy `IOSurface` NV12 (`420v`) → single convert pass → **`MTLFXSpatialScaler`** (1440p Retina or 4K, perceptual mode **32.91 dB** PSNR) → direct present. Every disabled filter costs **0 GPU passes**. |
| **Event-Driven Presentation** | Renders immediately on `AVCaptureVideoDataOutput` frame arrival (no fixed-timer polling delay) on a dedicated render thread, holding the UVC hardware config lock so capture cards lock cleanly at **1080p60** instead of falling back to 20/30 fps. |
| **16:10 MacBook Retina Screen Fill (`⌘⇧A`)** | Direct 1600p MetalFX upscaling with **5 modes**: **Fit (16:9 Native 2560×1440)**, **Panoramic 16:10** (1:1 undistorted center + smooth cubic edge warp, 0% HUD crop), **Smart 16:10** (50/50 hybrid), **Fill Crop (16:10)**, and **Stretch (16:10)**. |
| **Apple ML Frame Generation (Opt-in)** | macOS 26/27 **`VTLowLatencyFrameInterpolation`** (30→60fps) paired with Veyra's **60→30 cadence deduplication**, strict chronological `A → M → B` pacing, **automatic ML latency gate** (bypasses FG+dedup or switches to even **Hold 30fps** pacing if ML latency exceeds one refresh period), scene-cut guarding, and **4-corner HUD Protection**. |
| **Upstream v2.2.7 Parity Refinements** | **Persisted capture device & format** across launches and USB reconnects, **Lanczos-2 AA downscaling**, **true scanout FPS / 1% Low** telemetry (`CAMetalDrawable.presentedTime`), `59.94@60` beat-crossing tolerance, non-blocking **async PNG screenshots**, auto-reconnect on capture disconnect, and live **FG / SR** controls in the Cinema floating bar. |
| **Authentic Veyra Metal Shaders** | Ported from [Likely7/Veyra-NRVideo](https://github.com/Likely7/Veyra-NRVideo): **VideoDenoise** (Bilateral Mean), **ColorGrade** (Exposure, Contrast, Saturation, Vibrance, Temperature, Tint, Shadows, Highlights), **3D `.cube` LUT** (tetrahedral interpolation up to 64³), **Auto-HDR Retina EDR**, **Texture / Clarity / Dark-Channel Dehaze**, **FXAA 3.11** (Medium/High/Ultra), and **RCAS** Adaptive Sharpen. |
| **Low-Latency Capture Audio** | Direct CoreAudio monitoring (`AVCaptureAudioPreviewOutput`) for USB HDMI capture card audio with volume & mute controls. |
| **Clean Fullscreen / Cinema Mode** | Interactive Before/After split-screen (`⌘B`), live telemetry HUD (`⌘T`), auto-hiding Cinema floating bar (`⌘⇧C`, `⌘⇧H`), PNG screenshots (`⌘⇧S` → `~/Pictures/Veyra/`), local video file playback (`⌘O`), and built-in 30fps test pattern. |

### 2. Native OBS Studio 33+ Plugin (`veyra-filter.plugin`)
Prefer playing, recording, or streaming directly inside **OBS Studio on macOS**? The build script also compiles, signs, and installs a native Apple Silicon **`veyra-filter.plugin`** into `~/Library/Application Support/obs-studio/plugins/veyra-filter.plugin`:
- **Veyra Enhancement** filter for any OBS Video Capture Device, Screen Capture, or Media Source.
- Includes **Bilateral Video Denoise**, **3D `.cube` LUT** (+ strength), **Exposure / Contrast / Saturation / Vibrance / Temperature / Shadows / Highlights**, **FXAA**, **RCAS Adaptive Sharpen**, and **Split-Screen Before/After** compare.

---

## Apple M5 Benchmarks (Measured Locally)

Tested on **MacBook Air M5 (10-core GPU, 24 GB RAM, macOS 27.2.1)** with a **UGREEN 25854** (`1920×1080 420v @ 60.00 fps`) capture card:

| Configuration | Output | Compute Passes | GPU Compute | Present |
| --- | --- | :---: | :---: | :---: |
| **Pure Upscaler · MetalFX Spatial (Default)** | `2560×1440` | 2 | **0.81 ms** | **1.03 ms** |
| **Pure Upscaler · MetalFX Spatial 4K** | `3840×2160` | 2 | **1.58 ms** | **2.01 ms** |
| Native 1080p Passthrough | `1920×1080` | 1 | **0.11 ms** | **0.55 ms** |
| Full Veyra Enhancement Chain (Denoise + Grade + Detail + FXAA + MetalFX + RCAS) | `2560×1440` | 5 | **2.27 ms** | **2.43 ms** |
| Apple VT ML Frame Gen Midframe (Opt-in) | `1920×1080` | — | **9.80 ms** | — |

| MetalFX Colour Mode (1080p → 1440p vs Analytic Truth) | PSNR | Mean Brightness Shift |
| --- | :---: | :---: |
| **MetalFX Perceptual (Pure Upscaler Default)** | **32.91 dB** | `-0.0012` |
| MetalFX Linear | 32.60 dB | `-0.0021` |
| Bilinear Baseline | 32.07 dB | `-0.0004` |

### Community-Verified Apple Silicon Results
- **MacBook Pro 14" M3 Pro (18 GB, macOS 27.2.1, PS5, GTA 6 — [#1](https://github.com/FijshH/Veyra-macOS/issues/1)):** 18/18 tests passed; 1080p→1440p **0.894 ms**, 1080p→4K **1.773 ms**, VT ML interpolation **11.81 ms** (~18 ms total reported gameplay latency, smooth **60 fps**).
- **Mac mini M6 (16 GB, macOS 27.2.1, UGREEN USB 3, PS5 — [#3](https://github.com/FijshH/Veyra-macOS/issues/3)):** VT ML interpolation measured **18.28 ms median** (> 16.7 ms at 60 Hz). Veyra's automatic latency gate now detects this after warm-up and switches cleanly to **60 fps passthrough** (or optional even **Hold 30 fps**) with clear HUD status instead of juddering.

---

## Quick Start (Download or Build)

### Pre-Built Release (Recommended)
Download the latest `Veyra-*-macOS-arm64.dmg` from [GitHub Releases](https://github.com/FijshH/Veyra-macOS/releases), verify against `SHA256SUMS.txt`, and drag **Veyra.app** to `/Applications`.

### Requirements (Building from Source)
- **Apple Silicon Mac** (M1 / M2 / M3 / M4 / M5 / M6)
- **macOS 15+** (macOS 26 / 27 recommended for **Metal 4 FX** & **VideoToolbox ML Frame Generation**)
- **Full Xcode** (required for SwiftUI macros — Command Line Tools alone fail with `SwiftUIMacros.StateMacro could not be found`) with **Swift 6.2+**
- *(Optional)* **OBS Studio 33.x** in `/Applications/OBS.app` to also build & install `veyra-filter.plugin`

If you only had Command Line Tools installed or an older Swift toolchain ([#1](https://github.com/FijshH/Veyra-macOS/issues/1)):
```bash
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -runFirstLaunch
swift --version   # should report Swift 6.2 or later
```

### Build Everything
```bash
git clone https://github.com/FijshH/Veyra-macOS.git
cd Veyra-macOS
chmod +x macos/build-all.sh macos/package-dmg.sh macos/obs-plugin/build-obs-plugin.sh
./macos/build-all.sh
```

This checks your Xcode/Swift toolchain, runs all **Swift/Metal GPU tests** and **14 `.cube` parser C tests**, builds **`dist/Veyra.app`** (with the native Veyra `AppIcon.icns`), and builds + installs **`veyra-filter.plugin`** into OBS Studio if installed.

To package a distributable `.dmg` with `SHA256SUMS.txt`:
```bash
./macos/package-dmg.sh
```

### Install & Launch
```bash
cp -R dist/Veyra.app /Applications/Veyra.app
open /Applications/Veyra.app

# Optional: launch with Apple's native Metal Performance HUD
MTL_HUD_ENABLED=1 open /Applications/Veyra.app

# Optional: record per-frame CSV cadence & ML latency trace (off by default)
VEYRA_FRAME_LOG=/tmp/veyra-trace.csv open /Applications/Veyra.app
```

> **Tip for Capture Card Users:** macOS UVC capture cards can only stream to one app at a time. Close or deactivate the capture card source in OBS when playing directly in `Veyra.app` (or add a **macOS Screen Capture → Window Capture** of `Veyra` in OBS if you want to record/stream your MetalFX-upscaled feed).

---

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌃⌘F` or `Fn + F` | Toggle native macOS Fullscreen |
| `⌘⇧C` | Toggle **Cinema Mode** (hides top bar & inspector; restores all controls) |
| `⌘⇧A` | Cycle **16:9 / 16:10 Screen Fill** (`Fit` → `Panoramic 16:10` → `Smart 16:10` → `Fill Crop` → `Stretch`) |
| `⌘M` | Toggle Master Enhancement / Original Bypass |
| `⌘B` | Toggle Interactive Split-Screen Before / After |
| `⌘G` | Toggle Apple ML Frame Generation (30→60fps) |
| `⌘⇧H` | Permanently Hide / Show Cinema Floating Bar |
| `⌘T` | Hide / Show Telemetry HUD |
| `⌘⇧S` | Save Enhanced PNG Screenshot (`~/Pictures/Veyra/`) |
| `⌘O` / `⌘L` | Open Local Video File / Load 3D `.cube` LUT |
| `⌘P` | Pause / Resume Preview |

---

## Project Layout

```text
Veyra-macOS/
├── assets/                   # Official Veyra app icon & wordmark (from Likely7/Veyra-NRVideo)
├── linux/obs/cube-parser.h   # Shared .cube 3D LUT parser
├── tests/obs-filter/         # 14-case .cube parser C regression suite
└── macos/
    ├── build-all.sh          # One-command test, app bundle, AppIcon.icns & OBS plugin builder
    ├── VeyraMac/             # Native SwiftUI + Metal + MetalFX + VideoToolbox ML app
    │   ├── Sources/VeyraMac/
    │   │   ├── Capture/      # Low-latency UVC capture card & CoreAudio monitor
    │   │   ├── Engine/       # MetalEnhancementEngine, FramePacer, VideoToolboxML, CubeLUT
    │   │   ├── Shaders/      # VeyraShaders.metal (Denoise, ColorGrade, Detail, FXAA, RCAS, Pano 16:10)
    │   │   └── UI/           # SwiftUI Professional & Cinema modes, CAMetalLayer viewport
    │   └── Tests/            # 18 unit, cadence, pacer & real Apple Silicon Metal GPU tests
    └── obs-plugin/           # Native arm64 OBS Studio 33+ filter plugin (veyra-filter.plugin)
```

---

## Upstream Alignment

`Veyra-macOS` tracks architecture and algorithm improvements from [**Likely7/Veyra-NRVideo**](https://github.com/Likely7/Veyra-NRVideo) (currently aligned with **v2.2.7** where applicable to Apple Silicon / Metal):
- **Fixed-refresh pacing & beat-crossing tolerance** (v2.2.4 / v2.2.5) + **automatic ML latency gate & Hold 30fps fallback** (#3)
- **True scanout FPS, 1% Low, and P99 interval telemetry** from `CAMetalDrawable.presentedTime` (v2.2.4)
- **Lanczos-2 AA downscaling** in the presentation shader when output exceeds window size (v2.2.2)
- **Persisted capture device & format + disconnect/reconnect recovery** (#2, v2.2.2 / v2.2.6 / v2.2.7)
- **Non-blocking async PNG screenshot encoding & saving** (v2.2.2)
- **Live FG / SR controls in the Cinema floating bar** (v2.2.7)

---

## Credits & License

- **Upstream Windows project:** [**Likely7/Veyra-NRVideo**](https://github.com/Likely7/Veyra-NRVideo) — original architecture, HLSL shader algorithms, `.cube` parser, cadence analyzer design, and Veyra brand assets.
- **License:** [GNU General Public License v3.0 (GPL-3.0)](LICENSE). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for upstream shader and library attributions.

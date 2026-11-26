// SPDX-License-Identifier: GPL-3.0-only
// Capture ingest helpers:
//  * PixelBufferCopier copies each incoming capture/file buffer into Veyra's own IOSurface pool.
//    AVCaptureVideoDataOutput / AVPlayerItemVideoOutput recycle a small pool; holding their buffers
//    across the pacing queue + GPU + VideoToolbox makes AVFoundation drop frames or recycle a surface
//    the GPU is still sampling. The copy (~3 MB NV12, ~0.2 ms) decouples both lifetimes.
//  * LumaSignature is a 128x72 luma thumbnail computed on the CPU while the buffer is locked for the
//    copy. Cadence dedup / scene-cut analysis compares signatures, so the capture thread never waits
//    on the GPU (the old path called waitUntilCompleted() behind the render queue).

import Foundation
import CoreVideo

public struct LumaSignature: Sendable {
    public static let gridW = 128
    public static let gridH = 72
    public let samples: [UInt8]
    public let histogram: [Double]

    public init(samples: [UInt8]) {
        self.samples = samples
        var bins = [Double](repeating: 0, count: 16)
        for s in samples { bins[Int(s) >> 4] += 1 }
        let n = Double(max(samples.count, 1))
        self.histogram = bins.map { $0 / n }
    }

    /// Mean absolute luma difference in 0..1 (same scale as the old GPU frameDiff kernel).
    public func sad(against other: LumaSignature) -> Double {
        guard samples.count == other.samples.count, !samples.isEmpty else { return 1.0 }
        var acc = 0
        samples.withUnsafeBufferPointer { a in
            other.samples.withUnsafeBufferPointer { b in
                for i in 0..<a.count {
                    acc += abs(Int(a[i]) - Int(b[i]))
                }
            }
        }
        return Double(acc) / Double(samples.count) / 255.0
    }

    /// Samples a luma plane (8-bit) on a grid inside the central 90% of the frame,
    /// averaging a 2x2 block per sample point to suppress capture noise.
    public static func compute(base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> LumaSignature {
        var out = [UInt8](repeating: 0, count: gridW * gridH)
        guard width >= 4, height >= 4 else { return LumaSignature(samples: out) }
        let p = base.assumingMemoryBound(to: UInt8.self)
        for gy in 0..<gridH {
            let v = 0.05 + (Double(gy) + 0.5) / Double(gridH) * 0.90
            let y = min(max(Int(v * Double(height)), 0), height - 2)
            let row0 = p + y * bytesPerRow
            let row1 = row0 + bytesPerRow
            for gx in 0..<gridW {
                let u = 0.05 + (Double(gx) + 0.5) / Double(gridW) * 0.90
                let x = min(max(Int(u * Double(width)), 0), width - 2)
                let s = Int(row0[x]) + Int(row0[x + 1]) + Int(row1[x]) + Int(row1[x + 1])
                out[gy * gridW + gx] = UInt8((s + 2) >> 2)
            }
        }
        return LumaSignature(samples: out)
    }
}

public final class PixelBufferCopier {
    public static let minimumPoolBuffers = 12
    public static let maximumPoolBuffers = 24

    private var pool: CVPixelBufferPool?
    private var poolKey: (Int, Int, OSType) = (0, 0, 0)

    public init() {}

    /// Copies `src` into a pooled IOSurface-backed buffer and computes its luma signature.
    /// Returns nil if the pool is exhausted (frame is dropped rather than overwriting an in-use surface).
    public func copy(_ src: CVPixelBuffer, wantSignature: Bool) -> (CVPixelBuffer, LumaSignature?)? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let fmt = CVPixelBufferGetPixelFormatType(src)
        guard let pool = ensurePool(width: w, height: h, format: fmt) else { return nil }

        var dstOpt: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: Self.maximumPoolBuffers] as CFDictionary
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, aux, &dstOpt)
        guard status == kCVReturnSuccess, let dst = dstOpt else { return nil }

        guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        var signature: LumaSignature?
        if CVPixelBufferIsPlanar(src) {
            let planes = CVPixelBufferGetPlaneCount(src)
            guard planes == CVPixelBufferGetPlaneCount(dst) else { return nil }
            for plane in 0..<planes {
                guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                      let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { return nil }
                let rows = CVPixelBufferGetHeightOfPlane(src, plane)
                let sBpr = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
                let dBpr = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
                Self.copyRows(src: s, srcBpr: sBpr, dst: d, dstBpr: dBpr, rows: rows)
                if plane == 0 && wantSignature {
                    signature = LumaSignature.compute(
                        base: UnsafeRawPointer(s),
                        width: CVPixelBufferGetWidthOfPlane(src, 0),
                        height: rows,
                        bytesPerRow: sBpr
                    )
                }
            }
        } else {
            guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else { return nil }
            Self.copyRows(
                src: s, srcBpr: CVPixelBufferGetBytesPerRow(src),
                dst: d, dstBpr: CVPixelBufferGetBytesPerRow(dst),
                rows: h
            )
        }
        CVBufferPropagateAttachments(src, dst)
        return (dst, signature)
    }

    private static func copyRows(src: UnsafeMutableRawPointer, srcBpr: Int, dst: UnsafeMutableRawPointer, dstBpr: Int, rows: Int) {
        if srcBpr == dstBpr {
            memcpy(dst, src, srcBpr * rows)
        } else {
            let n = min(srcBpr, dstBpr)
            for r in 0..<rows {
                memcpy(dst + r * dstBpr, src + r * srcBpr, n)
            }
        }
    }

    private func ensurePool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool? {
        if let p = pool, poolKey == (width, height, format) { return p }
        let attrs: [String: Any] = [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: Self.minimumPoolBuffers
        ]
        var newPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, attrs as CFDictionary, &newPool) == kCVReturnSuccess else {
            return nil
        }
        pool = newPool
        poolKey = (width, height, format)
        return newPool
    }
}

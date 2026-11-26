// SPDX-License-Identifier: GPL-3.0-only
// Swift port of Veyra's cube-parser.h with strict validation + Metal 3D texture upload.

import Foundation
import Metal
import simd

public struct CubeLUT: Equatable {
    public static let maxLutSize = 64

    public let size: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
    /// RGBA float32 triplets (count = size^3 * 4), red varies fastest per Adobe .cube spec.
    public let rgbaFloats: [Float]

    public enum ParseError: Error, LocalizedError {
        case cannotOpenFile
        case invalidHeader
        case invalidSize
        case invalidDomain
        case invalidEntryCount
        case nonFiniteValue

        public var errorDescription: String? {
            switch self {
            case .cannotOpenFile: return "Unable to open .cube LUT file"
            case .invalidHeader: return "Malformed .cube header or unsupported 1D LUT"
            case .invalidSize: return "LUT_3D_SIZE must be between 2 and 64"
            case .invalidDomain: return "Invalid DOMAIN_MIN / DOMAIN_MAX values"
            case .invalidEntryCount: return "LUT RGB entry count does not match LUT_3D_SIZE^3"
            case .nonFiniteValue: return "LUT contains NaN or Inf values"
            }
        }
    }

    public static func parse(fileAt path: String) throws -> CubeLUT {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw ParseError.cannotOpenFile
        }
        return try parse(contents: content)
    }

    public static func parse(contents: String) throws -> CubeLUT {
        var size: Int = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var entries: [Float] = []

        for rawLine in contents.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let noComment = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let line = noComment.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("TITLE") {
                if line.count == 5 || line.dropFirst(5).first?.isWhitespace == true {
                    continue
                }
                throw ParseError.invalidHeader
            }
            if line.hasPrefix("LUT_1D_SIZE") {
                throw ParseError.invalidHeader
            }
            if line.hasPrefix("LUT_3D_SIZE") {
                if size != 0 { throw ParseError.invalidSize }
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                guard parts.count == 2, let parsed = Int(parts[1]),
                      parsed >= 2, parsed <= maxLutSize else {
                    throw ParseError.invalidSize
                }
                size = parsed
                entries.reserveCapacity(size * size * size * 4)
                continue
            }
            if line.hasPrefix("DOMAIN_MIN") || line.hasPrefix("DOMAIN_MAX") {
                let isMin = line.hasPrefix("DOMAIN_MIN")
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                guard parts.count == 4,
                      let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite else {
                    throw ParseError.invalidDomain
                }
                if isMin { domainMin = SIMD3<Float>(r, g, b) }
                else { domainMax = SIMD3<Float>(r, g, b) }
                continue
            }

            guard size >= 2 else { throw ParseError.invalidHeader }
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard parts.count == 3,
                  let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else {
                throw ParseError.invalidEntryCount
            }
            guard r.isFinite, g.isFinite, b.isFinite else {
                throw ParseError.nonFiniteValue
            }
            entries.append(min(max(r, 0), 1))
            entries.append(min(max(g, 0), 1))
            entries.append(min(max(b, 0), 1))
            entries.append(1.0)
        }

        guard size >= 2, entries.count == size * size * size * 4 else {
            throw ParseError.invalidEntryCount
        }
        guard domainMin.x < domainMax.x, domainMin.y < domainMax.y, domainMin.z < domainMax.z else {
            throw ParseError.invalidDomain
        }

        return CubeLUT(size: size, domainMin: domainMin, domainMax: domainMax, rgbaFloats: entries)
    }

    public func makeMetalTexture(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba32Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }

        let bytesPerRow = size * 4 * MemoryLayout<Float>.stride
        let bytesPerImage = bytesPerRow * size
        rgbaFloats.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return tex
    }
}

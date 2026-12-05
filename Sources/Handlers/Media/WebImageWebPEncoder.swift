//
//  WebImageWebPEncoder.swift
//  WebBridgeKit
//
//  WebP encoding through libwebp. iOS can decode WebP but ImageIO cannot
//  write it (`CGImageDestinationCopyTypeIdentifiers()` has no WebP entry),
//  so the encoder is linked in explicitly. On UI screenshots lossless WebP
//  is both smaller than PNG (about a quarter) and smaller than lossy WebP,
//  because flat colour regions compress extremely well.
//
//  Memory contract: one RGBA buffer exists at a time. The buffer is drawn
//  into, handed to libwebp, copied into the returned `Data` and released
//  before the function returns; the decoded image is not retained.
//

import CoreGraphics
import Foundation
#if canImport(libwebp)
import libwebp
#endif

public enum WebPEncoding {
    /// Lossless (quality 1.0) or lossy (anything below) encoding settings.
    public struct Options: Equatable {
        public let quality: Double
        /// Effort 0–6. 6 is slowest and smallest; screenshots are small
        /// enough that the extra time is not noticeable.
        public let effort: Int

        public init(quality: Double, effort: Int = 6) {
            self.quality = quality
            self.effort = effort
        }

        public static let lossless = Options(quality: 1.0)
    }

    public enum Failure: Error, Equatable {
        case unavailable
        case invalidImage
        case encodeFailed
    }

    /// Whether this build links a WebP encoder. `false` when the host did not
    /// adopt the `Capture` subspec, so callers can fall back or refuse.
    public static var isAvailable: Bool {
        #if canImport(libwebp)
        return true
        #else
        return false
        #endif
    }

    /// Encodes a CGImage as WebP. The image is converted to 8-bit RGBA once;
    /// nothing larger than `width * height * 4` bytes is held.
    public static func encode(_ image: CGImage, options: Options = .lossless) throws -> Data {
        #if canImport(libwebp)
        guard image.width > 0, image.height > 0 else { throw Failure.invalidImage }
        guard options.effort >= 0, options.effort <= 6 else { throw Failure.encodeFailed }

        let width = image.width
        let height = image.height
        let bytesPerRow = width * 4
        let capacity = bytesPerRow * height
        // A 40 MP screenshot would be 160 MB of RGBA; refuse before allocating.
        guard capacity <= 256 * 1024 * 1024 else { throw Failure.invalidImage }

        let rgba = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { rgba.deallocate() }
        guard let context = CGContext(
            data: rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { throw Failure.invalidImage }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let pictureBytes = rgba.assumingMemoryBound(to: UInt8.self)
        // `WebPConfig()` is zeroed in Swift; libwebp requires every field in
        // range (segments >= 1, pass >= 1, ...), so start from a preset that
        // fills the defaults and only then switch to lossless.
        var config = WebPConfig()
        let lossless = options.quality >= 1.0
        guard WebPConfigPreset(&config, WEBP_PRESET_PICTURE, Float(options.quality)) != 0 else {
            throw Failure.encodeFailed
        }
        if lossless {
            guard WebPConfigLosslessPreset(&config, Int32(options.effort)) != 0 else { throw Failure.encodeFailed }
            // Keep every pixel; screenshots carry thin 1px lines and small text.
            config.exact = 1
        } else {
            // Lossy: the preset already picked a method; effort only caps it.
            config.method = Int32(min(options.effort, 4))
        }

        var picture = WebPPicture()
        guard WebPPictureInit(&picture) != 0 else { throw Failure.encodeFailed }
        picture.width = Int32(width)
        picture.height = Int32(height)
        picture.use_argb = 1
        guard WebPPictureImportRGBA(&picture, pictureBytes, Int32(bytesPerRow)) != 0 else {
            WebPPictureFree(&picture)
            throw Failure.encodeFailed
        }
        defer { WebPPictureFree(&picture) }

        var writer = WebPMemoryWriter()
        WebPMemoryWriterInit(&writer)
        picture.writer = WebPMemoryWrite
        // The writer must stay valid for the whole encode, so pass its
        // address inside the same scope that calls WebPEncode.
        let encoded: Bool = withUnsafeMutablePointer(to: &writer) { writerPointer -> Bool in
            picture.custom_ptr = UnsafeMutableRawPointer(writerPointer)
            return WebPEncode(&config, &picture) != 0
        }
        guard encoded else {
            WebPMemoryWriterClear(&writer)
            throw Failure.encodeFailed
        }
        defer { WebPMemoryWriterClear(&writer) }
        guard let output = writer.mem, writer.size > 0 else { throw Failure.encodeFailed }
        return Data(bytes: output, count: writer.size)
        #else
        throw Failure.unavailable
        #endif
    }
}

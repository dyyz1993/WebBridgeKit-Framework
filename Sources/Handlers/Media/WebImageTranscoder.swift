//
//  WebImageTranscoder.swift
//  WebBridgeKit
//
//  On-device image downsampling and encoding for picked photos.
//

import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Error taxonomy shared by the media pick handlers. `code` is what the page
/// sees; `name` is the stable identifier it should branch on.
public enum WebMediaPickError: Error, Equatable {
    case invalidParams([String])
    case permissionDenied(String)
    case sourceUnavailable
    case decodeFailed
    case encodeUnsupported(String)
    case tooMany(Int)
    case cancelled
    case io(String)
    case storeFull
    case timeout

    public var code: Int {
        switch self {
        case .invalidParams: return 400
        case .permissionDenied: return 403
        case .sourceUnavailable: return 404
        case .decodeFailed: return 415
        case .encodeUnsupported: return 422
        case .tooMany: return 429
        case .cancelled: return 499
        case .io: return 500
        case .storeFull: return 503
        case .timeout: return 504
        }
    }

    public var name: String {
        switch self {
        case .invalidParams: return "INVALID_PARAMS"
        case .permissionDenied: return "PERMISSION_DENIED"
        case .sourceUnavailable: return "SOURCE_UNAVAILABLE"
        case .decodeFailed: return "DECODE_FAILED"
        case .encodeUnsupported: return "ENCODE_UNSUPPORTED"
        case .tooMany: return "TOO_MANY"
        case .cancelled: return "CANCELLED"
        case .io: return "IO_ERROR"
        case .storeFull: return "BLOB_STORE_FULL"
        case .timeout: return "TIMEOUT"
        }
    }

    public var message: String {
        switch self {
        case .invalidParams(let fields): return "参数无效: \(fields.joined(separator: ", "))"
        case .permissionDenied(let capability): return "未获得「\(capability)」授权"
        case .sourceUnavailable: return "当前设备不支持该来源"
        case .decodeFailed: return "图片解码失败"
        case .encodeUnsupported(let format): return "当前系统不支持输出 \(format)"
        case .tooMany(let limit): return "单次最多选择 \(limit) 张"
        case .cancelled: return "已取消"
        case .io(let underlying): return "文件读写失败: \(underlying)"
        case .storeFull: return "临时空间不足，请稍后重试"
        case .timeout: return "下载原图超时，请检查网络后重试"
        }
    }

    /// The rejection handed back to JavaScript.
    public var response: [String: Any] {
        var payload: [String: Any] = [
            "success": false, "error": name, "code": code, "message": message
        ]
        if case .invalidParams(let fields) = self { payload["fields"] = fields }
        if case .encodeUnsupported(let format) = self { payload["format"] = format }
        if case .tooMany(let limit) = self { payload["limit"] = limit }
        return payload
    }
}

public enum WebImageFormat: String, CaseIterable {
    case jpeg, png, heic, webp

    var utType: UTType? {
        switch self {
        case .jpeg: return UTType.jpeg
        case .png: return UTType.png
        case .heic: return UTType.heic
        case .webp: return UTType.webP
        }
    }

    public var fileExtension: String { rawValue == "jpeg" ? "jpg" : rawValue }
    public var mimeType: String { "image/\(rawValue)" }
}

public struct WebImageTranscodeOptions: Equatable {
    public static let maxDimensionChoices: Set<Int> = [0, 1280, 1920, 2560]

    public let quality: Double
    /// Longest side in pixels; 0 keeps the original resolution.
    public let maxDimension: Int
    public let format: WebImageFormat
    public let stripLocation: Bool
    public let keepExif: Bool

    public init(quality: Double, maxDimension: Int, format: WebImageFormat,
                stripLocation: Bool, keepExif: Bool) {
        self.quality = quality
        self.maxDimension = maxDimension
        self.format = format
        self.stripLocation = stripLocation
        self.keepExif = keepExif
    }

    public static let `default` = WebImageTranscodeOptions(
        quality: 0.8, maxDimension: 1920, format: .jpeg, stripLocation: true, keepExif: false
    )

    /// Accepts JSON-shaped parameters; numbers may arrive as Int or Double.
    static func parse(_ params: [String: Any]) -> Result<WebImageTranscodeOptions, WebMediaPickError> {
        var problems: [String] = []
        let quality = (params["quality"] as? NSNumber)?.doubleValue ?? 0.8
        if !(0...1).contains(quality) { problems.append("quality") }
        let maxDimension = (params["maxDimension"] as? NSNumber)?.intValue ?? 1920
        if maxDimension < 0 || (maxDimension != 0 && !(256...4096).contains(maxDimension)) {
            problems.append("maxDimension")
        }
        var format = WebImageFormat.jpeg
        if let raw = params["format"] as? String {
            guard let parsed = WebImageFormat(rawValue: raw.lowercased()) else {
                problems.append("format")
                return .failure(.invalidParams(problems))
            }
            format = parsed
        } else if params["format"] != nil {
            problems.append("format")
        }
        guard problems.isEmpty else { return .failure(.invalidParams(problems)) }
        return .success(WebImageTranscodeOptions(
            quality: quality,
            maxDimension: maxDimension,
            format: format,
            stripLocation: (params["stripLocation"] as? NSNumber)?.boolValue ?? true,
            keepExif: (params["keepExif"] as? NSNumber)?.boolValue ?? false
        ))
    }
}

public struct WebImageOutput {
    public let data: Data
    public let width: Int
    public let height: Int
    public let bytesOriginal: Int
    public let format: WebImageFormat
}

public enum WebImageTranscoder {
    /// Formats this device can actually encode, probed through ImageIO.
    public static func supportedFormats() -> [String] {
        WebImageFormat.allCases.filter { isEncodingSupported($0) }.map(\.rawValue)
    }

    public static func isEncodingSupported(_ format: WebImageFormat) -> Bool {
        // ImageIO cannot write WebP on iOS; the encoder linked with the
        // `Capture` subspec can.
        if format == .webp { return WebPEncoding.isAvailable }
        guard let identifier = format.utType?.identifier else { return false }
        let writers = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return writers.contains(identifier)
    }

    /// Downsamples with ImageIO so a 48 MP HEIC never decodes to full size.
    public static func transcode(fileURL: URL, options: WebImageTranscodeOptions) throws -> WebImageOutput {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw WebMediaPickError.decodeFailed
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let bytesOriginal = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let originalWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let originalHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let longest = max(originalWidth, originalHeight)
        let limit = options.maxDimension == 0 ? max(longest, 1) : options.maxDimension
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw WebMediaPickError.decodeFailed
        }
        let data = try encode(image, options: options, sourceProperties: properties)
        return WebImageOutput(
            data: data, width: image.width, height: image.height,
            bytesOriginal: bytesOriginal, format: options.format
        )
    }

    /// Camera path: the UIImage is already decoded, so scale with a renderer.
    public static func transcode(image: UIImage, options: WebImageTranscodeOptions) throws -> WebImageOutput {
        guard let cgImage = image.cgImage else { throw WebMediaPickError.decodeFailed }
        let longest = max(cgImage.width, cgImage.height)
        let limit = options.maxDimension == 0 ? longest : options.maxDimension
        let scale = min(1, Double(limit) / Double(max(longest, 1)))
        let size = CGSize(
            width: max(1, Int(Double(cgImage.width) * scale)),
            height: max(1, Int(Double(cgImage.height) * scale))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = options.format != .png
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let scaled = rendered.cgImage else { throw WebMediaPickError.decodeFailed }
        let data = try encode(scaled, options: options, sourceProperties: nil)
        return WebImageOutput(
            data: data, width: scaled.width, height: scaled.height,
            bytesOriginal: 0, format: options.format
        )
    }

    private static func encode(
        _ image: CGImage, options: WebImageTranscodeOptions, sourceProperties: [CFString: Any]?
    ) throws -> Data {
        guard let identifier = options.format.utType?.identifier else {
            throw WebMediaPickError.encodeUnsupported(options.format.rawValue)
        }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData, identifier as CFString, 1, nil
        ) else {
            throw WebMediaPickError.encodeUnsupported(options.format.rawValue)
        }
        var properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: options.quality,
            kCGImagePropertyOrientation: 1
        ]
        if options.keepExif, let sourceProperties {
            var exif = sourceProperties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            exif.removeValue(forKey: kCGImagePropertyOrientation)
            properties[kCGImagePropertyExifDictionary] = exif
        }
        // Pixels are already rotated into place and location is never carried
        // over: GPS lives in its own dictionary, IPTC can embed it too.
        if !options.stripLocation, let sourceProperties,
           let gps = sourceProperties[kCGImagePropertyGPSDictionary] {
            properties[kCGImagePropertyGPSDictionary] = gps
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw WebMediaPickError.encodeUnsupported(options.format.rawValue)
        }
        return mutableData as Data
    }
}

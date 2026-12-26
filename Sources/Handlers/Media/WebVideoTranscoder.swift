//
//  WebVideoTranscoder.swift
//  WebBridgeKit
//

import AVFoundation
import Foundation

public enum WebVideoPickError: Error, Equatable {
    case invalidParams([String])
    case permissionDenied(String)
    case sourceUnavailable
    case decodeFailed
    case encodeUnsupported(String)
    case cancelled
    case io(String)
    case storeFull
    case timeout
    case exportFailed(String)

    public var code: Int {
        switch self {
        case .invalidParams: return 400
        case .permissionDenied: return 403
        case .sourceUnavailable: return 404
        case .decodeFailed: return 415
        case .encodeUnsupported: return 422
        case .cancelled: return 499
        case .io, .exportFailed: return 500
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
        case .cancelled: return "CANCELLED"
        case .io: return "IO_ERROR"
        case .storeFull: return "BLOB_STORE_FULL"
        case .timeout: return "TIMEOUT"
        case .exportFailed: return "EXPORT_FAILED"
        }
    }

    public var message: String {
        switch self {
        case .invalidParams(let fields): return "参数无效: \(fields.joined(separator: ", "))"
        case .permissionDenied(let capability): return "未获得「\(capability)」授权"
        case .sourceUnavailable: return "当前设备不支持该来源"
        case .decodeFailed: return "视频解码失败"
        case .encodeUnsupported(let format): return "当前系统不支持输出 \(format)"
        case .cancelled: return "已取消"
        case .io(let underlying): return "文件读写失败: \(underlying)"
        case .storeFull: return "临时空间不足，请稍后重试"
        case .timeout: return "导出超时，请重试"
        case .exportFailed(let underlying): return "视频导出失败: \(underlying)"
        }
    }

    public var response: [String: Any] {
        var payload: [String: Any] = [
            "success": false,
            "error": name,
            "code": code,
            "message": message
        ]
        if case .invalidParams(let fields) = self { payload["fields"] = fields }
        if case .encodeUnsupported(let format) = self { payload["format"] = format }
        return payload
    }
}

public enum WebVideoFormat: String, CaseIterable {
    case mp4

    public var fileExtension: String { rawValue }
    public var mimeType: String { "video/\(rawValue)" }
}

public struct WebVideoTranscodeOptions: Equatable {
    public enum Preset: String, CaseIterable {
        case highest
        case p1080
        case p720

        // Earlier bridge metadata advertised the resolution first. Keep
        // those pages working without changing the Swift enum's raw values.
        static func parameter(_ value: String) -> Preset? {
            switch value.lowercased() {
            case "1080p": return .p1080
            case "720p": return .p720
            default: return Preset(rawValue: value.lowercased())
            }
        }

        var avPresetName: String {
            switch self {
            case .highest: return AVAssetExportPresetHighestQuality
            case .p1080: return AVAssetExportPreset1920x1080
            case .p720: return AVAssetExportPreset1280x720
            }
        }
    }

    public let preset: Preset
    public let maxFPS: Int?
    public let trimStart: Double?
    public let trimDuration: Double?
    public let format: WebVideoFormat

    public init(
        preset: Preset,
        maxFPS: Int?,
        trimStart: Double?,
        trimDuration: Double?,
        format: WebVideoFormat = .mp4
    ) {
        self.preset = preset
        self.maxFPS = maxFPS
        self.trimStart = trimStart
        self.trimDuration = trimDuration
        self.format = format
    }

    public static let `default` = WebVideoTranscodeOptions(
        preset: .highest,
        maxFPS: nil,
        trimStart: nil,
        trimDuration: nil
    )

    static func parse(_ params: [String: Any]) -> Result<WebVideoTranscodeOptions, WebVideoPickError> {
        var problems: [String] = []

        var preset = Preset.highest
        if let raw = params["preset"] as? String {
            guard let parsed = Preset.parameter(raw) else {
                problems.append("preset")
                return .failure(.invalidParams(problems))
            }
            preset = parsed
        } else if params["preset"] != nil {
            problems.append("preset")
        }

        let maxFPS = (params["maxFPS"] as? NSNumber)?.intValue
        if let maxFPS, !(1...120).contains(maxFPS) { problems.append("maxFPS") }

        let trimStart = (params["trimStart"] as? NSNumber)?.doubleValue
        if let trimStart, trimStart < 0 { problems.append("trimStart") }

        let trimDuration = (params["trimDuration"] as? NSNumber)?.doubleValue
        if let trimDuration, trimDuration <= 0 { problems.append("trimDuration") }

        var format = WebVideoFormat.mp4
        if let raw = params["format"] as? String {
            guard let parsed = WebVideoFormat(rawValue: raw.lowercased()) else {
                problems.append("format")
                return .failure(.invalidParams(problems))
            }
            format = parsed
        } else if params["format"] != nil {
            problems.append("format")
        }

        guard problems.isEmpty else { return .failure(.invalidParams(problems)) }
        return .success(WebVideoTranscodeOptions(
            preset: preset,
            maxFPS: maxFPS,
            trimStart: trimStart,
            trimDuration: trimDuration,
            format: format
        ))
    }
}

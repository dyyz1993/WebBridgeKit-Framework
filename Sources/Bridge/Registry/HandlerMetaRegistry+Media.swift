//
//  HandlerMetaRegistry+Media.swift
//  WebBridgeKit
//
//  Metadata for media picking handlers, kept apart so the main registry stays
//  within the architecture-lint line budget.
//

import Foundation

extension HandlerMetaRegistry {
    /// Registered from `registerAll`; `registry` is the shared registry.
    public static let registerMedia: () -> Void = {
        let registry = HandlerRegistry.shared

        registry.register(HandlerMeta(
            action: "pickImage",
            category: .media,
            displayName: "选图/拍照并压缩",
            description: "原生相册/相机选图后在端侧降采样并重新编码，结果以短期 wbk-blob:// URL 返回（不要 base64）；"
                + "能力检测用 getCapabilities().actions.pickImage，不要判断 UA；拿到 url 后 fetch → Blob → FormData 上传，file:// 离线包同样可用",
            requiredPermissions: ["photoLibrary"],
            parameters: [
                ParamDef(name: "source", type: .string, required: false, defaultValue: "library",
                         description: "来源", options: ["library", "camera"]),
                ParamDef(name: "maxCount", type: .int, required: false, defaultValue: "1",
                         description: "相册最多选择张数，1–9（相机固定 1）"),
                ParamDef(name: "quality", type: .double, required: false, defaultValue: "0.8",
                         description: "有损压缩质量 0–1（PNG 忽略）"),
                ParamDef(name: "maxDimension", type: .int, required: false, defaultValue: "1920",
                         description: "最长边像素上限；0 = 原始分辨率"),
                ParamDef(name: "format", type: .string, required: false, defaultValue: "jpeg",
                         description: "输出格式（取决于设备编码能力）", options: ["jpeg", "png", "heic", "webp"]),
                ParamDef(name: "stripLocation", type: .bool, required: false, defaultValue: "true",
                         description: "是否移除 GPS 位置信息"),
                ParamDef(name: "keepExif", type: .bool, required: false, defaultValue: "false",
                         description: "是否保留 EXIF（方向已烘焙进像素）"),
                ParamDef(name: "action", type: .string, required: false,
                         description: "传 cancel 时取消任务（免手势、免授权）", options: ["cancel"]),
                ParamDef(name: "taskId", type: .string, required: false,
                         description: "配合 action=cancel 使用")
            ],
            returns: [
                ReturnDef(name: "taskId", type: .string, description: "任务 ID，用于取消"),
                ReturnDef(name: "files", type: .array,
                          description: "{id, url(wbk-blob://), name, mime, size, width, height, bytesOriginal, expiresAt(ms)}"),
                ReturnDef(name: "cancelled", type: .bool, description: "用户取消时为 true，files 为空")
            ],
            requiresHardware: true
        ))

        registry.register(HandlerMeta(
            action: "pickVideo",
            category: .media,
            displayName: "选视频并压缩",
            description: "原生相册选视频后端侧导出压缩，结果以短期 wbk-blob:// URL 返回（不要 base64）；"
                + "能力检测用 getCapabilities().actions.pickVideo，不要判断 UA；拿到 url 后 fetch → Blob → FormData 上传，file:// 离线包同样可用",
            requiredPermissions: ["photoLibrary"],
            parameters: [
                ParamDef(name: "source", type: .string, required: false, defaultValue: "library",
                         description: "来源", options: ["library"]),
                ParamDef(name: "preset", type: .string, required: false, defaultValue: "highest",
                         description: "导出预设", options: WebVideoTranscodeOptions.Preset.allCases.map(\.rawValue)),
                ParamDef(name: "maxFPS", type: .int, required: false,
                         description: "帧率上限，1–120"),
                ParamDef(name: "trimStart", type: .double, required: false,
                         description: "裁剪起点（秒）"),
                ParamDef(name: "trimDuration", type: .double, required: false,
                         description: "裁剪时长（秒）"),
                ParamDef(name: "format", type: .string, required: false, defaultValue: "mp4",
                         description: "输出格式", options: ["mp4"]),
                ParamDef(name: "action", type: .string, required: false,
                         description: "传 cancel 时取消任务（免手势、免授权）", options: ["cancel"]),
                ParamDef(name: "taskId", type: .string, required: false,
                         description: "配合 action=cancel 使用")
            ],
            returns: [
                ReturnDef(name: "taskId", type: .string, description: "任务 ID，用于取消"),
                ReturnDef(name: "files", type: .array,
                          description: "{id, url(wbk-blob://), name, mime, size, duration, width, height, fps, bytesOriginal, expiresAt(ms)}"),
                ReturnDef(name: "cancelled", type: .bool, description: "用户取消时为 true，files 为空")
            ],
            requiresHardware: true
        ))

    }
}

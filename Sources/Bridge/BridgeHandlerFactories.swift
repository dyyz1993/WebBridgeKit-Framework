import Foundation

enum BridgeHandlerFactories {
    /// Register factories without creating any native handlers.
    static func make() -> [String: () -> WebNativeAPI] {
        var handlerFactories: [String: () -> WebNativeAPI] = [:]
        // 基础功能
        handlerFactories["share"] = { WebShareHandler() }
        handlerFactories["addToHomeScreen"] = { WebAddToHomeScreenHandler() }
        handlerFactories["getLocation"] = { WebLocationHandler() }
        handlerFactories["requestPermission"] = { WebPermissionHandler() }

        // 系统信息
        handlerFactories["getSystemInfo"] = { WebSystemInfoHandler() }
        handlerFactories["getNetworkInfo"] = { WebNetworkHandler() }

        // 交互反馈
        handlerFactories["haptic"] = { WebHapticHandler() }
        handlerFactories["vibrate"] = { WebVibrateHandler() }
        handlerFactories["fullscreen"] = { WebFullscreenHandler() }

        // 剪贴板
        handlerFactories["clipboard"] = { WebClipboardHandler() }

        // 扫码
        handlerFactories["scan"] = { WebScanHandler() }

        // 相机
        handlerFactories["camera"] = { WebCameraHandler() }

        // 拍照/选图 + 端侧压缩，结果以 wbk-blob:// 临时 URL 回传
        handlerFactories["pickImage"] = { WebMediaPickerHandler() }
        // 选视频 + 端侧导出压缩，结果以 wbk-blob:// 临时 URL 回传
        handlerFactories["pickVideo"] = { WebVideoPickerHandler() }
        // 截取当前网页（WebKit 进程内渲染），可选宿主标注，结果以 wbk-blob:// 回传
        handlerFactories["captureScreenshot"] = { WebCaptureHandler() }

        // 视频流
        handlerFactories["videoStream"] = { WebVideoHandler() }

        // 语音识别
        handlerFactories["speech"] = { WebSpeechHandler() }

        // 实时音频音量监控
        handlerFactories["audioLevel"] = { WebAudioLevelHandler() }

        // 通讯录
        handlerFactories["contacts"] = { WebContactsHandler() }

        // 屏幕控制
        handlerFactories["screen"] = { WebScreenHandler() }

        // 布局控制
        handlerFactories["layout"] = { WebLayoutHandler() }

        // 投屏控制
        handlerFactories["mirroring"] = { WebMirroringHandler() }

        // 传感器控制
        handlerFactories["sensors"] = { WebSensorsHandler() }

        // 媒体与文件
        handlerFactories["media"] = { WebMediaHandler() }

        // 系统增强
        handlerFactories["systemExtra"] = { WebSystemExtraHandler() }

        // 语音合成
        handlerFactories["tts"] = { WebSpeechSynthesisHandler() }

        // 蓝牙控制
        handlerFactories["bluetooth"] = { WebBluetoothHandler() }

        // 本地附近设备会话（Multipeer Connectivity）
        handlerFactories["localPeer"] = { WebLocalPeerHandler() }

        // 文件选择
        handlerFactories["file"] = { WebFileHandler() }

        // 相册选择 (iOS 14+)
        if #available(iOS 14, *) {
            handlerFactories["photo"] = { WebPhotoHandler() }
        }

        // 权限状态查询
        handlerFactories["getPermissionStatus"] = { WebPermissionStatusHandler() }

        // 打开系统设置
        handlerFactories["openSettings"] = { WebOpenSettingsHandler() }

        // 打开本地页面
        handlerFactories["openPage"] = { WebOpenPageHandler() }

        // 关闭当前页面
        handlerFactories["closePage"] = { WebClosePageHandler() }

        // 获取导航历史
        handlerFactories["getHistory"] = { WebGetHistoryHandler() }

        // 获取透传参数
        handlerFactories["getPayload"] = { WebPayloadHandler() }

        // 后退
        handlerFactories["goBack"] = { WebGoBackHandler() }

        // 设置弹窗参数
        handlerFactories["setModal"] = { WebSetModalHandler() }

        // 手势监控
        handlerFactories["gesture"] = { WebGestureHandler() }

        // 缓存调试
        handlerFactories["cacheDebug"] = { WebCacheDebugHandler() }

        // 页面缓存管理
        handlerFactories["page"] = { WebPageCacheHandler() }

        // 本地通知（非 APNs）
        handlerFactories["showNotification"] = { WebShowNotificationHandler() }

        StructuredLogger.shared.debug("[BRIDGE] [JS Bridge] 已注册 \(handlerFactories.count) 个 Handler 工厂（懒加载模式）", category: .handler)
        StructuredLogger.shared.debug("   工厂列表: \(Array(handlerFactories.keys).sorted())", category: .handler)
        return handlerFactories
    }
}

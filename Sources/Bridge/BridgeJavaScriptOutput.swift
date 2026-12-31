import Foundation
import WebKit

/// Resolve the current view at delivery time, on the main queue.
struct BridgeJavaScriptOutput {
    let currentWebView: () -> WKWebView?

    // MARK: - Send Result to JS

    func sendResultToJS(_ result: Any, callbackId: String?) {
        var resultDict: [String: Any] = [:]

        // 处理不同的结果类型
        if let response = result as? WebBridgeResponse {
            // 如果是统一响应模型，转换为字典
            resultDict = response.toDictionary()
        } else if let dict = result as? [String: Any] {
            // 如果已经是字典，直接使用
            resultDict = dict
        } else {
            // 否则包装成 data 字段
            resultDict = ["data": result]
        }

        // 设置 callbackId（关键！）
        if let callbackId = callbackId {
            resultDict["callbackId"] = callbackId
            resultDict["messageId"] = callbackId
        }

        let script: String
        if let jsonString = try? JSONSerialization.data(withJSONObject: resultDict, options: []),
           let jsonStr = String(data: jsonString, encoding: .utf8) {
            // 记录发送到 JS 的数据
            WebBridgeLogger.shared.log(.info, "[JS Bridge] Sending to JS: \(jsonStr.prefix(200))")
            script = "window.BarkBridge.receiveResult(\(jsonStr));"
        } else {
            // 如果 JSON 序列化失败，使用简单的字符串
            script = "window.BarkBridge.receiveResult({'success': false, 'error': 'JSON serialization failed'});"
        }

        DispatchQueue.main.async { [currentWebView] in
            guard let webView = currentWebView() else {
                WebBridgeLogger.shared.error("[JS Bridge] Failed to send result: webView is nil")
                return
            }
            webView.evaluateJavaScript(script, completionHandler: { _, error in
                if let error = error {
                    WebBridgeLogger.shared.error("JavaScript execution failed: \(error.localizedDescription)")
                }
            })
        }
    }

    // MARK: - Send Event to JS

    /**
     * 向 JS 发送主动推送事件（自动记录日志）
     * @param event 事件名称
     * @param data 事件携带的数据
     */
    func sendEventToJS(event: String, data: Any) {
        // 自动记录事件日志
        WebBridgeLogger.shared.logEvent(event: event, data: data, module: "JSBridge")

        let script: String
        let resultDict: [String: Any] = ["event": event, "data": data]

        if let jsonString = try? JSONSerialization.data(withJSONObject: resultDict, options: []),
           let jsonString = String(data: jsonString, encoding: .utf8) {
            script = "window.BarkBridge.receiveEvent('\(event)', \(jsonString).data);"
        } else {
            // 如果 JSON 序列化失败，直接传递原始值（如果是简单类型）
            if let strData = data as? String {
                script = "window.BarkBridge.receiveEvent('\(event)', '\(strData)');"
            } else {
                script = "window.BarkBridge.receiveEvent('\(event)', \(data));"
            }
        }

        DispatchQueue.main.async { [currentWebView] in
            currentWebView()?.evaluateJavaScript(script, completionHandler: { _, error in
                if let error = error {
                    WebBridgeLogger.shared.error("Event delivery failed: \(error.localizedDescription)")
                }
            })
        }
    }
}

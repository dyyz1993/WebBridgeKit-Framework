//
//  WebHapticHandler.swift
//  WebBridgeKit
//
//  Created by Claude on 2025-01-13.
//  Copyright © 2025年 WebBridgeKit. All rights reserved.
//

import Foundation
import UIKit
import WebKit

// Framework imports

/// 一次具体的系统触感。Handler 把网页给的样式名解析成它再交给执行器，
/// 这样「实际执行的是哪一下」可以被断言，而不只是回执里回显的字符串。
enum HapticFeedback: Equatable {
    case impact(UIImpactFeedbackGenerator.FeedbackStyle)
    case notification(UINotificationFeedbackGenerator.FeedbackType)
    case selectionChanged
}

/// 触感执行器（依赖注入，可测试）
protocol HapticFeedbackPerforming: AnyObject {
    func perform(_ feedback: HapticFeedback)
}

/// 默认执行器：直接触发系统触感
final class SystemHapticFeedbackPerformer: HapticFeedbackPerforming {

    func perform(_ feedback: HapticFeedback) {
        switch feedback {
        case .impact(let style):
            UIImpactFeedbackGenerator(style: style).impactOccurred()
        case .notification(let type):
            UINotificationFeedbackGenerator().notificationOccurred(type)
        case .selectionChanged:
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }
}

/// 震动反馈处理器
/// 提供多种触感反馈样式（轻微、中等、沉重、成功、警告、错误等）
public class WebHapticHandler: BaseWebNativeHandler {

    /// 未给出 style 时的默认样式；无法识别的样式也按它执行
    static let defaultStyle = "medium"

    private let performer: HapticFeedbackPerforming

    /// - Parameter performer: 触感执行器；默认触发系统触感
    init(performer: HapticFeedbackPerforming = SystemHapticFeedbackPerformer()) {
        self.performer = performer
        super.init()
    }

    /**
     * 处理震动反馈请求
     * - Parameters:
     *   - body: 经桥调用时（callNative('haptic', { style })）style 在 `params` 里；
     *            直接调用 handler 的既有调用方把它放在顶层，两种形态都认
     *   - completion: 结果回调
     */
    public override func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
        let params = body["params"] as? [String: Any] ?? body
        let style = params["style"] as? String ?? Self.defaultStyle
        let feedback = Self.feedback(for: style)

        runOnMainThread {
            self.performer.perform(feedback)
            self.resolve(["style": style], completion: completion)
        }
    }

    /**
     * 把样式名映射成具体的系统触感；未知样式回落到默认的中等强度
     * - Parameter style: 反馈样式字符串
     */
    static func feedback(for style: String) -> HapticFeedback {
        switch style {
        case "light":
            return .impact(.light)
        case "medium":
            return .impact(.medium)
        case "heavy":
            return .impact(.heavy)
        case "success":
            return .notification(.success)
        case "warning":
            return .notification(.warning)
        case "error":
            return .notification(.error)
        case "selection":
            return .selectionChanged
        default:
            return .impact(.medium)
        }
    }
}

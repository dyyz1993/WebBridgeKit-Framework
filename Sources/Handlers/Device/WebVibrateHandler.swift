//
//  WebVibrateHandler.swift
//  WebBridgeKit
//
//  Created by Claude on 2025-01-13.
//  Copyright © 2025年 WebBridgeKit. All rights reserved.
//

import Foundation
import AudioToolbox
import UIKit
import WebKit

// Framework imports

/// 振动脉冲的执行器（依赖注入，可测试）：隔离 AudioToolbox 与主队列计时，
/// 这样「实际振了几下、隔多久」可以被断言，而不只是回执里的 duration。
protocol VibrationPerforming: AnyObject {
    /// 立即振动一次
    func vibrate()
    /// 在给定的延时后再振动一次
    func vibrate(afterMilliseconds milliseconds: Int)
}

/// 默认执行器：系统振动，延时脉冲排到主队列
final class SystemVibrationPerformer: VibrationPerforming {

    func vibrate() {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    }

    func vibrate(afterMilliseconds milliseconds: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) {
            self.vibrate()
        }
    }
}

/// 震动处理器（简单震动）
public class WebVibrateHandler: BaseWebNativeHandler {

    /// 未给出或无法识别 duration 时的默认时长（毫秒）
    static let defaultDuration = 1000

    /// 单次请求的上限（毫秒）。每多振动一下都是一个延时任务，
    /// 不封顶时一个超大的 duration 就能把主队列排满。
    static let maximumDuration = 10_000

    /// 重复脉冲的间隔（毫秒）
    static let pulseInterval = 1000

    private let performer: VibrationPerforming

    /// - Parameter performer: 振动执行器；默认走系统振动
    init(performer: VibrationPerforming = SystemVibrationPerformer()) {
        self.performer = performer
        super.init()
    }

    /// 处理震动请求
    /// - Parameters:
    ///   - body: 经桥调用时（callNative('vibrate', { duration })）duration 在 `params` 里；
    ///           直接调用 handler 的既有调用方把它放在顶层，两种形态都认（毫秒）
    ///   - completion: 结果回调
    public override func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
        let params = body["params"] as? [String: Any] ?? body
        let duration = Self.duration(from: params["duration"]) ?? Self.defaultDuration

        // 震动指定的毫秒数
        runOnMainThread {
            self.performer.vibrate()
            // 时长每多一个整秒，按 1 秒间隔再补一下
            let interval = WebVibrateHandler.pulseInterval
            let pulses = duration > interval ? duration / interval : 1
            for pulse in 1..<pulses {
                self.performer.vibrate(afterMilliseconds: pulse * interval)
            }
            self.resolve(["duration": duration], completion: completion)
        }
    }

    /// 把 duration 读成整数毫秒，超过上限的按上限算。
    /// 经桥传来的是 NSNumber（带小数时按 Double 存），直接调用 handler 的既有调用方可能给 Int；
    /// 字符串、布尔、负数、小数都算非法，返回 nil 交给调用处回落默认值。
    static func duration(from value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let milliseconds = number.doubleValue
        guard milliseconds >= 0, milliseconds.rounded() == milliseconds else {
            return nil
        }
        if milliseconds >= Double(maximumDuration) {
            return maximumDuration
        }
        return Int(milliseconds)
    }
}

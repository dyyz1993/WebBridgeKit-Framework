//
//  WBKUserGestureRecognizer.swift
//  WebBridgeKit
//

import UIKit

final class WBKUserGestureRecognizer: UIGestureRecognizer {
    private let lock = NSLock()
    private(set) var lastTouchAt: Date?

    func consumeRecentUserGesture() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let lastTouchAt, Date().timeIntervalSince(lastTouchAt) <= 1.5 else { return false }
        self.lastTouchAt = nil
        return true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        lock.lock()
        lastTouchAt = Date()
        lock.unlock()
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

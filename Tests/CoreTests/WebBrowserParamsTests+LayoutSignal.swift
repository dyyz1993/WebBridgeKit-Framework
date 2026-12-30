import Foundation
import WebKit

extension WebBrowserParamsTests {
    @MainActor
    final class LayoutSignal: NSObject, WKScriptMessageHandler {
        private(set) var started = false
        private(set) var fixtureReady = false

        private var changes: AsyncStream<Void>.Continuation?

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let stage = message.body as? String else { return }
            if stage == "start" && !started {
                started = true
            } else if stage == "fixture" && started && !fixtureReady {
                fixtureReady = true
            } else {
                return
            }
            changes?.yield(())
        }

        /// Inspect the state first so a synchronous load cannot lose its notification.
        /// Any pending WebKit view can wake the same waiter. The timer only bounds the wait.
        static func firstReady(
            _ signals: [LayoutSignal],
            matching isReady: (LayoutSignal) -> Bool,
            until deadline: TimeInterval
        ) async throws -> Int? {
            try Task.checkCancellation()
            let (events, changes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            for signal in signals { signal.changes = changes }
            let timeout = DispatchWorkItem { changes.finish() }
            defer {
                timeout.cancel()
                for signal in signals { signal.changes = nil }
                changes.finish()
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: timeout)
            var iterator = events.makeAsyncIterator()
            while ProcessInfo.processInfo.systemUptime < deadline {
                try Task.checkCancellation()
                if let index = signals.firstIndex(where: isReady) { return index }
                guard await iterator.next() != nil else { break }
            }
            try Task.checkCancellation()
            return nil
        }
    }
}

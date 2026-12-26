import Foundation

/// One bounded, lock-protected command history per bridge instance.
final class BridgeCommandHistory {
    /// 命令执行历史记录（最多保留 100 条）
    private var commandHistory: [CommandTraceEntry] = []
    private let historyLock = NSLock()
    private let maxHistorySize = 100

    /// 添加命令到历史记录
    /// - Parameter trace: 命令跟踪条目
    func append(_ trace: CommandTraceEntry) {
        historyLock.lock()
        defer { historyLock.unlock() }

        commandHistory.append(trace)

        // 限制历史记录大小（FIFO）
        if commandHistory.count > maxHistorySize {
            commandHistory.removeFirst()
        }

        NSLog("[NOTE] [JS Bridge] Added command to history: \(trace.action) (total: \(commandHistory.count))")
    }

    /// 更新命令状态
    /// - Parameters:
    ///   - action: 命令名称
    ///   - status: 新状态
    ///   - result: 成功结果（可选）
    ///   - error: 错误信息（可选）
    func update(action: String, status: CommandTraceEntry.Status, result: Any? = nil, error: String? = nil) {
        historyLock.lock()
        defer { historyLock.unlock() }

        // 查找并更新最新的同名命令
        if let index = commandHistory.lastIndex(where: { $0.action == action }) {
            var entry = commandHistory[index]
            entry.status = status
            entry.result = result
            entry.error = error
            entry.completedAt = status == .received ? nil : Date()
            commandHistory[index] = entry

            let logMessage: String
            switch status {
            case .succeeded:
                logMessage = "[OK] Command succeeded: \(action)"
            case .failed:
                logMessage = "[FAIL] Command failed: \(action) - \(error ?? "Unknown error")"
            case .executing:
                logMessage = "⏳ Command executing: \(action)"
            case .received:
                logMessage = "[RECV] Command received: \(action)"
            }

            NSLog(logMessage)
        }
    }

    /// 获取最近的命令历史记录
    /// - Parameter limit: 最大返回数量（默认 20）
    /// - Returns: 命令跟踪条目数组
    func recent(limit: Int) -> [CommandTraceEntry] {
        historyLock.lock()
        defer { historyLock.unlock() }

        let count = min(limit, commandHistory.count)
        return Array(commandHistory.suffix(count))
    }

    /// 清空命令历史记录
    func clear() {
        historyLock.lock()
        defer { historyLock.unlock() }

        commandHistory.removeAll()
        NSLog("[DEL] [JS Bridge] Cleared command history")
    }

    /// 按操作名称筛选命令历史
    /// - Parameter action: 操作名称
    /// - Returns: 匹配的命令历史记录
    func entries(for action: String) -> [CommandTraceEntry] {
        historyLock.lock()
        defer { historyLock.unlock() }

        return commandHistory.filter { $0.action == action }
    }
}

// MARK: - Command Trace Entry

/// 命令跟踪条目（用于调试和历史记录）
public struct CommandTraceEntry {
    /// 操作名称
    public let action: String

    /// 输入参数
    public let input: [String: Any]

    /// 时间戳
    public let timestamp: Date

    /// 回调 ID
    public let callbackId: String?

    /// 状态
    public var status: Status

    /// 执行结果
    public var result: Any?

    /// 错误信息
    public var error: String?

    /// 完成时间
    public var completedAt: Date?

    /// 命令执行状态
    public enum Status {
        case received      // 已接收
        case executing    // 执行中
        case succeeded    // 成功
        case failed       // 失败
    }

    /// 创建跟踪条目
    public init(action: String, input: [String: Any], timestamp: Date, callbackId: String?, status: Status) {
        self.action = action
        self.input = input
        self.timestamp = timestamp
        self.callbackId = callbackId
        self.status = status
        self.result = nil
        self.error = nil
        self.completedAt = nil
    }
}

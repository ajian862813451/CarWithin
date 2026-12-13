import Foundation

/// ZEEHO_KEY — 极核 AE6：App 被系统杀掉后，冷启动时自动恢复投屏。
///
/// 背景：骑车时 App 在后台，iOS 内存紧张会直接杀掉进程（静音保活也拦不住）。
/// 被杀后用户回来发现投屏没了，要手动重新点启动。本调度器记录「上次是正常停止还是意外中断」，
/// 冷启动发现是意外中断时，自动重新启动投屏。
///
/// 为什么要落盘：`UserDefaults` 是批量异步写盘，进程被 jetsam 杀掉时最后几秒的写入可能丢失；
/// 这里同时写入 Documents 下的一个小文件（原子写），冷启动优先读文件，读不到再退回 UserDefaults。
/// 同时记录时间戳，只有「最近仍在投屏」才恢复，隔夜冷启动不会莫名其妙自己开起来。
///
/// 作用域：只记录状态，是否恢复由调用方（VC）判断——只有极核 AE6 + 本机 CarPlay 模式才动作。
/// 其它车型、其它连接模式不会自动启动。
/// 合并说明：独立新增文件，作者可直接整体加入工程；接线点见 ReceiverViewController.swift 的 `ZEEHO_KEY` 注释。
enum ZeehoColdStartResume {
    private static let key = "zeehoKey.wasStreaming"
    private static let stampKey = "zeehoKey.streamingAt"
    private static let fileName = "zeeho-streaming.json"
    private static let defaults = UserDefaults.standard
    /// 超过这个时长就不再自动恢复：说明不是刚被系统杀掉，而是用户早就没在投屏了。
    static let maximumAge: TimeInterval = 30 * 60

    struct State {
        var expectedStreaming: Bool
        var age: TimeInterval
        var source: String
    }

    /// 投屏正在运行时调用：标记「预期仍在投屏」，并刷新时间戳。
    static func markStreaming() {
        let now = Date().timeIntervalSince1970
        defaults.set(true, forKey: key)
        defaults.set(now, forKey: stampKey)
        writeFile(streaming: true, at: now)
    }

    /// 用户主动停止时调用：清除标记，冷启动不会自动恢复。
    static func markStopped() {
        defaults.set(false, forKey: key)
        defaults.set(0.0, forKey: stampKey)
        writeFile(streaming: false, at: 0)
    }

    /// 冷启动时读取状态。文件优先（被杀也一定落盘），其次 UserDefaults。
    static func state() -> State {
        if let file = readFile() {
            return State(expectedStreaming: file.streaming,
                         age: file.streaming ? max(0, Date().timeIntervalSince1970 - file.at) : 0,
                         source: "文件")
        }
        let streaming = defaults.bool(forKey: key)
        let at = defaults.double(forKey: stampKey)
        let age = streaming && at > 0 ? max(0, Date().timeIntervalSince1970 - at) : 0
        return State(expectedStreaming: streaming, age: age, source: "UserDefaults")
    }

    /// 上次是否为意外中断（进程被杀时来不及清除标记），且仍在有效期内。
    static func wasUnexpectedStop() -> Bool {
        let value = state()
        return value.expectedStreaming && value.age <= maximumAge
    }

    /// 供日志使用的一行诊断信息。
    static func diagnosticLine() -> String {
        let value = state()
        return "标记=\(value.expectedStreaming) 距今=\(Int(value.age))秒 来源=\(value.source)"
    }

    // MARK: - File persistence

    private static var fileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent(fileName)
    }

    private struct Payload: Codable {
        var streaming: Bool
        var at: Double
    }

    private static func writeFile(streaming: Bool, at: Double) {
        guard let url = fileURL else { return }
        let payload = Payload(streaming: streaming, at: at)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        // 原子写：即便写入过程中进程被杀，也不会留下半个文件。
        try? data.write(to: url, options: .atomic)
    }

    private static func readFile() -> Payload? {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        return payload
    }
}

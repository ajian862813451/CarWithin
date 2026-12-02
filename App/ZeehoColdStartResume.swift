import Foundation

/// ZEEHO_KEY — 极核 AE6：App 被系统杀掉后，冷启动时自动恢复投屏。
///
/// 背景：骑车时 App 在后台，iOS 内存紧张会直接杀掉进程（静音保活也拦不住）。
/// 被杀后用户回来发现投屏没了，要手动重新点启动。本调度器记录「上次是正常停止还是意外中断」，
/// 冷启动发现是意外中断时，自动重新启动投屏。
///
/// 作用域：只记录一个标志，是否恢复由调用方（VC）判断——只有极核 AE6 + 本机 CarPlay 模式才动作。
/// 其它车型、其它连接模式不会自动启动。
/// 合并说明：独立新增文件，作者可直接整体加入工程；接线点见 ReceiverViewController.swift 的 `ZEEHO_KEY` 注释。
enum ZeehoColdStartResume {
    private static let key = "zeehoKey.wasStreaming"
    private static let defaults = UserDefaults.standard

    /// 投屏正在运行时调用：标记「预期仍在投屏」。
    static func markStreaming() { defaults.set(true, forKey: key) }

    /// 用户主动停止时调用：清除标记，冷启动不会自动恢复。
    static func markStopped() { defaults.set(false, forKey: key) }

    /// 冷启动时检查：上次是否意外中断（进程被杀时来不及清除标记）。
    static func wasUnexpectedStop() -> Bool { defaults.bool(forKey: key) }
}

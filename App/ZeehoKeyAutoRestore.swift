import Foundation

/// ZEEHO_KEY — 极核 AE6 车把按键「临时切回原车机、随后自动恢复 CarPlay」调度器。
///
/// 行为：
/// - 车把按键通知到达时调用 `keyPressed()`：让仪表切回原车机界面供用户操作，
///   并在 `restoreDelay` 秒后请求上层重新发起 CarPlay 投屏。
/// - 用户在手机端主动停止时调用 `cancel()`：本次自动恢复被取消（唯一例外）。
///
/// 作用域：仅极核 AE6 路径接线；其它车型不引用本文件，行为完全不变。
/// 合并说明：本文件为独立新增文件，作者可直接整体加入工程；接线点见
/// Zeeho62Legacy.swift / NativeReceiver.swift / ReceiverViewController.swift 中的 `ZEEHO_KEY` 注释。
enum ZeehoKeyAutoRestore {
    /// 按键后允许操作原车机的时间，到点自动切回 CarPlay。
    static let restoreDelay: TimeInterval = 5
    /// 恢复完成后的冷却期：期间忽略新的按键通知，避免刚切回 CarPlay 又被连按切走。
    static let cooldown: TimeInterval = 3

    /// 上层注入的恢复动作（VC 复用 restartCarPlay）。
    private static var onRestore: (() -> Void)?
    private static var workItem: DispatchWorkItem?
    private static let lock = NSLock()
    private static var generation: UInt64 = 0
    private static var nextAllowed = Date.distantPast

    /// 由 VC 在安装回调时设置。设置新回调会同时取消任何挂起的恢复。
    static func configure(onRestore: @escaping () -> Void) {
        lock.lock()
        self.onRestore = onRestore
        generation &+= 1
        workItem?.cancel()
        workItem = nil
        lock.unlock()
    }

    /// 收到车把按键通知：安排一次延迟恢复。重复按键会重置计时（以最后一次按键为准）。
    /// 冷却期内（刚恢复完）的按键会被忽略，避免连按造成反复重启。
    static func keyPressed() {
        lock.lock()
        let now = Date()
        guard now >= nextAllowed else {
            lock.unlock()
            return
        }
        generation &+= 1
        let token = generation
        workItem?.cancel()
        let item = DispatchWorkItem { [token] in
            lock.lock()
            guard token == generation, let action = onRestore else { lock.unlock(); return }
            workItem = nil
            // 恢复动作执行后进入冷却期。
            nextAllowed = Date().addingTimeInterval(cooldown)
            lock.unlock()
            DispatchQueue.main.async { action() }
        }
        workItem = item
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + restoreDelay, execute: item)
    }

    /// 用户主动停止：取消挂起的恢复，防止自动切回。
    static func cancel() {
        lock.lock()
        generation &+= 1
        workItem?.cancel()
        workItem = nil
        lock.unlock()
    }
}

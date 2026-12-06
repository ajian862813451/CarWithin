//  ZeehoAutoReconnect.swift
//  CarWithin
//
//  ZEEHO_KEY: 极核 AE6 车机重启 / 断流后的自动重连守护。
//
//  设计目标：只要手机 App 处于「本机 CarPlay + 极核 AE6 输出」且用户没有手动停止，
//  车机一侧重启、断流、会话关闭后都能自己连回来，不需要用户去点任何按钮。
//
//  与 ZeehoKeyAutoRestore 的区别：
//  - ZeehoKeyAutoRestore 处理「车把按键临时切回原车机，5 秒后恢复」，有明确的次数上限。
//  - 本类处理「车机自己重启/断流」，重连次数不设上限（车机重启可能要几十秒甚至几分钟），
//    间隔逐步拉长到 30 秒封顶，避免疯狂重试耗电。
//
//  后台执行：手机上锁屏后 App 在后台，GCD 的 asyncAfter 延迟任务会被系统冻结。
//  因此每次安排重试时都申请 UIApplication backgroundTask，让系统给一段后台执行时间，
//  这样延迟回调才能按时触发。切回前台时也会立刻尝试一次，避免干等。
//
//  这个类只被 ReceiverViewController 在 AE6 模式下调用，其它车型完全不受影响。
//  所有状态都在主队列访问（回调都从 VC 的主线程进来）。

import Foundation
import UIKit

final class ZeehoAutoReconnect {
    /// 第 1 次重连的等待时间；之后按 2 → 4 → 8 → 15 → 30 秒递增，封顶 30 秒。
    private let backoff: [TimeInterval] = [2, 4, 8, 15, 30]

    private var workItem: DispatchWorkItem?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var foregroundObserver: NSObjectProtocol?
    private var attempt = 0
    private var active = false
    /// 由 VC 注入：执行一次重连（在该方法里完成 stop + toggleReceiver）。
    var onReconnect: (() -> Void)?
    /// 诊断日志。
    var onLog: ((String) -> Void)?

    deinit { cancel() }

    /// 开始守护：断线后会持续重连，直到 success() 或 cancel()。
    func arm(reason: String) {
        guard !active else { return }
        active = true
        attempt = 0
        onLog?("极核自动重连：开始守护（\(reason)，App \(UIApplication.shared.applicationState == .active ? "前台" : "后台")）")
        // 从后台恢复前台时立刻补一次，避免后台任务到期后干等到下一次退避。
        if foregroundObserver == nil {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.enterForeground()
            }
        }
    }

    /// 连接失败时调用：安排下一次重连。未 arm 时不会动作。
    func failed(reason: String) {
        guard active else { return }
        let delay = backoff[min(attempt, backoff.count - 1)]
        attempt += 1
        onLog?("极核自动重连：\(reason)，\(Int(delay)) 秒后重试（第 \(attempt) 次）")
        schedule(delay: delay)
    }

    /// 连接成功后调用：关闭守护（下一次断线会重新 arm）。
    func success() {
        guard active else { return }
        active = false
        attempt = 0
        workItem?.cancel()
        workItem = nil
        endBackgroundTask()
        clearForegroundObserver()
        onLog?("极核自动重连：已恢复，结束守护")
    }

    /// 用户手动停止 / 切换模式 / 非 AE6 时调用：彻底停止，不再重连。
    func cancel() {
        active = false
        attempt = 0
        workItem?.cancel()
        workItem = nil
        endBackgroundTask()
        clearForegroundObserver()
    }

    var isActive: Bool { active }

    private func enterForeground() {
        guard active else { return }
        // 回到前台：取消挂起的延迟任务，立刻重连一次（attempt 保留，退避节奏不乱）。
        workItem?.cancel()
        workItem = nil
        onLog?("极核自动重连：App 回到前台，立即重试")
        fire()
    }

    private func schedule(delay: TimeInterval) {
        workItem?.cancel()
        // 后台申请执行时间，否则 asyncAfter 会被冻结到回前台才跑。
        beginBackgroundTask()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.active else { return }
            self.workItem = nil
            self.fire()
        }
        workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func fire() {
        guard active else { return }
        onLog?("极核自动重连：正在重新连接车机…")
        onReconnect?()
        // 重连动作发起后先结束上一轮后台任务；若再次失败会重新申请。
        endBackgroundTask()
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ZeehoAutoReconnect") { [weak self] in
            guard let self else { return }
            self.onLog?("极核自动重连：后台执行时间到期，等待下次机会")
            self.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func clearForegroundObserver() {
        guard let foregroundObserver else { return }
        NotificationCenter.default.removeObserver(foregroundObserver)
        self.foregroundObserver = nil
    }
}

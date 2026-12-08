//  ZeehoAutoReconnect.swift
//  CarWithin
//
//  ZEEHO_KEY: 极核 AE6 车机重启 / 断流后的自动重连守护。
//
//  设计目标：手机 App 处于「本机 CarPlay + 极核 AE6 输出」且用户没有手动停止时，
//  车机重启/断流后自动连回；但**不能**在车机主动拒绝会话时无限重连
//  （实车日志：车机每 10 秒发一次「仪表会话已关闭」，旧版无限重连形成 13 秒循环风暴）。
//
//  稳定期机制（核心防死循环）：
//  - 连上后记录时间。若 30 秒内又断，视为「快速失败」，累计次数；
//    快速失败累计 3 次 → 判定车机当前不接受会话，停止重连，等用户干预或下次投屏。
//  - 若稳定投屏超过 30 秒后断线，视为正常断线（车机重启/锁屏恢复），
//    重置计数并重新 arm，退避重连。
//  - 这样既能应对真正的车机重启，又不会在车机持续关会话时疯狂重启。
//
//  后台执行：锁屏后 App 在后台，GCD asyncAfter 会被冻结。
//  每次安排重试都申请 backgroundTask，回前台也立刻补一次。
//
//  只被 ReceiverViewController 在 AE6 模式下调用，其它车型不受影响。

import Foundation
import UIKit

final class ZeehoAutoReconnect {
    /// 重连退避：2 → 4 → 8 → 15 → 30 秒封顶。
    private let backoff: [TimeInterval] = [2, 4, 8, 15, 30]
    /// 连上后存活不足这个时间就算「快速失败」（车机在拒绝会话）。
    private let stableWindow: TimeInterval = 30
    /// 快速失败累计到这个数就停手，避免无限循环。
    private let maxQuickFailures = 3

    private var workItem: DispatchWorkItem?
    private var stabilityWork: DispatchWorkItem?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var foregroundObserver: NSObjectProtocol?
    private var attempt = 0
    private var active = false
    /// 上次连上的时间（用于判定稳定期）。
    private var connectedAt: TimeInterval?
    /// 连续快速失败次数（连上不足 stableWindow 就断）。
    private var quickFailures = 0

    var onReconnect: (() -> Void)?
    var onLog: ((String) -> Void)?

    deinit { cancel() }

    /// 断线时调用：开始守护（若已在守护中则忽略）。
    func arm(reason: String) {
        guard !active else { return }
        active = true
        attempt = 0
        onLog?("极核自动重连：开始守护（\(reason)，App \(UIApplication.shared.applicationState == .active ? "前台" : "后台")）")
        if foregroundObserver == nil {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.enterForeground()
            }
        }
    }

    /// 连接失败时调用。判断是否快速失败、是否该停下。
    func failed(reason: String) {
        guard active else { return }

        // 计算这次连接存活了多久（从上次 success 记的时间）。
        stabilityWork?.cancel()
        stabilityWork = nil
        if let connectedAt {
            let lived = ProcessInfo.processInfo.systemUptime - connectedAt
            self.connectedAt = nil
            if lived < stableWindow {
                quickFailures += 1
                onLog?("极核自动重连：连接仅维持 \(Int(lived)) 秒就断开（快速失败 \(quickFailures)/\(maxQuickFailures)）")
                if quickFailures >= maxQuickFailures {
                    onLog?("极核自动重连：车机连续拒绝会话，停止自动重连（避免循环重启）")
                    cancel()
                    return
                }
            } else {
                // 稳定投屏过，正常断线，重置计数。
                quickFailures = 0
                onLog?("极核自动重连：稳定投屏 \(Int(lived)) 秒后断线，重置快速失败计数")
            }
        }

        let delay = backoff[min(attempt, backoff.count - 1)]
        attempt += 1
        onLog?("极核自动重连：\(reason)，\(Int(delay)) 秒后重试（第 \(attempt) 次）")
        schedule(delay: delay)
    }

    /// 连接发起成功时调用：记录时间进入稳定期观察（不立刻结束守护）。
    func success() {
        guard active else { return }
        connectedAt = ProcessInfo.processInfo.systemUptime
        // 注意：这里不 cancel 守护。若 30 秒内又断，failed() 会识别为快速失败；
        // 撑过 30 秒则下面的定时器调用 stable() 结束守护。
        workItem?.cancel()
        workItem = nil
        endBackgroundTask()
        onLog?("极核自动重连：连接已发起，进入 30 秒稳定期观察")
        stabilityWork?.cancel()
        let watch = DispatchWorkItem { [weak self] in
            guard let self, self.active, let at = self.connectedAt else { return }
            guard ProcessInfo.processInfo.systemUptime - at >= self.stableWindow else { return }
            self.onLog?("极核自动重连：稳定投屏超过 30 秒，结束守护")
            self.cancel()
        }
        stabilityWork = watch
        DispatchQueue.main.asyncAfter(deadline: .now() + stableWindow + 1, execute: watch)
    }

    /// 真正稳定投屏后调用（VC 在收到视频帧时触发），彻底结束守护。
    func stable() {
        guard active else { return }
        onLog?("极核自动重连：画面已稳定，结束守护")
        cancel()
    }

    /// 用户手动停止 / 切换模式 / 非 AE6 时调用：彻底停止。
    func cancel() {
        active = false
        attempt = 0
        quickFailures = 0
        connectedAt = nil
        workItem?.cancel()
        workItem = nil
        stabilityWork?.cancel()
        stabilityWork = nil
        endBackgroundTask()
        clearForegroundObserver()
    }

    var isActive: Bool { active }

    private func enterForeground() {
        guard active else { return }
        workItem?.cancel()
        workItem = nil
        onLog?("极核自动重连：App 回到前台，立即重试")
        fire()
    }

    private func schedule(delay: TimeInterval) {
        workItem?.cancel()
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

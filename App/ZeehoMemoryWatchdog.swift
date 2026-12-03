import Darwin
import Foundation

/// ZEEHO_KEY — 内存看门狗（极核 AE6 长时间投屏时进程被 jetsam 杀掉的问题）。
///
/// 实测：iOS 的 jetsam 报告 `reason = per-process-limit`，被杀瞬间 rpages ≈ 21.6 万页
/// （约 3.3 GB 虚拟内存），而物理内存只有几十 MB —— 说明虚拟地址空间在长时间投屏中
/// 一路涨到上限。到上限后系统直接杀进程，表现就是「骑一会儿投屏自己没了」。
///
/// 这里每 10 秒采样一次 `task_vm_info`，把内存写进诊断日志（便于定位增长点），
/// 并在逼近上限前调用回调，让调用方重建一次投屏会话（解码器、编码器、CIContext
/// 全部重建），把累计的虚拟内存还回去，避免被系统杀掉。
///
/// 只在极核本机 CarPlay 模式下启用，不影响其它车型。
final class ZeehoMemoryWatchdog {
    /// 触发重建的阈值。系统上限约 3.5 GB（虚拟），留出足够余量。
    private static let virtualLimit: UInt64 = 2_000_000_000
    private static let physicalLimit: UInt64 = 1_200_000_000
    /// 两次重建之间的最小间隔，避免刚重建完就再次触发。
    private static let cooldown: TimeInterval = 90

    private var timer: Timer?
    private var lastPressure = -Double.infinity
    private var reports = 0
    private(set) var recoveries = 0

    /// 内存读数（字节）。系统调用失败时返回 0。
    var onLog: ((String) -> Void)?
    /// 逼近上限时回调，由调用方负责重建会话。
    var onPressure: ((String) -> Void)?
    /// 每分钟一次的心跳，调用方用来刷新「仍在投屏」的时间戳。
    var onHeartbeat: (() -> Void)?

    static func usage() -> (physical: UInt64, virtual: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (info.phys_footprint, info.virtual_size)
    }

    func start() {
        guard timer == nil else { return }
        reports = 0
        reportMemory(force: true)
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        // 不重置 lastPressure：重建会话会 stop/start 一轮，冷却期必须跨轮保留，
        // 否则内存没降下来时会每 10 秒重启一次投屏。
    }

    private func tick() {
        let usage = Self.usage()
        reportMemory(force: false)
        if reports % 6 == 0 { onHeartbeat?() }
        let now = ProcessInfo.processInfo.systemUptime
        guard usage.virtual > Self.virtualLimit || usage.physical > Self.physicalLimit else { return }
        guard now - lastPressure >= Self.cooldown else { return }
        lastPressure = now
        recoveries += 1
        let message = String(format: "内存占用偏高（物理 %.0f MB / 虚拟 %.0f MB），重建投屏会话释放内存",
                             Double(usage.physical) / 1_048_576, Double(usage.virtual) / 1_048_576)
        onLog?(message)
        onPressure?(message)
    }

    private func reportMemory(force: Bool) {
        // 前 3 次每次都记，之后每 6 次（约 1 分钟）记一次，避免刷屏。
        reports += 1
        guard force || reports <= 3 || reports % 6 == 0 else { return }
        let usage = Self.usage()
        guard usage.physical > 0 || usage.virtual > 0 else { return }
        onLog?(String(format: "内存：物理 %.0f MB / 虚拟 %.0f MB",
                      Double(usage.physical) / 1_048_576, Double(usage.virtual) / 1_048_576))
    }
}

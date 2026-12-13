import Foundation
import Dispatch

// MARK: - 注入抽象

/// 可取消的定时任务句柄
protocol AutoExitCountdownCancellable {
    /// 取消尚未触发的定时任务；对已触发任务的取消无副作用
    func cancelScheduledTask()
}

/// 单调时钟抽象，生产实现基于 DispatchTime 单调时间
protocol AutoExitCountdownClock {
    /// 当前单调时间（纳秒）
    func nowNanoseconds() -> UInt64
}

/// 定时调度抽象，回调在主队列投递
protocol AutoExitCountdownScheduler {
    /// 在指定延迟（纳秒）后于主队列投递一次回调，返回可取消句柄
    func schedule(afterNanoseconds delay: UInt64, handler: @escaping @MainActor () -> Void) -> AutoExitCountdownCancellable
}

// MARK: - 生产默认实现

/// 生产用单调时钟
struct UptimeNanosecondsClock: AutoExitCountdownClock {
    func nowNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }
}

/// 生产用主队列定时任务句柄
final class MainQueueTimerHandle: AutoExitCountdownCancellable {
    private let timer: DispatchSourceTimer

    init(timer: DispatchSourceTimer) {
        self.timer = timer
    }

    func cancelScheduledTask() {
        timer.cancel()
    }

    deinit {
        timer.cancel()
    }
}

/// 生产用调度器：基于 DispatchSourceTimer 在主队列投递单次回调
struct MainQueueTimerScheduler: AutoExitCountdownScheduler {
    func schedule(afterNanoseconds delay: UInt64, handler: @escaping @MainActor () -> Void) -> AutoExitCountdownCancellable {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + .nanoseconds(Int(clamping: delay)))
        timer.setEventHandler { MainActor.assumeIsolated(handler) }
        timer.resume()
        return MainQueueTimerHandle(timer: timer)
    }
}

// MARK: - 倒计时控制器

/// 播放计划结束后的可取消倒计时控制器
/// 在主执行隔离域串行运行；时钟与调度可注入，便于测试用可推进替身替代真实时间等待
@MainActor
final class AutoExitCountdownController {

    /// 倒计时是否正在运行
    private(set) var isRunning = false

    /// 代次令牌：每次启动、结束或取消时递增，用于拒绝过期投递
    private var generation = 0

    /// 本次倒计时的绝对截止时间（单调时钟纳秒）
    private var deadlineNanoseconds: UInt64 = 0

    /// 当前定时任务句柄
    private var scheduledTask: AutoExitCountdownCancellable?

    /// 剩余秒数回调
    private var tickHandler: ((Int) -> Void)?

    /// 到期回调
    private var expireHandler: (() -> Void)?

    private let clock: AutoExitCountdownClock
    private let scheduler: AutoExitCountdownScheduler

    init(clock: AutoExitCountdownClock = UptimeNanosecondsClock(),
         scheduler: AutoExitCountdownScheduler = MainQueueTimerScheduler()) {
        self.clock = clock
        self.scheduler = scheduler
    }

    /// 启动倒计时。已在运行时拒绝并返回 false，原回调、截止时间与定时任务保持不变。
    /// 启动成功后立即回报初始剩余秒数（即 seconds）。
    @discardableResult
    func start(seconds: Int,
               onTick: @escaping (Int) -> Void,
               onExpire: @escaping () -> Void) -> Bool {
        guard !isRunning else { return false }

        isRunning = true
        generation += 1
        let gen = generation
        deadlineNanoseconds = clock.nowNanoseconds() + nanoseconds(fromSeconds: seconds)
        tickHandler = onTick
        expireHandler = onExpire

        // 边界：若首轮回报回调内同步取消并重新 start，外层 start 可能返回 true 而其自身回调已被丢弃；
        // 计划中的 PlayView 用法不会在 tick 回调内重新 start
        tickHandler?(seconds)
        guard isRunning, generation == gen else {
            return isRunning
        }

        scheduleNextTick(gen)
        return true
    }

    /// 取消倒计时并释放回调。未在运行时返回 false。
    @discardableResult
    func cancel() -> Bool {
        guard isRunning else { return false }

        endCurrentGeneration()
        return true
    }

    // MARK: - 私有

    /// 每秒对应的纳秒数
    private static let nanosecondsPerSecond: UInt64 = 1_000_000_000

    /// 结束当前代次：停定时任务、翻转 isRunning、失效代次并释放回调，
    /// 确保结束后控制器不再持有调用方（如播放器）的闭包
    private func endCurrentGeneration() {
        isRunning = false
        scheduledTask?.cancelScheduledTask()
        scheduledTask = nil
        generation += 1
        tickHandler = nil
        expireHandler = nil
    }

    /// 以同一绝对截止时间计算剩余延迟并排队下一次定时回调
    /// 调度延迟钳制为不超过 1 秒：剩余时间超过 1 秒时按秒步进，保证每秒回报一次剩余秒数
    private func scheduleNextTick(_ gen: Int) {
        // 截止时间早于当前时间时钳制为 0，避免 UInt64 回绕
        let now = clock.nowNanoseconds()
        let leftNanoseconds = deadlineNanoseconds >= now ? deadlineNanoseconds - now : 0
        let delayNanoseconds = min(leftNanoseconds, Self.nanosecondsPerSecond)
        scheduledTask = scheduler.schedule(afterNanoseconds: delayNanoseconds) { [weak self] in
            self?.handleScheduledTick(gen)
        }
    }

    /// 定时回调投递入口。每次异步投递先核对代次。
    private func handleScheduledTick(_ gen: Int) {
        guard isRunning, generation == gen else { return }

        let now = clock.nowNanoseconds()
        if now < deadlineNanoseconds {
            // 提前触发的回调：保留倒计时，回报剩余秒数（向上取整）并继续等待截止时间
            let leftNanoseconds = deadlineNanoseconds - now
            tickHandler?(remainingSeconds(fromNanoseconds: leftNanoseconds))
            // 可重入的刷新回调可能改变状态，重新核对后再继续
            guard isRunning, generation == gen else { return }
            scheduleNextTick(gen)
            return
        }

        // 到期：先结束任务、清除句柄并失效代次，再调用退出回调
        let expire = expireHandler
        endCurrentGeneration()
        expire?()
    }

    // MARK: - 时间换算

    private func nanoseconds(fromSeconds seconds: Int) -> UInt64 {
        // 上限钳制：仅当 seconds 超过 UInt64.max / 1e9（约 184 亿秒）才会溢出，实际调用不可达，仍做防御
        let maxSeconds = Int(UInt64.max / Self.nanosecondsPerSecond)
        return UInt64(max(0, min(seconds, maxSeconds))) * Self.nanosecondsPerSecond
    }

    /// 剩余纳秒向上取整为秒数
    private func remainingSeconds(fromNanoseconds nanoseconds: UInt64) -> Int {
        Int((nanoseconds + Self.nanosecondsPerSecond - 1) / Self.nanosecondsPerSecond)
    }
}

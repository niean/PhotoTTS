import XCTest
@testable import PhotoTTS

// MARK: - 测试替身

/// 可推进的单调时钟替身
final class MockCountdownClock: AutoExitCountdownClock {
    var currentNanoseconds: UInt64 = 0

    func nowNanoseconds() -> UInt64 {
        currentNanoseconds
    }

    /// 按整秒推进时钟
    func advance(seconds: Int) {
        currentNanoseconds += UInt64(seconds) * 1_000_000_000
    }
}

/// 定时任务句柄替身，记录取消请求
final class MockScheduledTask: AutoExitCountdownCancellable {
    private(set) var isCancelRequested = false

    func cancelScheduledTask() {
        isCancelRequested = true
    }
}

/// 可手动投递的调度替身
final class MockCountdownScheduler: AutoExitCountdownScheduler {
    struct ScheduledCallback {
        let delayNanoseconds: UInt64
        let task: MockScheduledTask
        let handler: @MainActor () -> Void
    }

    /// 已排队尚未投递的回调
    private(set) var pendingCallbacks: [ScheduledCallback] = []
    private(set) var scheduleCount = 0

    func schedule(afterNanoseconds delay: UInt64, handler: @escaping @MainActor () -> Void) -> AutoExitCountdownCancellable {
        scheduleCount += 1
        let task = MockScheduledTask()
        pendingCallbacks.append(ScheduledCallback(delayNanoseconds: delay, task: task, handler: handler))
        return task
    }

    /// 手动投递指定下标的已排队回调（投递前移出队列，模拟任务已触发）
    @MainActor
    func deliverCallback(at index: Int) {
        let callback = pendingCallbacks.remove(at: index)
        callback.handler()
    }
}

// MARK: - 测试

@MainActor
final class AutoExitCountdownTests: XCTestCase {

    // MARK: - 初始回报与调度

    /// 测试：启动后立即回报初始剩余秒数，并只排队一个定时任务
    func testStartReportsInitialTickImmediatelyAndSchedulesSingleTask() {
        let clock = MockCountdownClock()
        let scheduler = MockCountdownScheduler()
        let controller = AutoExitCountdownController(clock: clock, scheduler: scheduler)
        var ticks: [Int] = []
        var exitCount = 0

        let started = controller.start(seconds: 3, onTick: { ticks.append($0) }, onExpire: { exitCount += 1 })

        XCTAssertTrue(started)
        XCTAssertTrue(controller.isRunning)
        XCTAssertEqual(ticks, [3])
        XCTAssertEqual(scheduler.scheduleCount, 1)
        XCTAssertEqual(scheduler.pendingCallbacks.count, 1)
        // 剩余 3 秒超过 1 秒：调度延迟钳制为 1 秒，保证每秒回报
        XCTAssertEqual(scheduler.pendingCallbacks[0].delayNanoseconds, 1_000_000_000)
        XCTAssertEqual(exitCount, 0)
    }

    // MARK: - 提前回调与到期

    /// 测试：截止时间前投递的提前回调只刷新剩余秒数、不退出；等于截止时间时恰好退出一次
    func testEarlyDeliveriesTickWithoutExitAndDeadlineDeliveryExitsOnce() {
        let clock = MockCountdownClock()
        let scheduler = MockCountdownScheduler()
        let controller = AutoExitCountdownController(clock: clock, scheduler: scheduler)
        var ticks: [Int] = []
        var exitCount = 0

        controller.start(seconds: 3, onTick: { ticks.append($0) }, onExpire: { exitCount += 1 })

        // 第 1 秒投递：剩余 2 秒
        clock.advance(seconds: 1)
        scheduler.deliverCallback(at: 0)
        XCTAssertEqual(ticks, [3, 2])
        XCTAssertEqual(exitCount, 0)
        XCTAssertTrue(controller.isRunning)

        // 第 2.5 秒投递：剩余 ceil(0.5 秒) = 1
        clock.currentNanoseconds += 1_500_000_000
        scheduler.deliverCallback(at: 0)
        XCTAssertEqual(ticks, [3, 2, 1])
        XCTAssertEqual(exitCount, 0)

        // 等于截止时间投递：退出一次
        let consumedCallback = scheduler.pendingCallbacks[0].handler
        clock.advance(seconds: 1)
        scheduler.deliverCallback(at: 0)
        XCTAssertEqual(ticks, [3, 2, 1])
        XCTAssertEqual(exitCount, 1)
        XCTAssertFalse(controller.isRunning)
        XCTAssertTrue(scheduler.pendingCallbacks.isEmpty)
        XCTAssertFalse(controller.cancel())

        // 重复投递已消费的回调：仍只退出一次
        consumedCallback()
        XCTAssertEqual(exitCount, 1)
        XCTAssertEqual(ticks, [3, 2, 1])
    }

    // MARK: - 运行中重复 start

    /// 测试：运行中重复 start 被拒绝，原回调、截止时间与定时任务保持不变
    func testStartWhileRunningIsRejectedAndOriginalStateUntouched() {
        let clock = MockCountdownClock()
        let scheduler = MockCountdownScheduler()
        let controller = AutoExitCountdownController(clock: clock, scheduler: scheduler)
        var firstTicks: [Int] = []
        var firstExitCount = 0
        var secondTicks: [Int] = []
        var secondExitCount = 0

        XCTAssertTrue(controller.start(seconds: 3, onTick: { firstTicks.append($0) }, onExpire: { firstExitCount += 1 }))
        XCTAssertEqual(scheduler.pendingCallbacks.count, 1)

        let rejected = controller.start(seconds: 5, onTick: { secondTicks.append($0) }, onExpire: { secondExitCount += 1 })

        XCTAssertFalse(rejected)
        XCTAssertEqual(secondTicks, [])
        XCTAssertEqual(scheduler.pendingCallbacks.count, 1)
        XCTAssertEqual(scheduler.pendingCallbacks[0].delayNanoseconds, 1_000_000_000)

        // 原代次继续走完，退出走原回调
        clock.advance(seconds: 3)
        scheduler.deliverCallback(at: 0)
        XCTAssertEqual(firstTicks, [3])
        XCTAssertEqual(firstExitCount, 1)
        XCTAssertEqual(secondExitCount, 0)
        XCTAssertEqual(secondTicks, [])
    }

    // MARK: - 取消与旧代重放

    /// 测试：取消后手动投递旧回调无效；新代次启动后重放旧回调既不刷新也不退出
    func testStaleDeliveryAfterCancelAndRestartDoesNotAffectNewGeneration() {
        let clock = MockCountdownClock()
        let scheduler = MockCountdownScheduler()
        let controller = AutoExitCountdownController(clock: clock, scheduler: scheduler)
        var firstTicks: [Int] = []
        var firstExitCount = 0

        XCTAssertTrue(controller.start(seconds: 3, onTick: { firstTicks.append($0) }, onExpire: { firstExitCount += 1 }))
        XCTAssertEqual(firstTicks, [3])

        // 保存已排队的旧代回调后取消
        let staleCallback = scheduler.pendingCallbacks[0].handler
        let staleTask = scheduler.pendingCallbacks[0].task
        XCTAssertTrue(controller.cancel())
        XCTAssertFalse(controller.isRunning)
        XCTAssertTrue(staleTask.isCancelRequested)
        XCTAssertEqual(firstTicks, [3])
        XCTAssertEqual(firstExitCount, 0)

        // 启动第二代（队列中保留旧代已取消回调，第二代回调排在末尾）
        var secondTicks: [Int] = []
        var secondExitCount = 0
        XCTAssertTrue(controller.start(seconds: 3, onTick: { secondTicks.append($0) }, onExpire: { secondExitCount += 1 }))
        XCTAssertEqual(secondTicks, [3])
        XCTAssertEqual(scheduler.pendingCallbacks.count, 2)

        // 重放旧代回调：新代不刷新、不退出，旧代也不退出
        staleCallback()
        XCTAssertEqual(secondTicks, [3])
        XCTAssertEqual(firstTicks, [3])
        XCTAssertEqual(firstExitCount, 0)
        XCTAssertEqual(secondExitCount, 0)
        XCTAssertTrue(controller.isRunning)

        // 第二代到期只退出一次，旧回调重放不造成二次退出
        clock.advance(seconds: 3)
        scheduler.deliverCallback(at: 1)
        XCTAssertEqual(secondExitCount, 1)
        staleCallback()
        XCTAssertEqual(secondExitCount, 1)
        // 旧代回调即使在第二代到期后投递也不产生退出
        staleCallback()
        XCTAssertEqual(secondExitCount, 1)
    }

    // MARK: - 首个 tick 内同步取消

    /// 测试：首个 tick 回调内同步取消后，start 不再遗留任何定时任务
    func testSynchronousCancelDuringInitialTickLeavesNoScheduledTask() {
        let clock = MockCountdownClock()
        let scheduler = MockCountdownScheduler()
        let controller = AutoExitCountdownController(clock: clock, scheduler: scheduler)
        var cancelResultInsideTick = false

        let started = controller.start(
            seconds: 3,
            onTick: { _ in cancelResultInsideTick = controller.cancel() },
            onExpire: {}
        )

        XCTAssertTrue(cancelResultInsideTick)
        XCTAssertFalse(started)
        XCTAssertFalse(controller.isRunning)
        XCTAssertEqual(scheduler.scheduleCount, 0)
        XCTAssertTrue(scheduler.pendingCallbacks.isEmpty)
        XCTAssertFalse(controller.cancel())
    }

    // MARK: - 播放计划自动退出门控

    /// 构造全条件满足的退出判定入参，单个条件可覆盖
    private func shouldAutoExit(
        isPlanQueue: Bool = true,
        continuousPlayEnabled: Bool = true,
        planQueueEligible: Bool = true,
        lastAudioSegmentSucceeded: Bool = true,
        finishConsumed: Bool = true,
        isLastQueueIndex: Bool = true,
        currentRecordIsLast: Bool = true,
        settingEnabled: Bool = true,
        isClosing: Bool = false,
        isSceneActive: Bool = true,
        hasActiveMakeTask: Bool = false,
        isTransferActive: Bool = false
    ) -> Bool {
        PlanAutoExitGate.shouldAutoExit(
            isPlanQueue: isPlanQueue,
            continuousPlayEnabled: continuousPlayEnabled,
            planQueueEligible: planQueueEligible,
            lastAudioSegmentSucceeded: lastAudioSegmentSucceeded,
            finishConsumed: finishConsumed,
            isLastQueueIndex: isLastQueueIndex,
            currentRecordIsLast: currentRecordIsLast,
            settingEnabled: settingEnabled,
            isClosing: isClosing,
            isSceneActive: isSceneActive,
            hasActiveMakeTask: hasActiveMakeTask,
            isTransferActive: isTransferActive
        )
    }

    /// 测试：播放器对象或会话不匹配时完成回调不消费，且未消费的完成不判定退出
    func testConsumeFinishRejectsPlayerOrSessionMismatch() {
        var gate = PlanAutoExitGate(isPlanQueue: true)
        let playerId = ObjectIdentifier(NSObject())

        XCTAssertFalse(gate.consumeFinish(player: playerId, isCurrentPlayer: false, isCurrentSession: true))
        XCTAssertFalse(gate.consumeFinish(player: playerId, isCurrentPlayer: true, isCurrentSession: false))
        // 未消费的完成回调不允许进入退出判定
        XCTAssertFalse(shouldAutoExit(finishConsumed: false))
    }

    /// 测试：同一播放器的重复完成回调只消费一次
    func testDuplicateFinishConsumedOnce() {
        var gate = PlanAutoExitGate(isPlanQueue: true)
        // 持有对象引用，防止地址复用导致 ObjectIdentifier 撞车
        let firstPlayer = NSObject()
        let secondPlayer = NSObject()

        XCTAssertTrue(gate.consumeFinish(player: ObjectIdentifier(firstPlayer), isCurrentPlayer: true, isCurrentSession: true))
        XCTAssertFalse(gate.consumeFinish(player: ObjectIdentifier(firstPlayer), isCurrentPlayer: true, isCurrentSession: true))
        // 不同播放器各自可消费一次
        XCTAssertTrue(gate.consumeFinish(player: ObjectIdentifier(secondPlayer), isCurrentPlayer: true, isCurrentSession: true))
    }

    /// 测试：队列资格单向失效——撤销后即使末段随后成功也不恢复资格
    func testEligibilityNotRestoredByLaterSuccess() {
        var gate = PlanAutoExitGate(isPlanQueue: true)

        gate.revokeQueueEligibility()
        gate.recordLastSegmentResult(success: true)

        XCTAssertFalse(gate.planQueueEligible)
        XCTAssertFalse(shouldAutoExit(
            planQueueEligible: gate.planQueueEligible,
            lastAudioSegmentSucceeded: gate.lastAudioSegmentSucceeded
        ))
    }

    /// 测试：切记录清空去重集合后，地址被复用的新播放器可再次消费（不被误判为重复）
    func testResetConsumedPlayersAllowsReusedAddressAfterRecordSwitch() {
        var gate = PlanAutoExitGate(isPlanQueue: true)
        // 持有对象引用，防止地址复用干扰断言
        let player = NSObject()
        let playerId = ObjectIdentifier(player)

        XCTAssertTrue(gate.consumeFinish(player: playerId, isCurrentPlayer: true, isCurrentSession: true))
        XCTAssertFalse(gate.consumeFinish(player: playerId, isCurrentPlayer: true, isCurrentSession: true))

        // 模拟切记录：旧播放器释放后地址被新记录的新播放器复用（同一 ObjectIdentifier 值）
        gate.resetConsumedPlayers()
        XCTAssertTrue(gate.consumeFinish(player: playerId, isCurrentPlayer: true, isCurrentSession: true))
    }

    /// 测试：全部条件满足才判定自动退出，任一条件不满足即否决（含取消/关闭先于到期）
    func testShouldAutoExitRequiresEveryCondition() {
        XCTAssertTrue(shouldAutoExit())

        XCTAssertFalse(shouldAutoExit(isPlanQueue: false))
        XCTAssertFalse(shouldAutoExit(continuousPlayEnabled: false))
        XCTAssertFalse(shouldAutoExit(planQueueEligible: false))
        XCTAssertFalse(shouldAutoExit(lastAudioSegmentSucceeded: false))
        XCTAssertFalse(shouldAutoExit(finishConsumed: false))
        XCTAssertFalse(shouldAutoExit(isLastQueueIndex: false))
        XCTAssertFalse(shouldAutoExit(currentRecordIsLast: false))
        XCTAssertFalse(shouldAutoExit(settingEnabled: false))
        XCTAssertFalse(shouldAutoExit(isClosing: true))
        XCTAssertFalse(shouldAutoExit(isSceneActive: false))
        XCTAssertFalse(shouldAutoExit(hasActiveMakeTask: true))
        XCTAssertFalse(shouldAutoExit(isTransferActive: true))
    }
}

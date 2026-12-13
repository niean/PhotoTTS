import Foundation
import os

// MARK: - 播放计划自动重生成协调器
/// 开启总开关且存在有效快照时，未播记录新增或调整（新制作完成、传输导入、改名改日期等）
/// 触发后台重生成播放计划。
/// 一致性设计（main actor 串行 + 防抖 + 单飞尾随）：
/// 1. 防抖合并：传输等场景短时批量新增多条未播，窗口内事件合并为一次生成
/// 2. 单飞：同一时刻至多一个生成在跑；生成期间的新事件记为尾随请求，完成后防抖重跑一次
/// 3. 无变化跳过：日期组为确定性产物，与当前快照逐组比对一致则不提交，
///    避免无关事件（草稿保存、已播记录编辑等）重置当日配额
/// 4. 开关门禁：资格判定前置于调度，generatePlayPlanSnapshot 内部严格门禁兜底
@MainActor
final class PlayPlanAutoRegenerateCoordinator {
    /// 共享实例：应用启动时经 start() 订阅库变更事件
    static let shared: PlayPlanAutoRegenerateCoordinator = PlayPlanAutoRegenerateCoordinator(
        debounceInterval: 2.0,
        isEligible: { PlayPlanAutoRegenerateCoordinator.defaultIsEligible() },
        generate: { PlayPlanAutoRegenerateCoordinator.defaultGenerate() }
    )

    /// 防抖窗口（秒）：覆盖传输导入一批记录的落盘间隔
    private let debounceInterval: TimeInterval
    /// 资格判定：总开关开启且存在有效快照；测试可注入
    private let isEligible: @MainActor () -> Bool
    /// 生成体：读最新全库并重建快照，结束（含跳过）时必须回调 generationDidFinish()；测试可注入
    private let generate: @MainActor () -> Void

    /// 防抖任务句柄：新事件取消旧任务，尾随边缘触发
    private var debounceWorkItem: DispatchWorkItem?
    /// 单飞占用：生成进行中
    private var isGenerating = false
    /// 尾随请求：生成期间收到的新事件，完成后重跑
    private var hasPendingRequest = false
    /// 事件订阅只注册一次
    private var isStarted = false

    init(
        debounceInterval: TimeInterval,
        isEligible: @escaping @MainActor () -> Bool,
        generate: @escaping @MainActor () -> Void
    ) {
        self.debounceInterval = debounceInterval
        self.isEligible = isEligible
        self.generate = generate
    }

    /// 订阅库变更事件（新制作/图片编辑/改名、传输导入）；应用启动时调用一次
    func start() {
        guard !isStarted else { return }
        isStarted = true
        let center = NotificationCenter.default
        center.addObserver(
            forName: Constants.NotificationNames.sessionMetadataDidUpdate,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleLibraryChanged() }
        }
        center.addObserver(
            forName: Constants.NotificationNames.sessionsDidImport,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleLibraryChanged() }
        }
    }

    /// 库变更入口：资格满足时防抖调度生成；生成期间的新事件记为尾随请求
    func handleLibraryChanged() {
        guard isEligible() else { return }
        if isGenerating {
            hasPendingRequest = true
            return
        }
        scheduleDebounce()
    }

    /// 开机一致性检查是否已安排（进程生命周期至多一次）
    private var hasScheduledLaunchCheck = false

    /// 开机一致性检查入口：延迟错开启动期后走既有库变更管线（资格前置判定 + 防抖 + 单飞 + 重建比对）
    /// 每次进程生命周期至多安排一次；重复调用直接返回，资格不满足不重试，下次冷启动重新检查
    func performLaunchCheck(delay: TimeInterval = Constants.PlayPlanQueue.launchConsistencyCheckDelaySeconds) {
        guard !hasScheduledLaunchCheck else { return }
        hasScheduledLaunchCheck = true
        os.Logger.sessionRecord.info("播放计划开机一致性检查已安排: 延迟\(delay)秒")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // 经 Task 切主 actor 调用（与 start() 订阅回调同模式，非隔离闭包不能同步调用 @MainActor 方法）
            Task { @MainActor in
                self?.handleLibraryChanged()
            }
        }
    }

    /// 生成结束回调：释放单飞占用；期间有新事件则尾随防抖重跑
    /// 迟到的旧生成结束不触发尾随（hasPendingRequest 已被新请求消费）
    func generationDidFinish() {
        isGenerating = false
        guard hasPendingRequest else { return }
        hasPendingRequest = false
        handleLibraryChanged()
    }

    /// 防抖调度：窗口内新事件重置计时（尾随边缘触发）
    private func scheduleDebounce() {
        debounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in self?.beginGeneration() }
        debounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceInterval, execute: workItem)
    }

    /// 开始生成：再次核对资格（防抖期间开关可能关闭或快照被清除），单飞占用
    private func beginGeneration() {
        guard isEligible() else { return }
        isGenerating = true
        hasPendingRequest = false
        generate()
    }

    /// 默认资格：总开关开启（宽松读取，与视图口径一致；生成内部另有严格门禁）且存在有效快照
    /// 无有效快照（未生成或已清除）时展示层为实时合成的默认分组，无需重生成
    private static func defaultIsEligible() -> Bool {
        let enabled = UserDefaults.standard.object(forKey: Constants.UserDefaultsKeys.playPlanEnabled) as? Bool
            ?? Constants.UserDefaultsKeys.playPlanEnabledDefault
        guard enabled else { return false }
        if case .valid = SessionRecordManager.loadPlayPlanSnapshot() {
            return true
        }
        return false
    }

    /// 默认生成体：开始时捕获基准修订与补入目标本数 N；后台读全库并构建无采样日期组，
    /// 主线程经 applyScannedLibraryState 修正确认后比对提交
    private static func defaultGenerate() {
        guard case .valid(let snapshot) = SessionRecordManager.loadPlayPlanSnapshot() else {
            os.Logger.sessionRecord.info("播放计划快照缺失或无效，跳过自动重生成检查")
            shared.generationDidFinish()
            return
        }
        let expectedRevision = snapshot.revision
        let targetCount = SessionRecordManager.playPlanQueueTargetCount()
        let calendar = Calendar.current
        DispatchQueue.global(qos: .userInitiated).async {
            let metadata = SessionRecordManager.shared.loadPlayPlanMetadata(caller: "播放计划自动重生成")
            let statsMap = SessionRecordManager.shared.loadPlayStats(sessionIds: metadata.map(\.id))
            let groups = SessionRecordManager.buildPlayPlanGroups(
                metadata: metadata,
                statsMap: statsMap,
                calendar: calendar
            )
            Task { @MainActor in
                _ = shared.applyScannedLibraryState(
                    expectedRevision: expectedRevision,
                    metadata: metadata,
                    statsMap: statsMap,
                    scannedGroups: groups,
                    targetCount: targetCount,
                    calendar: calendar,
                    defaults: .standard
                )
            }
        }
    }

    /// 应用后台扫描结果：资格、快照有效性、基准修订与未播投影差异全部确认后才经完整生成入口提交；
    /// 任一守卫不满足（含投影一致）静默跳过。所有路径在主 actor 同步结束并恰好回调一次 generationDidFinish
    /// - Parameters:
    ///   - expectedRevision: 生成请求开始时捕获的快照修订；扫描期间快照被替换（手动生成/重选/完成升序）则丢弃
    ///   - metadata: 后台捕获的全库元数据
    ///   - statsMap: 播放统计（缺 ID 代表无播放事件）
    ///   - scannedGroups: 后台构建的无采样日期组
    ///   - targetCount: 生成请求开始时捕获的补入目标本数 N，仅差异提交时生效
    ///   - calendar: 生成时的本地日历，用于日期归组
    ///   - defaults: 快照读写与门禁读取的隔离存储
    /// - Returns: 提交时返回新快照；跳过返回 nil
    func applyScannedLibraryState(
        expectedRevision: String,
        metadata: [SessionRecordMetadata],
        statsMap: [String: PlayStatInfo],
        scannedGroups: [PlayPlanSnapshotGroup],
        targetCount: Int,
        calendar: Calendar,
        defaults: UserDefaults
    ) -> PlayPlanSnapshot? {
        defer { generationDidFinish() }
        guard isEligible() else {
            os.Logger.sessionRecord.info("播放计划自动重生成资格不满足，跳过扫描应用")
            return nil
        }
        guard case .valid(let current) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            os.Logger.sessionRecord.info("播放计划快照缺失或无效，跳过扫描应用")
            return nil
        }
        guard current.revision == expectedRevision else {
            os.Logger.sessionRecord.info("播放计划快照修订已变更，丢弃本次扫描结果")
            return nil
        }
        let currentProjection = Self.unplayedDateProjection(of: current.groups)
        let scannedProjection = Self.unplayedDateProjection(of: scannedGroups)
        guard currentProjection != scannedProjection else {
            os.Logger.sessionRecord.info("播放计划未播投影一致，跳过自动重生成")
            return nil
        }
        return SessionRecordManager.generatePlayPlanSnapshot(
            metadata: metadata,
            statsMap: statsMap,
            targetCount: targetCount,
            calendar: calendar,
            defaults: defaults
        )
    }

    /// 未播日期分组投影：仅保留 dayStart 非空组内 kind == .unplayed 的成员 ID（按既有组内顺序），
    /// 投影后为空的组丢弃；随机已播补位不参与比对，避免补位变化导致误提交
    static func unplayedDateProjection(of groups: [PlayPlanSnapshotGroup]) -> [UnplayedDateProjectionGroup] {
        groups.compactMap { group in
            guard let dayStart = group.dayStart else { return nil }
            let ids = group.members.filter { $0.kind == .unplayed }.map(\.id)
            return ids.isEmpty ? nil : UnplayedDateProjectionGroup(dayStart: dayStart, memberIds: ids)
        }
    }

    /// 未播日期分组投影单元（Equatable 供比对）
    struct UnplayedDateProjectionGroup: Equatable {
        let dayStart: Date
        let memberIds: [String]
    }
}

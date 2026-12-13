import Foundation
import os.log

// MARK: - 播放历史条目（用于 UI 展示，从会话级 history.json 聚合而来）
struct PlayHistoryEntry: Codable, Identifiable {
    var id: String { name + lastPlayedAt.timeIntervalSince1970.description }
    let name: String
    let lastPlayedAt: Date
    /// 该名称的累计播放次数
    let playCount: Int
    /// 发起者身份名称（旧数据可能为空）
    let identity: String?

    init(name: String, lastPlayedAt: Date, playCount: Int = 1, identity: String? = nil) {
        self.name = name
        self.lastPlayedAt = lastPlayedAt
        self.playCount = playCount
        self.identity = identity
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        lastPlayedAt = try c.decode(Date.self, forKey: .lastPlayedAt)
        playCount = try c.decodeIfPresent(Int.self, forKey: .playCount) ?? 1
        identity = try c.decodeIfPresent(String.self, forKey: .identity)
    }
}

// MARK: - 播放历史管理器（数据存储在会话目录 history.json 中，随会话导入导出）
class PlayHistoryManager {
    static let shared = PlayHistoryManager()

    private let logger = os.Logger.playHistory

    /// 播放计划完成检查使用的快照存储（生产为 standard，测试注入隔离 suite）
    /// 播放计划开关与快照共用同一存储实例，保持整条检查流水可注入隔离
    var planSnapshotDefaults: UserDefaults = .standard

    private init() {}

    /// 记录一次播放（写入对应会话的 history.json）
    func recordPlay(sessionId: String, name: String, playedAt: Date = Date()) {
        let identity = SettingsManager.shared.identityName
        // [Diag] 播放完成诊断：记录播放入口
        DebugLogManager.shared.directLog("记录播放入口: sessionId=\(sessionId), name=\(name)")
        SessionRecordManager.shared.addPlayEvent(sessionId: sessionId, timestamp: playedAt, identity: identity)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy.MM.dd HH:mm:ss"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone.current
        logger.info("记录播放：\(name) @ \(formatter.string(from: playedAt)), 身份：\(identity)")
        NotificationCenter.default.post(name: Constants.NotificationNames.playHistoryDidUpdate, object: nil)
        // 播放计划完成升序检查：在历史追加与通知之后接入，独立于首页是否存在或某页是否可见
        schedulePlayPlanCompletionCheck()
    }

    // MARK: - 播放计划完成升序检查

    /// 完成检查代际：重叠事件中仅最新一次检查可提交，早到的旧统计不覆盖新的读取
    private var planCompletionSequence = 0

    /// 启动完成检查流水：主 actor 捕获第 1 组未播 ID、修订与当日，后台只查这些 ID 的统计，主 actor 复核并提交
    /// 除本类 recordPlay 外，播放记录传输覆盖 history.json 后也经此触发（对齐正常播放的通知与检查口径）
    func schedulePlayPlanCompletionCheck() {
        Task { @MainActor in
            self.capturePlayPlanCompletionContext()
        }
    }

    /// 严格读取播放计划开关（缺失用默认值；非布尔载荷按关闭处理）
    /// 与 SettingsManager.playPlanAutoExitEnabled 的严格布尔读取同一口径
    private func isPlayPlanMasterSwitchOn() -> Bool {
        guard let object = planSnapshotDefaults.object(forKey: Constants.UserDefaultsKeys.playPlanEnabled) else {
            return Constants.UserDefaultsKeys.playPlanEnabledDefault
        }
        guard let number = object as? NSNumber,
              String(cString: number.objCType) == "c" else {
            return false
        }
        return number.boolValue
    }

    /// 主 actor 捕获检查上下文；总开关关闭时走快速路径：不捕获、不读统计、不提交
    /// （开关关闭期间快照冻结；重新开启后的首次播放事件自然补上检查）
    @MainActor
    private func capturePlayPlanCompletionContext() {
        guard isPlayPlanMasterSwitchOn() else { return }
        guard case .valid(let snapshot) = SessionRecordManager.loadPlayPlanSnapshot(defaults: planSnapshotDefaults) else {
            return
        }
        let unplayedIds = snapshot.groups.first?.members.filter { $0.kind == .unplayed }.map(\.id) ?? []
        guard !unplayedIds.isEmpty else { return }
        let now = Date()
        let calendar = Calendar.current
        let today = SessionRecordManager.playPlanDayString(for: now, calendar: calendar)
        guard snapshot.completedDay != today else { return }

        planCompletionSequence += 1
        let sequence = planCompletionSequence
        let revision = snapshot.revision
        DispatchQueue.global(qos: .userInitiated).async {
            let statsMap = SessionRecordManager.shared.loadPlayStats(sessionIds: unplayedIds)
            Task { @MainActor in
                // 经单例静态访问调用，避免在 @Sendable 闭包中捕获非 Sendable 的 self
                PlayHistoryManager.shared.commitPlayPlanCompletionIfCurrent(
                    sequence: sequence,
                    revision: revision,
                    statsMap: statsMap,
                    calendar: calendar,
                    now: now
                )
            }
        }
    }

    /// 主 actor 复核并提交：代际过期的旧检查直接丢弃；修订过期与保存失败保持原快照
    @MainActor
    private func commitPlayPlanCompletionIfCurrent(
        sequence: Int,
        revision: String,
        statsMap: [String: PlayStatInfo],
        calendar: Calendar,
        now: Date
    ) {
        guard sequence == planCompletionSequence else {
            logger.info("播放计划完成检查被更新事件取代: 序列=\(sequence)")
            return
        }
        let result = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: revision,
            statsMap: statsMap,
            calendar: calendar,
            now: now,
            defaults: planSnapshotDefaults
        )
        switch result {
        case .committed(let committed):
            logger.info("播放计划第 1 组已完成升序: 剩余组数=\(committed.groups.count)")
        case .notCompleted:
            logger.info("播放计划第 1 组未全部播完，保持快照不变")
        case .alreadyCompleted:
            logger.info("播放计划当日已完成，跳过完成检查")
        case .stale:
            logger.info("播放计划完成检查修订过期，保持快照不变")
        case .saveFailed:
            logger.error("播放计划完成升序提交失败，保留原快照")
        }
    }

    /// 供展示用：按名称去重、计数，按最近一次播放时间倒序
    func loadEntries() -> [PlayHistoryEntry] {
        let allHistories = SessionRecordManager.shared.loadAllSessionHistories()
        var byName: [String: (count: Int, latest: Date, identity: String?)] = [:]
        for item in allHistories {
            let name = item.name
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("未命名"), !trimmed.contains("测试") else { continue }
            for event in item.history.playEvents {
                let eventIdentity: String? = event.identity.isEmpty ? nil : event.identity
                if let cur = byName[name] {
                    byName[name] = (cur.count + 1, max(cur.latest, event.timestamp), eventIdentity ?? cur.identity)
                } else {
                    byName[name] = (1, event.timestamp, eventIdentity)
                }
            }
        }
        return byName.map { PlayHistoryEntry(name: $0.key, lastPlayedAt: $0.value.latest, playCount: $0.value.count, identity: $0.value.identity) }
            .sorted { $0.lastPlayedAt > $1.lastPlayedAt }
            .prefix(Constants.maxPlayHistoryRecords)
            .map { $0 }
    }
}

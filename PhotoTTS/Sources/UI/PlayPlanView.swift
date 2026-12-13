import SwiftUI

// MARK: - 今日状态（共享）
/// 播放计划今日状态：第 1 组口径的单一权威派生，我的页行摘要与计划页页头共用。
/// 由数据持有方提前计算并缓存展示（我的页在列表常驻派生，计划页以我的页已算好的状态作为进入时初值），
/// 避免进入页面后才异步计算导致的状态跳变
enum PlayPlanTodayStatus: Equatable {
    /// 第 1 组当日可播，携带可用成员时长之和（缺失/非法时长按 0 计）
    case playable(duration: TimeInterval)
    /// 当日完成标记命中今天
    case completedToday
    /// 无有效快照
    case notGenerated
    /// 存储载荷无效（无法解码或结构非法）
    case snapshotInvalid
    /// 有快照但第 1 组无可用成员
    case noPlayableContent

    var text: String {
        switch self {
        case let .playable(duration):
            let minutes = max(1, Int((duration + 59) / 60))
            return "预计 \(minutes) 分钟"
        case .completedToday:
            return "今日已完成"
        case .notGenerated:
            return "未生成"
        case .snapshotInvalid:
            return "快照无效，请重新生成"
        case .noPlayableContent:
            return "暂无可播内容"
        }
    }

    /// 从快照派生今日状态：仅第 1 组的可用成员计入（含已播补入位，按位置判定）
    static func derive(
        snapshot: PlayPlanSnapshot?,
        isSnapshotInvalid: Bool,
        metadataMap: [String: SessionRecordMetadata],
        todayDayString: String
    ) -> PlayPlanTodayStatus {
        guard let snapshot, !snapshot.groups.isEmpty else {
            return isSnapshotInvalid ? .snapshotInvalid : .notGenerated
        }
        if snapshot.completedDay == todayDayString {
            return .completedToday
        }
        let available = snapshot.groups[0].members.filter {
            SessionRecordManager.playPlanMemberAvailability(id: $0.id, metadataMap: metadataMap) == .available
        }
        if available.isEmpty {
            return .noPlayableContent
        }
        let total = available.reduce(TimeInterval(0)) {
            $0 + SessionRecordManager.effectiveAudioDuration($1.id, metadataMap: metadataMap)
        }
        return .playable(duration: total)
    }

    /// 从默认未播日期分组派生今日状态（开关开启且未生成快照时）：
    /// 第 1 组（最老未读日期）可用成员计入，口径与快照派生一致
    /// 无未读记录或第 1 组无可用成员时按暂无可播内容展示
    static func deriveFromDefaultGroups(
        groups: [PlayPlanSnapshotGroup],
        metadataMap: [String: SessionRecordMetadata]
    ) -> PlayPlanTodayStatus {
        guard let first = groups.first else {
            return .noPlayableContent
        }
        let available = first.members.filter {
            SessionRecordManager.playPlanMemberAvailability(id: $0.id, metadataMap: metadataMap) == .available
        }
        if available.isEmpty {
            return .noPlayableContent
        }
        let total = available.reduce(TimeInterval(0)) {
            $0 + SessionRecordManager.effectiveAudioDuration($1.id, metadataMap: metadataMap)
        }
        return .playable(duration: total)
    }
}

// MARK: - 播放计划页面
/// 展示与维护播放计划分组快照：页头配置（总开关、今日状态、自动退出、补入目标本数），
/// 其后为生成入口与按位次展示的分组列表
/// 偏好读写经既有收口（开关与自动退出沿用原布尔键写入，N 经 Manager setter，快照经 Manager 提交入口）
struct PlayPlanView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.timeZone) private var timeZone
    /// 进入页面时的今日状态初值（调用方传入已算好的状态，避免进入后才异步计算的跳变）
    var initialTodayStatus: PlayPlanTodayStatus? = nil
    /// 无快照或快照无效时按未生成展示，两者共用生成入口
    @State private var snapshot: PlayPlanSnapshot? = nil
    /// 存储载荷无效（无法解码或结构非法）时提示重新生成
    @State private var isSnapshotInvalid = false
    /// 开关开启且未生成快照时的默认未播日期分组预览（不落盘，仅供展示）
    @State private var defaultGroups: [PlayPlanSnapshotGroup] = []
    /// 默认分组预览代际：迟到的旧预览不覆盖新状态
    @State private var defaultPreviewEpoch = 0
    @State private var metadataMap: [String: SessionRecordMetadata] = [:]
    @State private var playStats: [String: PlayStatInfo] = [:]
    /// 同名记录短 ID 映射（id 到附后缀展示名）；随每次重载发布整体更新，避免逐行重算
    @State private var displayNameMap: [String: String] = [:]
    /// 派生时捕获的当日本地日字符串（完成标记比对基准）
    @State private var todayDayString: String = ""
    @State private var playPlanEnabled: Bool = {
        UserDefaults.standard.object(forKey: Constants.UserDefaultsKeys.playPlanEnabled) as? Bool
            ?? Constants.UserDefaultsKeys.playPlanEnabledDefault
    }()
    @State private var playPlanAutoExitEnabled: Bool = SettingsManager.playPlanAutoExitEnabled()
    @State private var targetCount: Int = Constants.PlayPlanQueue.targetCountDefault
    /// 生成与重选共享的处理中状态；等待期间保留上次发布内容
    @State private var isProcessing = false
    /// 操作代际（生成/重选）：异步结果仍属于当前页面请求才允许发布
    @State private var actionEpoch = 0
    @State private var showOverwriteConfirm = false
    @State private var messageAlert: String? = nil
    /// 今日状态缓存：由重载管线整体发布，进入页面时以来自我的页的已算状态作为初值
    @State private var todayStatus: PlayPlanTodayStatus?

    init(initialTodayStatus: PlayPlanTodayStatus? = nil) {
        self.initialTodayStatus = initialTodayStatus
        _todayStatus = State(initialValue: initialTodayStatus)
    }

    private func scaled(_ value: CGFloat) -> CGFloat {
        Constants.DeviceScale.adaptiveSize(iPhone: value)
    }

    var body: some View {
        CustomZStack(alignment: .top) {
            List {
                headerSection

                if playPlanEnabled {
                    generateSection
                    groupSections
                }
            }
            .listStyle(.insetGrouped)
            .padding(.top, scaled(45))

            TopAndLeftSideNavigationBar(
                title: "播放计划",
                onSwipeBack: { dismiss() },
                leading: {
                    Button(action: { dismiss() }) {
                        Image(systemName: "chevron.left")
                            .font(Constants.Fonts.navAction)
                            .frame(width: scaled(20), height: scaled(20))
                            .foregroundStyle(.primary)
                    }
                }
            )
        }
        .navigationBarHidden(true)
        .onAppear {
            // 每次进入页面读取 Manager 最新偏好初始化
            playPlanEnabled = UserDefaults.standard.object(forKey: Constants.UserDefaultsKeys.playPlanEnabled) as? Bool
                ?? Constants.UserDefaultsKeys.playPlanEnabledDefault
            playPlanAutoExitEnabled = SettingsManager.playPlanAutoExitEnabled()
            targetCount = SessionRecordManager.playPlanQueueTargetCount()
            reloadDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playPlanSnapshotDidCommit)) { _ in
            reloadDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playPlanSnapshotDidClear)) { _ in
            // 快照被清除（总开关关闭）：回到未生成展示
            reloadDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.sessionMetadataDidUpdate)) { _ in
            // 元数据变化影响成员可用性与时长汇总
            reloadDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playHistoryDidUpdate)) { _ in
            // 统计变化影响已播次数展示
            reloadDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            // 本地日变化：完成标记比对基准随之更新
            reloadDisplay()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            reloadDisplay()
        }
        .alert("重新生成播放计划", isPresented: $showOverwriteConfirm) {
            Button("取消", role: .cancel) {}
            Button("重新生成") {
                startGeneration()
            }
        } message: {
            Text("重新生成将覆盖当前分组，确定继续吗？")
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { messageAlert != nil },
                set: { if !$0 { messageAlert = nil } }
            )
        ) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(messageAlert ?? "")
        }
    }

    // MARK: 页头配置

    private var headerSection: some View {
        Section {
            HStack {
                Text("播放计划")
                    .font(Constants.Fonts.body)
                    .foregroundStyle(.primary)
                Spacer()
                Toggle("", isOn: $playPlanEnabled)
                    .labelsHidden()
                    .accessibilityLabel(Text("播放计划总开关"))
                    .onChange(of: playPlanEnabled) { _, newValue in
                        UserDefaults.standard.set(newValue, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
                        if newValue {
                            reloadDisplay()
                        } else {
                            // 关闭即清空快照：重新开启后需再次生成计划
                            SessionRecordManager.clearPlayPlanSnapshot()
                        }
                    }
            }

            if playPlanEnabled {
                HStack {
                    Text("今日状态")
                        .font(Constants.Fonts.body)
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(todayStatusText)
                        .font(Constants.Fonts.body)
                        .foregroundStyle(todayStatusColor)
                        .multilineTextAlignment(.trailing)
                }

                HStack {
                    Text("播完后自动退出")
                        .font(Constants.Fonts.body)
                        .foregroundStyle(.primary)
                    Spacer()
                    Toggle("", isOn: $playPlanAutoExitEnabled)
                        .labelsHidden()
                        .accessibilityLabel(Text("播完后自动退出"))
                        .onChange(of: playPlanAutoExitEnabled) { _, newValue in
                            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaultsKeys.playPlanAutoExitEnabled)
                        }
                }

                Stepper(value: $targetCount, in: Constants.PlayPlanQueue.targetCountRange) {
                    HStack {
                        Text("补入目标本数")
                            .font(Constants.Fonts.body)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(targetCount) 本")
                            .font(Constants.Fonts.body)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: targetCount) { _, newValue in
                    // 经 setter 校验收口持久化；越界输入被 setter 忽略，用返回的有效值回写状态
                    targetCount = SessionRecordManager.setPlayPlanQueueTargetCount(newValue)
                }
            }
        } footer: {
            if !playPlanEnabled {
                Text("关闭后，首页将不再展示播放计划。")
            }
        }
    }

    // MARK: 生成入口

    private var generateSection: some View {
        Section {
            if isProcessing {
                HStack {
                    Spacer()
                    ProgressView()
                    Text("处理中")
                        .font(Constants.Fonts.body)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            } else {
                Button(action: handleGenerateTap) {
                    HStack {
                        Spacer()
                        Text("生成计划")
                            .font(Constants.Fonts.body)
                        Spacer()
                    }
                }
                .foregroundStyle(.blue)
            }
        } footer: {
            Text(generateFooterText)
        }
    }

    private var generateFooterText: String {
        Self.generationStatusText(snapshot: snapshot, isSnapshotInvalid: isSnapshotInvalid, timeZone: timeZone)
    }

    // MARK: 分组列表

    /// 展示分组：有快照用快照组；开关开启且未生成时用默认未播日期分组预览
    private var displayGroups: [PlayPlanSnapshotGroup] {
        if snapshot == nil, !isSnapshotInvalid, playPlanEnabled, !defaultGroups.isEmpty {
            return defaultGroups
        }
        return snapshot?.groups ?? []
    }

    private var groupSections: some View {
        ForEach(Array(displayGroups.enumerated()), id: \.offset) { groupOffset, group in
            Section {
                if group.members.isEmpty {
                    HStack {
                        Spacer()
                        Text("暂无已播候选")
                            .font(Constants.Fonts.body)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                } else {
                    ForEach(Array(group.members.enumerated()), id: \.offset) { memberOffset, member in
                        memberRow(member, groupIndex: groupOffset, memberIndex: memberOffset)
                    }
                }
            } header: {
                groupHeader(groupOffset, group: group)
            }
        }
    }

    private func groupHeader(_ groupIndex: Int, group: PlayPlanSnapshotGroup) -> some View {
        HStack(spacing: scaled(8)) {
            // 组序号胶囊：分组卡片的视觉锚点，各组样式一致
            Text(groupTitle(groupIndex))
                .font(Constants.Fonts.caption)
                .padding(EdgeInsets(top: scaled(3), leading: scaled(8), bottom: scaled(3), trailing: scaled(8)))
                .background(Color(.systemGray5))
                .foregroundStyle(Color.primary)
                .clipShape(Capsule())
            Spacer()
            // 仅展示时长信息；零时长时不渲染空文本
            let rightText = groupRightText(group)
            if !rightText.isEmpty {
                Text(rightText)
                    .font(Constants.Fonts.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func groupTitle(_ groupIndex: Int) -> String {
        "第 \(groupIndex + 1) 组"
    }

    /// 分组头右侧仅保留时长信息（计划日与纯已播提示已移除）
    private func groupRightText(_ group: PlayPlanSnapshotGroup) -> String {
        let minutes = groupDurationMinutes(group)
        return minutes > 0 ? "\(minutes) 分钟" : ""
    }

    private func memberRow(_ member: PlayPlanSnapshotMember, groupIndex: Int, memberIndex: Int) -> some View {
        let availability = SessionRecordManager.playPlanMemberAvailability(id: member.id, metadataMap: metadataMap)
        return HStack {
            Text(displayName(for: member))
                .font(Constants.Fonts.body)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
            Text(markerText(member, availability: availability))
                .font(Constants.Fonts.caption)
                .foregroundStyle(.secondary)
            if member.kind == .played {
                Button(action: {
                    reroll(groupIndex: groupIndex, memberIndex: memberIndex)
                }) {
                    Text("重选")
                        .font(Constants.Fonts.caption)
                }
                .disabled(isProcessing)
            }
        }
    }

    /// 成员标记：不可用优先展示已删除或失效；可用时按入组类型展示未播或已播次数

    /// 成员标记：不可用优先展示已删除或失效；可用时按入组类型展示未播或已播次数
    private func markerText(
        _ member: PlayPlanSnapshotMember,
        availability: PlayPlanMemberAvailability
    ) -> String {
        switch availability {
        case .deleted:
            return "已删除"
        case .invalidated:
            return "失效"
        case .available:
            guard member.kind == .played else { return "未播" }
            if let count = playStats[member.id]?.playCount, count > 0 {
                return "已播 · \(count) 次"
            }
            return "已播"
        }
    }

    // MARK: 今日状态派生

    private var todayStatusText: String {
        // 初值来自我的页已算好的状态；重载管线随数据变化整体更新，未派生前按未生成兜底
        todayStatus?.text ?? "未生成"
    }

    private var todayStatusColor: Color {
        // 当日已完成弱化展示，其余状态正常主色
        todayStatus == .completedToday ? .secondary : .primary
    }

    // MARK: 派生辅助

    /// 生成计划按钮下脚注文本派生：无效快照提示重新生成；无快照为默认分组模式；
    /// 有效快照展示生成时间（仅按钮生成/自动重生成刷新 generatedAt，完成升序/重选沿用原值）
    @MainActor
    static func generationStatusText(
        snapshot: PlayPlanSnapshot?,
        isSnapshotInvalid: Bool,
        timeZone: TimeZone
    ) -> String {
        if isSnapshotInvalid { return "快照无效，请重新生成" }
        guard let snapshot else { return "使用默认的未播日期分组(默认计划)" }
        let formatter = Self.generationDateFormatter
        formatter.timeZone = timeZone
        return "当前计划生成于\(formatter.string(from: snapshot.generatedAt))"
    }

    /// 生成时间格式化器：固定 POSIX/公历与 24 小时制格式，避免跟随系统 12 小时制；
    /// 主 actor 独占访问，每次调用前按传入时区重设
    @MainActor
    private static let generationDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyMMdd HH:mm"
        return formatter
    }()

    private func groupDurationMinutes(_ group: PlayPlanSnapshotGroup) -> Int {
        let total = group.members.reduce(TimeInterval(0)) {
            $0 + SessionRecordManager.effectiveAudioDuration($1.id, metadataMap: metadataMap)
        }
        return total > 0 ? Int((total + 59) / 60) : 0
    }

    /// 成员展示名：同名记录附加可区分的短 ID 后缀，避免固定后缀碰撞
    private func displayName(for member: PlayPlanSnapshotMember) -> String {
        let name = metadataMap[member.id]?.name ?? member.id
        return displayNameMap[member.id] ?? name
    }

    /// 同名记录的短 ID 映射（id 到附后缀展示名）；仅依赖分组与元数据映射，随重载整体计算
    private static func memberDisplayNames(
        groups: [PlayPlanSnapshotGroup],
        metadataMap: [String: SessionRecordMetadata]
    ) -> [String: String] {
        guard !groups.isEmpty else { return [:] }
        var idsByName: [String: [String]] = [:]
        for member in groups.flatMap({ $0.members }) {
            let name = metadataMap[member.id]?.name ?? member.id
            var ids = idsByName[name] ?? []
            if !ids.contains(member.id) {
                ids.append(member.id)
            }
            idsByName[name] = ids
        }

        var result: [String: String] = [:]
        for (name, ids) in idsByName where ids.count > 1 {
            for (id, suffix) in zip(ids, disambiguatedSuffixes(for: ids)) {
                result[id] = "\(name)（\(suffix)）"
            }
        }
        return result
    }

    /// 同名组内生成两两可区分的短 ID：从 6 位起逐位加长直至唯一
    private static func disambiguatedSuffixes(for ids: [String]) -> [String] {
        var length = 6
        var suffixes = ids.map { String($0.suffix(length)) }
        let maxLength = (ids.map(\.count).max() ?? length)
        while Set(suffixes).count < suffixes.count, length < maxLength {
            length += 1
            suffixes = ids.map { String($0.suffix(length)) }
        }
        return suffixes
    }

    // MARK: 刷新

    /// 被动重载：读取持久化快照与全库元数据、统计后整体发布；旧回调不覆盖新请求
    /// 发布前不清空现有内容，等待期间保留上次发布内容
    private func reloadDisplay() {
        // 快照与展示数据均为成员级小体量读取（组数与 N 均有上限），
        // 主线程同步加载消除进入页面的懒加载空白；生成/重选的全库扫描仍走后台
        var loadedSnapshot: PlayPlanSnapshot? = nil
        var invalid = false
        switch SessionRecordManager.loadPlayPlanSnapshot() {
        case .missing:
            break
        case .valid(let valid):
            loadedSnapshot = valid
        case .invalid:
            invalid = true
        }

        let memberIds = (loadedSnapshot?.groups ?? []).flatMap { $0.members.map(\.id) }
        let displayData = SessionRecordManager.shared.loadPlayPlanMemberDisplayData(memberIds: memberIds)
        let displayNames = Self.memberDisplayNames(
            groups: loadedSnapshot?.groups ?? [],
            metadataMap: displayData.metadataMap
        )

        snapshot = loadedSnapshot
        isSnapshotInvalid = invalid
        metadataMap = displayData.metadataMap
        playStats = displayData.statsMap
        displayNameMap = displayNames
        let today = SessionRecordManager.playPlanDayString(for: Date(), calendar: .current)
        todayDayString = today
        // 今日状态随重载整体发布：与快照/元数据同源同步，避免逐帧动态计算
        todayStatus = PlayPlanTodayStatus.derive(
            snapshot: loadedSnapshot,
            isSnapshotInvalid: invalid,
            metadataMap: displayData.metadataMap,
            todayDayString: today
        )

        // 开关开启且未生成快照：后台合成默认未播日期分组预览（全库扫描保留后台线程）
        if playPlanEnabled, loadedSnapshot == nil, !invalid {
            defaultPreviewEpoch += 1
            let epoch = defaultPreviewEpoch
            DispatchQueue.global(qos: .userInitiated).async {
                let metadata = SessionRecordManager.shared.loadPlayPlanMetadata(caller: "PlayPlanView.默认分组预览")
                let statsMap = SessionRecordManager.shared.loadPlayStats(sessionIds: metadata.map(\.id))
                let groups = SessionRecordManager.buildDefaultUnreadDateGroups(
                    metadata: metadata, statsMap: statsMap, calendar: .current
                )
                let map = SessionRecordManager.playPlanMetadataMap(from: metadata)
                let names = Self.memberDisplayNames(groups: groups, metadataMap: map)
                Task { @MainActor in
                    // 过期预览或状态已变化（已生成/已失效/开关关闭）时不发布
                    guard epoch == self.defaultPreviewEpoch,
                          self.playPlanEnabled, self.snapshot == nil, !self.isSnapshotInvalid else { return }
                    self.defaultGroups = groups
                    self.metadataMap = map
                    self.playStats = statsMap
                    self.displayNameMap = names
                    // 今日状态与默认分组同代际发布：第 1 组口径与快照派生一致（预计 X 分钟）
                    self.todayStatus = PlayPlanTodayStatus.deriveFromDefaultGroups(groups: groups, metadataMap: map)
                }
            }
        } else {
            defaultPreviewEpoch += 1
            defaultGroups = []
        }
    }

    // MARK: 生成与重选

    /// 生成入口：已有有效快照时先确认覆盖，取消保持原值
    private func handleGenerateTap() {
        guard snapshot != nil else {
            startGeneration()
            return
        }
        showOverwriteConfirm = true
    }

    /// 生成开始捕获 N；后台读取期间 Stepper 变化只供下次请求
    private func startGeneration() {
        let capturedTargetCount = SessionRecordManager.playPlanQueueTargetCount()
        actionEpoch += 1
        let epoch = actionEpoch
        isProcessing = true

        DispatchQueue.global(qos: .userInitiated).async {
            let metadata = SessionRecordManager.shared.loadPlayPlanMetadata(caller: "PlayPlanView.生成计划")
            let statsMap = SessionRecordManager.shared.loadPlayStats(sessionIds: Array(Set(metadata.map(\.id))))
            Task { @MainActor in
                // 迟到回调：结果已不属于当前页面请求，不发布也不清除新请求的处理中状态
                guard epoch == self.actionEpoch else { return }
                self.isProcessing = false
                guard SessionRecordManager.generatePlayPlanSnapshot(
                    metadata: metadata,
                    statsMap: statsMap,
                    targetCount: capturedTargetCount,
                    calendar: .current
                ) != nil else {
                    self.messageAlert = "生成失败，请重试"
                    return
                }
                // 提交通知会触发被动重载；此处无需额外发布
            }
        }
    }

    /// 重选指定已播位置：入口捕获修订与原 ID，按结果分别处理无替换、过期刷新与保存错误
    private func reroll(groupIndex: Int, memberIndex: Int) {
        guard let snapshot, !isProcessing,
              snapshot.groups.indices.contains(groupIndex),
              snapshot.groups[groupIndex].members.indices.contains(memberIndex) else { return }
        let expectedRevision = snapshot.revision
        let expectedMemberId = snapshot.groups[groupIndex].members[memberIndex].id

        actionEpoch += 1
        let epoch = actionEpoch
        isProcessing = true

        DispatchQueue.global(qos: .userInitiated).async {
            let metadata = SessionRecordManager.shared.loadPlayPlanMetadata(caller: "PlayPlanView.重选")
            let statsMap = SessionRecordManager.shared.loadPlayStats(sessionIds: Array(Set(metadata.map(\.id))))
            Task { @MainActor in
                guard epoch == self.actionEpoch else { return }
                self.isProcessing = false
                let result = SessionRecordManager.rerollPlayPlanSnapshotMember(
                    groupIndex: groupIndex,
                    memberIndex: memberIndex,
                    expectedRevision: expectedRevision,
                    expectedMemberId: expectedMemberId,
                    metadata: metadata,
                    statsMap: statsMap
                )
                switch result {
                case .committed:
                    // 提交通知会触发被动重载，保持最新发布内容
                    break
                case .noReplacement:
                    self.messageAlert = "暂无可替换的已播记录"
                case .stale:
                    // 过期不视为错误：刷新最新快照
                    self.reloadDisplay()
                case .saveFailed:
                    self.messageAlert = "保存失败，请重试"
                }
            }
        }
    }
}

#Preview {
    PlayPlanView()
}

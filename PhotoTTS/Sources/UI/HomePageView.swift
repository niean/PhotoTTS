import SwiftUI
import os.log

/// 首页子页面播放用
private struct PlayFromHomeItem: Identifiable, Hashable {
    let id: String
    let queueRecordIds: [String]
    let isPlanQueue: Bool
}

enum HomePagePlayPlanHelper {
    static func hasVisiblePlayStatsChange(
        visibleItems: [SessionRecordMetadata],
        currentStatsMap: [String: PlayStatInfo],
        latestStatsMap: [String: PlayStatInfo]
    ) -> Bool {
        visibleItems.contains { metadata in
            let current = currentStatsMap[metadata.id]
            let latest = latestStatsMap[metadata.id]
            return current?.playCount != latest?.playCount || current?.lastPlayedAt != latest?.lastPlayedAt
        }
    }

    // MARK: - 播放计划快照派生（T2）

    /// 首次加载修订种子化规则：计划开启且快照有效时返回快照修订，否则 nil
    /// loadBatch 捕获块在主线程调用并把结果同步到视图状态，使发布门禁的"捕获态 == 当前态"在首批即可成立
    static func seededPlanRevision(playPlanEnabled: Bool, snapshot: PlayPlanSnapshot?) -> String? {
        guard playPlanEnabled, let snapshot else { return nil }
        return snapshot.revision
    }

    /// 首页计划派生结果：置前、隐藏与当日可播状态
    struct HomePlanDerivation: Equatable {
        /// 计划置前是否生效（列表模式 + 开关开启 + 有效快照 + 当日未完成）
        let isPlanActive: Bool
        /// 置前的第 1 组可用成员 ID（快照组内顺序，按 ID 去重）
        let pinnedIds: [String]
        /// 需要完全隐藏的来源 ID（后续组未播成员；当日完成后含全部组未播成员）
        let hiddenIds: Set<String>

        /// 无计划影响的基础展示
        static let empty = HomePlanDerivation(isPlanActive: false, pinnedIds: [], hiddenIds: [])
    }

    /// 从快照派生首页可见性：搜索与筛选先于置前应用，置前只影响顺序
    /// 完成当日（completedDay == 本地日）不置前，且当前快照所有组（含刚升位的第 1 组）的未播来源 ID 继续隐藏
    /// - Parameters:
    ///   - sortMode: 首页排序模式；系列模式不参与计划
    ///   - playPlanEnabled: 播放计划开关
    ///   - snapshot: 持久化快照（nil 或无效载荷按无快照处理，沿用基础展示）
    ///   - memberAvailability: 成员 ID 到当前可用性的映射（重复 ID 共享同一判定）
    ///   - todayDayString: 当日本地日字符串（yyyy-MM-dd）
    static func deriveHomePlanVisibility(
        sortMode: HomeSessionSortMode,
        playPlanEnabled: Bool,
        snapshot: PlayPlanSnapshot?,
        memberAvailability: [String: PlayPlanMemberAvailability],
        todayDayString: String
    ) -> HomePlanDerivation {
        guard playPlanEnabled, sortMode == .list, let snapshot else {
            return .empty
        }
        let isCompletedToday = snapshot.completedDay == todayDayString
        var pinnedIds: [String] = []
        if !isCompletedToday {
            // 第 1 组可用成员按快照存储顺序置前（含已播补入位），重复 ID 只保留首个位置
            for member in snapshot.groups.first?.members ?? []
            where memberAvailability[member.id] == .available && !pinnedIds.contains(member.id) {
                pinnedIds.append(member.id)
            }
        }
        // 隐藏口径：完成当日隐藏全部组未播来源；否则仅隐藏第 2 组及以后的未播来源；
        // 已置前 ID 不参与隐藏（重复 ID 只显示一张卡，位于置前位置）
        let pinnedSet = Set(pinnedIds)
        var hiddenIds = Set<String>()
        let groupsToHide = isCompletedToday ? snapshot.groups : Array(snapshot.groups.dropFirst())
        for group in groupsToHide {
            for member in group.members where member.kind == .unplayed && !pinnedSet.contains(member.id) {
                hiddenIds.insert(member.id)
            }
        }
        return HomePlanDerivation(
            isPlanActive: !isCompletedToday,
            pinnedIds: pinnedIds,
            hiddenIds: hiddenIds
        )
    }

    /// 无有效快照时的默认未读日期分组派生：模拟计划展示口径
    /// 未读（无正数播放统计）按 namePrefixDate 本地日从老到新分组，
    /// 最老日期组置前（组内维持输入顺序，即 .list 排序口径），其余日期组的未读完全隐藏；
    /// 已播与其它记录维持基础展示
    /// - Parameters:
    ///   - filteredItems: 筛选排序后的首页记录（已完成、非未命名）
    ///   - playStats: 上述记录的播放统计（缺 ID 代表无播放事件）
    /// - Returns: 派生结果；无未读记录时返回基础展示
    static func deriveDefaultPlanVisibility(
        filteredItems: [SessionRecordMetadata],
        playStats: [String: PlayStatInfo]
    ) -> HomePlanDerivation {
        var unreadByDay: [Date: [SessionRecordMetadata]] = [:]
        for item in filteredItems where (playStats[item.id]?.playCount ?? 0) == 0 {
            let dayStart = Calendar.current.startOfDay(for: item.namePrefixDate)
            unreadByDay[dayStart, default: []].append(item)
        }
        guard !unreadByDay.isEmpty else {
            return .empty
        }
        let sortedDays = unreadByDay.keys.sorted()
        // 第 1 组 = 最老未读日期的未读记录，置前顺序与计划页组内顺序一致
        let pinnedIds = (unreadByDay[sortedDays[0]] ?? []).map(\.id)
        let pinnedSet = Set(pinnedIds)
        // 第 2 组及以后的未读完全隐藏（与有快照时的隐藏口径一致）
        var hiddenIds = Set<String>()
        for day in sortedDays.dropFirst() {
            for item in unreadByDay[day] ?? [] where !pinnedSet.contains(item.id) {
                hiddenIds.insert(item.id)
            }
        }
        return HomePlanDerivation(isPlanActive: true, pinnedIds: pinnedIds, hiddenIds: hiddenIds)
    }

    /// 应用派生结果：先移除隐藏来源，再把置前 ID 提到筛选结果最前，其余记录维持基础相对顺序
    /// 置前 ID 未通过当前筛选（不在输入列表中）时自然隐藏，不产生卡片
    static func applyingPlanOrdering(
        to filteredItems: [SessionRecordMetadata],
        derivation: HomePlanDerivation
    ) -> [SessionRecordMetadata] {
        var remaining = filteredItems.filter { !derivation.hiddenIds.contains($0.id) }
        guard derivation.isPlanActive, !derivation.pinnedIds.isEmpty else {
            return remaining
        }
        var pinnedItems: [SessionRecordMetadata] = []
        var pinnedConsumed = Set<String>()
        for id in derivation.pinnedIds where !pinnedConsumed.contains(id) {
            guard let index = remaining.firstIndex(where: { $0.id == id }) else { continue }
            pinnedItems.append(remaining.remove(at: index))
            pinnedConsumed.insert(id)
        }
        return pinnedItems + remaining
    }

    /// 快照成员可用性映射：按位置逐成员解析（重复 ID 共享同一可用性判定）
    static func playPlanAvailability(
        for snapshot: PlayPlanSnapshot?,
        metadataMap: [String: SessionRecordMetadata]
    ) -> [String: PlayPlanMemberAvailability] {
        guard let snapshot else { return [:] }
        var availability: [String: PlayPlanMemberAvailability] = [:]
        for member in snapshot.groups.flatMap({ $0.members }) where availability[member.id] == nil {
            availability[member.id] = SessionRecordManager.playPlanMemberAvailability(id: member.id, metadataMap: metadataMap)
        }
        return availability
    }

    /// 首页后台批次发布前核对：请求代际、筛选、开关、快照修订与本地日全部未变才允许发布
    /// 过期回调既不覆盖结果，也不清除新请求的加载状态
    static func isBatchResultCurrent(
        generation: Int,
        currentGeneration: Int,
        keyword: String,
        currentKeyword: String,
        seriesFilter: String?,
        currentSeriesFilter: String?,
        readStatusFilter: SessionReadStatusFilter?,
        currentReadStatusFilter: SessionReadStatusFilter?,
        playPlanEnabled: Bool,
        currentPlayPlanEnabled: Bool,
        snapshotRevision: String?,
        currentSnapshotRevision: String?,
        capturedDayString: String,
        currentDayString: String
    ) -> Bool {
        generation == currentGeneration
            && keyword == currentKeyword
            && seriesFilter == currentSeriesFilter
            && readStatusFilter == currentReadStatusFilter
            && playPlanEnabled == currentPlayPlanEnabled
            && snapshotRevision == currentSnapshotRevision
            && capturedDayString == currentDayString
    }

    /// 从快照第 1 组构建点击队列：从所点 ID 首次出现位置取组内后缀，
    /// 按位置跳过当前不可用成员并保留重复；首项不是所点 ID（含所点记录已失效）时由调用方回退普通单本
    static func buildHomePlanQueue(
        clickedId: String,
        snapshot: PlayPlanSnapshot,
        memberAvailability: [String: PlayPlanMemberAvailability]
    ) -> [String] {
        guard let members = snapshot.groups.first?.members,
              let startIndex = members.firstIndex(where: { $0.id == clickedId }) else {
            return []
        }
        return members[startIndex...].compactMap { member in
            memberAvailability[member.id] == .available ? member.id : nil
        }
    }
}

/// 首页播放计划准备请求令牌（UUID 生成，不用对象地址，避免地址复用陷阱）
struct PlanPlaybackRequestToken: Equatable {
    let rawValue: UUID
}

/// 首页播放计划准备请求协调器
/// 任意时刻最多一个未消费请求持有播放互斥；取消返回该请求是否仍持有未消费令牌，调用方据此释放互斥
struct PlanPlaybackRequestCoordinator {
    private var activeToken: PlanPlaybackRequestToken? = nil

    /// 当前未消费请求的令牌；无请求时为 nil
    var currentToken: PlanPlaybackRequestToken? { activeToken }

    /// 开始新的准备请求（调用方先取得播放互斥），返回新令牌
    mutating func beginRequest() -> PlanPlaybackRequestToken {
        let token = PlanPlaybackRequestToken(rawValue: UUID())
        activeToken = token
        return token
    }

    /// 令牌是否为当前未消费请求；迟到回调据此决定是否发布结果
    func isCurrent(_ token: PlanPlaybackRequestToken) -> Bool {
        activeToken == token
    }

    /// 发布播放器前消费令牌，互斥自此交给播放器 onDismiss 释放；仅当前未消费令牌可消费
    @discardableResult
    mutating func consume(_ token: PlanPlaybackRequestToken) -> Bool {
        guard isCurrent(token) else { return false }
        activeToken = nil
        return true
    }

    /// 取消指定请求；返回该请求是否仍持有未消费令牌（true 时调用方需释放互斥）
    @discardableResult
    mutating func cancel(_ token: PlanPlaybackRequestToken) -> Bool {
        guard isCurrent(token) else { return false }
        activeToken = nil
        return true
    }
}

// MARK: - 首页
struct HomePageView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var bgMakeManager = BackgroundMakeManager.shared

    @State private var sessionToPlayFromHome: PlayFromHomeItem? = nil
    @State private var pagedMetadataList: [SessionRecordMetadata] = []
    @State private var totalCount: Int = 0
    @State private var loadedPageCount: Int = 0
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var searchText: String = ""
    @State private var playStatsMap: [String: PlayStatInfo] = [:]
    @State private var selectedSeries: String? = nil  // nil 表示不限
    @State private var selectedReadStatus: SessionReadStatusFilter? = nil  // nil 表示不限
    @State private var seriesOptions: [String] = []   // 所有系列选项
    /// 播放计划派生结果：置前、隐藏与当日可播状态（随批次发布整体更新）
    @State private var planDerivation = HomePagePlayPlanHelper.HomePlanDerivation.empty
    /// 当前已应用派生的快照修订；后台批次发布前据此核对快照修订
    @State private var planRevision: String? = nil
    /// 批次请求代际：旧回调不覆盖新请求的结果与加载状态
    @State private var loadGeneration = 0
    /// 播放计划准备请求协调器：跟踪未呈现请求的令牌与互斥归属
    @State private var planRequestCoordinator = PlanPlaybackRequestCoordinator()

    /// 严格读取播放计划开关（缺键用默认值）
    private func readPlayPlanEnabled() -> Bool {
        UserDefaults.standard.object(forKey: Constants.UserDefaultsKeys.playPlanEnabled) as? Bool
            ?? Constants.UserDefaultsKeys.playPlanEnabledDefault
    }

    private func scaled(_ value: CGFloat) -> CGFloat {
        Constants.DeviceScale.adaptiveSize(iPhone: value)
    }

    /// iPhone 2 列, iPad 4 列
    private var columns: [GridItem] {
        let count = UIDevice.current.userInterfaceIdiom == .pad ? Constants.HomeCard.iPadColumns : Constants.HomeCard.iPhoneColumns
        return Array(repeating: GridItem(.flexible(), spacing: scaled(Constants.HomeCard.gridSpacing)), count: count)
    }

    private var hasMoreItems: Bool {
        pagedMetadataList.count < totalCount
    }

    var body: some View {
        CustomZStack(alignment: .top) {
            VStack(spacing: 0) {
                if isLoading {
                    Spacer()
                    ProgressView("加载中...")
                        .scaleEffect(scaled(1.0))
                    Spacer()
                } else if totalCount == 0
                    && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && selectedSeries == nil
                    && selectedReadStatus == nil {
                    Spacer()
                    VStack(spacing: scaled(20)) {
                        Image(systemName: "book.closed")
                            .font(Constants.Fonts.emptyStateIcon)
                            .foregroundColor(.gray)
                        Text("暂无会话记录")
                            .font(Constants.Fonts.navTitle)
                            .foregroundColor(.secondary)
                        Text("在管理页制作绘本后即可播放")
                            .font(Constants.Fonts.recordMeta)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                } else {
                    ScrollViewReader { scrollProxy in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                // 搜索栏（默认被顶导遮盖，下拉出现）
                                searchBar
                                    .padding(.horizontal, scaled(Constants.HomeCard.gridHorizontalPadding))
                                    .padding(.top, scaled(8))
                                    .padding(.bottom, scaled(4))
                                    .id(Constants.UI.searchBarRowId)

                                // 搜索栏与卡片之间的锚点（滚动隐藏搜索栏时定位于此，保留顶部间距）
                                Color.clear
                                    .frame(height: scaled(6))
                                    .id("cardTopAnchor")

                                if pagedMetadataList.isEmpty {
                                    // 搜索无结果
                                    VStack(spacing: scaled(12)) {
                                        Image(systemName: "magnifyingglass")
                                            .font(Constants.Fonts.searchEmptyIcon)
                                            .foregroundColor(.gray)
                                        Text(Constants.UI.searchNoResult)
                                            .font(Constants.Fonts.searchNoResult)
                                            .foregroundColor(.secondary)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, scaled(40))
                                } else {
                                    // 卡片网格
                                    LazyVGrid(columns: columns, spacing: scaled(Constants.HomeCard.gridSpacing)) {
                                        ForEach(pagedMetadataList) { metadata in
                                            SessionRecordCard(
                                                metadata: metadata,
                                                makeProgress: makeProgress(for: metadata),
                                                playStats: playStatsMap[metadata.id],
                                                isTodo: planDerivation.pinnedIds.contains(metadata.id),
                                                onTap: { loadAndPlay(metadata.id) }
                                            )
                                            .onAppear {
                                                loadNextBatchIfNeeded(currentItem: metadata)
                                            }
                                        }
                                    }
                                    .padding(.horizontal, scaled(Constants.HomeCard.gridHorizontalPadding))
                                    .padding(.top, scaled(8))

                                    if isLoadingMore {
                                        ProgressView()
                                            .frame(maxWidth: .infinity, minHeight: scaled(Constants.Pagination.controlHeight))
                                            .padding(.top, scaled(8))
                                    }
                                }
                            }
                            .frame(minHeight: UIScreen.main.bounds.height, alignment: .top)
                            .background(Color(.systemBackground))
                        }
                        .onAppear {
                            scrollToHideSearchBar(proxy: scrollProxy)
                        }
                    }
                }
            }
            .padding(.top, scaled(45))

            // 顶导
            TopAndLeftSideNavigationBar(title: "首页")
        }
        .fullScreenCover(item: $sessionToPlayFromHome) { item in
            PlayView(recordId: item.id, queueRecordIds: item.queueRecordIds, onDismiss: {
                sessionToPlayFromHome = nil
                appState.isPlayViewActive = false
            }, isPlanQueue: item.isPlanQueue)
        }
        .navigationBarHidden(true)
        .onAppear {
            if !applyStartupPreloadIfAvailable() {
                refreshFirstBatch()
                loadSeriesOptions()
            }
        }
        .onDisappear {
            handleHomeDisappear()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.sessionsDidImport)) { _ in
            refreshFirstBatch()
            loadSeriesOptions()
        }
        .onChange(of: appState.tab0ReselectTrigger) {
            guard loadedPageCount > 1 else { return }
            refreshFirstBatch()
        }
        .onChange(of: searchText) {
            // 清空时自动刷新回原列表
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                refreshFirstBatch()
            }
        }
        .onChange(of: selectedSeries) {
            refreshFirstBatch()
        }
        .onChange(of: selectedReadStatus) {
            refreshFirstBatch()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playHistoryDidUpdate)) { _ in
            handlePlayHistoryUpdate()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.sessionMetadataDidUpdate)) { _ in
            handleSessionMetadataUpdate()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playPlanSnapshotDidCommit)) { notification in
            handlePlanSnapshotCommit(notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playPlanSnapshotDidClear)) { _ in
            handlePlanSnapshotClear()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            // 本地日变化（午夜/时区）：只重新派生，不写快照
            refreshFirstBatch()
        }
    }

    // MARK: - Subviews

    private var searchBar: some View {
        SessionSearchBar(
            searchText: $searchText,
            selectedSeries: $selectedSeries,
            selectedReadStatus: $selectedReadStatus,
            seriesOptions: seriesOptions,
            onSearchSubmit: {
                refreshFirstBatch()
            }
        )
    }

    // MARK: - Helpers

    private func makeProgress(for metadata: SessionRecordMetadata) -> Float? {
        // 多任务并发下按 sessionId 精准定位任务进度
        guard metadata.isMaking,
              let task = bgMakeManager.task(for: metadata.id),
              !task.isCompleted else { return nil }
        return task.progress
    }

    private func loadAndPlay(_ id: String) {
        guard !appState.isPlayViewActive else {
            os.Logger.audioPlayer.warning("播放互斥: 已有播放中，拒绝首页触发播放 sessionId=\(id)")
            return
        }
        appState.isPlayViewActive = true

        // 点击门禁：列表模式 + 开关开启 + 当日未完成 + 所点 ID 在位次第 1 组（派生置前集合）
        guard planDerivation.isPlanActive,
              readPlayPlanEnabled(),
              planDerivation.pinnedIds.contains(id) else {
            // 非计划内点击（含后续组已播成员与非成员）：普通单条播放，同步发布，不扫描全库
            sessionToPlayFromHome = PlayFromHomeItem(id: id, queueRecordIds: [id], isPlanQueue: false)
            return
        }

        beginPlanPlayback(for: id)
    }

    /// 发起播放计划队列准备请求：捕获所点 ID 与快照修订，后台只读成员当前元数据（不读全库统计），主线程复核后发布
    private func beginPlanPlayback(for id: String) {
        // 首屏刷新期间列表尚未与筛选上下文对应，回退普通单条；修订缺失（派生未就绪）同样回退
        guard !isLoading,
              pagedMetadataList.contains(where: { $0.id == id }),
              let capturedRevision = planRevision else {
            sessionToPlayFromHome = PlayFromHomeItem(id: id, queueRecordIds: [id], isPlanQueue: false)
            return
        }

        let token = planRequestCoordinator.beginRequest()
        let capturedDayString = SessionRecordManager.playPlanDayString(for: Date(), calendar: .current)

        // 后台阶段：仅读取成员与所点记录的当前元数据
        DispatchQueue.global(qos: .userInitiated).async {
            let metadata = SessionRecordManager.shared.loadPlayPlanMetadata(caller: "HomePageView.播放计划准备")
            let metadataMap = SessionRecordManager.playPlanMetadataMap(from: metadata)
            Task { @MainActor in
                self.finishPlanPlayback(
                    token: token,
                    clickedId: id,
                    capturedRevision: capturedRevision,
                    capturedDayString: capturedDayString,
                    metadataMap: metadataMap
                )
            }
        }
    }

    /// 主线程复核并发布计划队列；令牌失效的迟到回调不发布、不释放互斥
    /// 复核：请求仍持有互斥、首页 Tab/呈现状态、开关、模式（固定 .list）、快照修订与当日配额
    @MainActor
    private func finishPlanPlayback(
        token: PlanPlaybackRequestToken,
        clickedId: String,
        capturedRevision: String,
        capturedDayString: String,
        metadataMap: [String: SessionRecordMetadata]
    ) {
        // 迟到回调：请求已被取消或被新请求取代，不发布结果，也不释放新请求持有的互斥
        guard planRequestCoordinator.isCurrent(token) else { return }

        // 首页仍可呈现：当前在首页 Tab、无全屏页接管、互斥仍由本请求持有
        guard appState.selectedTab == 0,
              appState.fullScreenKind == nil,
              appState.isPlayViewActive else {
            // 离开页面或呈现被接管：丢弃结果不打开播放器，释放本请求持有的互斥
            if planRequestCoordinator.cancel(token) {
                appState.isPlayViewActive = false
            }
            return
        }

        // 上下文失效但可呈现时走与普通点击相同的单本路径；所点记录失效沿用 PlayView 既有加载失败提示与退出释放路径
        var queue: [String] = [clickedId]
        var isPlanQueue = false
        // 复核开关、快照修订与当日配额；准备期间跨日或快照当日已完成时回退普通单本
        let currentDayString = SessionRecordManager.playPlanDayString(for: Date(), calendar: .current)
        if readPlayPlanEnabled(),
           case .valid(let snapshot) = SessionRecordManager.loadPlayPlanSnapshot(),
           snapshot.revision == capturedRevision,
           capturedDayString == currentDayString,
           snapshot.completedDay != currentDayString {
            // 从所点 ID 首次出现处取第 1 组后缀；首项仍是所点 ID 才发计划队列（包括单项）
            let memberAvailability = HomePagePlayPlanHelper.playPlanAvailability(
                for: snapshot,
                metadataMap: metadataMap
            )
            let built = HomePagePlayPlanHelper.buildHomePlanQueue(
                clickedId: clickedId,
                snapshot: snapshot,
                memberAvailability: memberAvailability
            )
            if let first = built.first, first == clickedId {
                queue = built
                isPlanQueue = true
            }
        }

        // 发布前消费令牌，互斥自此交给现有 PlayView onDismiss 释放路径；队列发布后固定，不因快照升序改变
        _ = planRequestCoordinator.consume(token)
        sessionToPlayFromHome = PlayFromHomeItem(id: clickedId, queueRecordIds: queue, isPlanQueue: isPlanQueue)
    }

    /// 离开首页：取消尚未呈现的计划准备请求，仅释放仍由本页持有的互斥
    private func handleHomeDisappear() {
        guard let token = planRequestCoordinator.currentToken,
              planRequestCoordinator.cancel(token) else { return }
        os.Logger.audioPlayer.info("首页离开: 取消未呈现的播放计划准备请求并释放播放互斥")
        appState.isPlayViewActive = false
    }

    private func loadSeriesOptions() {
        DispatchQueue.global(qos: .userInitiated).async {
            let allMetadata = SessionRecordManager.shared.getAllSessionMetadata(
                excludeUnnamed: true,
                caller: "首页系列选项"
            )
            let uncategorized = Constants.GroupDisplay.uncategorizedLabel
            let seriesSet = Set(allMetadata.map { $0.seriesName })
                .filter { $0 != uncategorized }
            let sortedSeries = Array(seriesSet).sorted { $0.localizedCompare($1) == .orderedAscending }
            DispatchQueue.main.async {
                self.seriesOptions = sortedSeries
            }
        }
    }

    private func applyStartupPreloadIfAvailable() -> Bool {
        let playPlanEnabled = readPlayPlanEnabled()
        guard !playPlanEnabled else {
            _ = appState.consumeHomePageStartupPreloadSnapshot()
            return false
        }

        guard loadedPageCount == 0,
              searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              selectedSeries == nil,
              selectedReadStatus == nil,
              let snapshot = appState.consumeHomePageStartupPreloadSnapshot() else {
            return false
        }

        // 启动预载仅在播放计划关闭时使用，基础展示与后续批次可见性口径一致
        pagedMetadataList = snapshot.items
        totalCount = snapshot.totalCount
        playStatsMap = snapshot.playStatsMap
        seriesOptions = snapshot.seriesOptions
        loadedPageCount = snapshot.items.isEmpty ? 0 : 1
        planDerivation = .empty
        planRevision = nil
        isLoading = false
        isLoadingMore = false
        return true
    }

    private func refreshFirstBatch() {
        loadBatch(page: 1, append: false)
    }

    /// 快照提交通知：记录最新修订并重新派生顺序、分页与统计（变化不局限于可见页）
    private func handlePlanSnapshotCommit(_ notification: Notification) {
        guard let revision = notification.userInfo?["revision"] as? String else { return }
        planRevision = revision
        refreshFirstBatch()
    }

    /// 快照清除通知（总开关关闭）：清空修订代际并按基础展示重新派生
    private func handlePlanSnapshotClear() {
        planRevision = nil
        refreshFirstBatch()
    }

    private func handlePlayHistoryUpdate() {
        let visibleItems = pagedMetadataList
        guard !visibleItems.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let latestStatsMap = SessionRecordManager.shared.loadPlayStats(sessionIds: visibleItems.map(\.id))
            DispatchQueue.main.async {
                guard visibleItems.map(\.id) == self.pagedMetadataList.map(\.id) else { return }
                guard HomePagePlayPlanHelper.hasVisiblePlayStatsChange(
                    visibleItems: visibleItems,
                    currentStatsMap: self.playStatsMap,
                    latestStatsMap: latestStatsMap
                ) else { return }
                // 实时统计只刷新展示；顺序与可见性由快照派生，完成升序经快照提交通知触发
                for item in visibleItems {
                    if let stat = latestStatsMap[item.id] {
                        self.playStatsMap[item.id] = stat
                    } else {
                        // 统计重置（历史导入/清空）时清除已消失的计数
                        self.playStatsMap.removeValue(forKey: item.id)
                    }
                }
            }
        }
    }

    private func handleSessionMetadataUpdate() {
        loadSeriesOptions()
        // 元数据变化影响成员可用性与可见性，不局限于可见页
        refreshFirstBatch()
    }

    private func loadNextBatchIfNeeded(currentItem: SessionRecordMetadata) {
        guard currentItem.id == pagedMetadataList.last?.id,
              hasMoreItems,
              !isLoading,
              !isLoadingMore else {
            return
        }
        loadBatch(page: loadedPageCount + 1, append: true)
    }

    private func loadBatch(page: Int, append: Bool) {
        if append {
            isLoadingMore = true
        } else {
            isLoading = true
            isLoadingMore = false
        }

        let generation = loadGeneration + 1
        loadGeneration = generation

        let pageSize = Constants.Pagination.pageSize
        let keyword = searchText
        let series = selectedSeries
        let readStatus = selectedReadStatus
        let requestedSortMode: HomeSessionSortMode = .list
        let isPlanEnabled = readPlayPlanEnabled()
        // 主线程捕获快照与本地日：后台期间任一变化都使本批结果过期；无效载荷按无快照处理
        var planSnapshot: PlayPlanSnapshot? = nil
        if isPlanEnabled,
           case .valid(let validSnapshot) = SessionRecordManager.loadPlayPlanSnapshot() {
            planSnapshot = validSnapshot
        }
        let capturedRevision = planSnapshot?.revision
        let capturedDayString = SessionRecordManager.playPlanDayString(for: Date(), calendar: .current)
        // 捕获时同步视图修订状态：否则首次加载时门禁比较"捕获修订 vs nil"永远失败，isLoading 无法清除（首页卡加载中）
        // 快照中途变更仍受保护：提交通知会更新 planRevision 并触发新一代加载，旧回调被代际核对拒绝
        planRevision = HomePagePlayPlanHelper.seededPlanRevision(playPlanEnabled: isPlanEnabled, snapshot: planSnapshot)

        DispatchQueue.global(qos: .userInitiated).async {
            // 派生输入：全库元数据可用性；筛选结果在分页前应用派生（置前与隐藏），首批、追加页共享口径
            // 无有效快照时派生走默认未读日期分组，不需要成员可用性，跳过全库元数据扫描
            let planMetadata = (isPlanEnabled && planSnapshot != nil)
                ? SessionRecordManager.shared.loadPlayPlanMetadata(caller: "首页计划派生")
                : []
            let filteredItems = SessionRecordManager.shared.getFilteredSessionMetadata(
                searchKeyword: keyword,
                seriesFilter: series,
                readStatusFilter: readStatus,
                completedOnly: true,
                excludeUnnamed: true,
                sortMode: requestedSortMode,
                caller: "首页卡片"
            )
            let metadataMap = SessionRecordManager.playPlanMetadataMap(from: planMetadata)
            let memberAvailability = HomePagePlayPlanHelper.playPlanAvailability(
                for: planSnapshot,
                metadataMap: metadataMap
            )
            let derivation: HomePagePlayPlanHelper.HomePlanDerivation
            if planSnapshot != nil {
                derivation = HomePagePlayPlanHelper.deriveHomePlanVisibility(
                    sortMode: requestedSortMode,
                    playPlanEnabled: isPlanEnabled,
                    snapshot: planSnapshot,
                    memberAvailability: memberAvailability,
                    todayDayString: capturedDayString
                )
            } else if isPlanEnabled {
                // 开关开启但未生成计划（或载荷无效）：按默认未读日期分组模拟计划展示
                // （第 1 组 = 最老未读日期置前，其余组未读隐藏）
                let defaultStats = SessionRecordManager.shared.loadPlayStats(sessionIds: filteredItems.map(\.id))
                derivation = HomePagePlayPlanHelper.deriveDefaultPlanVisibility(
                    filteredItems: filteredItems,
                    playStats: defaultStats
                )
            } else {
                // 开关关闭：一律基础展示；空统计传入默认分组派生会把全部记录判为未读并隐藏（已播只剩置前位的教训）
                derivation = .empty
            }
            let visibleItems = HomePagePlayPlanHelper.applyingPlanOrdering(to: filteredItems, derivation: derivation)
            let startIndex = max(0, (max(1, page) - 1) * pageSize)
            let pageItems = startIndex < visibleItems.count
                ? Array(visibleItems[startIndex..<min(startIndex + pageSize, visibleItems.count)])
                : []
            let statsMap = SessionRecordManager.shared.loadPlayStats(
                sessionIds: pageItems.map(\.id)
            )

            DispatchQueue.main.async {
                // 旧回调不覆盖结果，也不清除新请求的加载状态
                guard HomePagePlayPlanHelper.isBatchResultCurrent(
                    generation: generation,
                    currentGeneration: self.loadGeneration,
                    keyword: keyword,
                    currentKeyword: self.searchText,
                    seriesFilter: series,
                    currentSeriesFilter: self.selectedSeries,
                    readStatusFilter: readStatus,
                    currentReadStatusFilter: self.selectedReadStatus,
                    playPlanEnabled: isPlanEnabled,
                    currentPlayPlanEnabled: self.readPlayPlanEnabled(),
                    snapshotRevision: capturedRevision,
                    currentSnapshotRevision: self.planRevision,
                    capturedDayString: capturedDayString,
                    currentDayString: SessionRecordManager.playPlanDayString(for: Date(), calendar: .current)
                ) else { return }

                if append {
                    self.isLoadingMore = false
                } else {
                    self.isLoading = false
                }
                self.planDerivation = derivation
                self.planRevision = capturedRevision

                if append {
                    guard !pageItems.isEmpty else {
                        self.totalCount = self.pagedMetadataList.count
                        return
                    }
                    self.pagedMetadataList += pageItems
                    self.totalCount = visibleItems.count
                    self.playStatsMap.merge(statsMap) { _, new in new }
                    self.loadedPageCount = page
                } else {
                    self.pagedMetadataList = pageItems
                    self.totalCount = visibleItems.count
                    self.playStatsMap = statsMap
                    self.loadedPageCount = pageItems.isEmpty ? 0 : page
                }
            }
        }
    }

    private func scrollToHideSearchBar(proxy: ScrollViewProxy) {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // 卡片不足以触发滚动时，保持搜索框可见
        let minCardsToHideSearch = columns.count * 2
        guard pagedMetadataList.count >= minCardsToHideSearch else { return }
        DispatchQueue.main.async {
            proxy.scrollTo("cardTopAnchor", anchor: .top)
        }
    }
}

// MARK: - 绘本卡片
private struct SessionRecordCard: View {
    let metadata: SessionRecordMetadata
    var makeProgress: Float? = nil
    var playStats: PlayStatInfo? = nil
    var isTodo: Bool = false
    var onTap: () -> Void

    @State private var avatarImage: UIImage? = nil
    @State private var loadingId: String? = nil

    private var isMaking: Bool { metadata.isMaking }

    /// 去掉日期前缀 "YY.MM.DD " 后的名称
    private var displayName: String {
        let name = metadata.name
        let prefixLen = Constants.sessionNameDatePrefixFormat.count // "yy.MM.dd " = 9
        guard name.count > prefixLen else { return name }
        let prefix = String(name.prefix(prefixLen))
        // 检查是否符合 "XX.XX.XX " 格式
        if prefix.count == prefixLen,
           prefix[prefix.index(prefix.startIndex, offsetBy: 2)] == ".",
           prefix[prefix.index(prefix.startIndex, offsetBy: 5)] == ".",
           prefix.last == " " {
            return String(name.dropFirst(prefixLen))
        }
        return name
    }

    /// 播放统计格式化：MM.dd(N)
    private static let playStatsDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM.dd"
        return f
    }()

    private var playStatsText: String {
        // 有播放记录优先展示 "MM.dd/N"（已播的待办卡片也显示播放次数，避免被待办样式遮蔽成未读）
        if let stats = playStats {
            return "\(Self.playStatsDateFormatter.string(from: metadata.namePrefixDate))/\(stats.playCount)"
        }
        // 待办或无播放记录：只展示 "MM.dd"
        return Self.playStatsDateFormatter.string(from: metadata.namePrefixDate)
    }

    private func scaled(_ value: CGFloat) -> CGFloat {
        Constants.DeviceScale.adaptiveSize(iPhone: value)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 封面区域
            Color.clear
                .aspectRatio(Constants.HomeCard.coverAspectRatio, contentMode: .fit)
                .overlay {
                    ZStack {
                        // 封面图
                        if let avatar = avatarImage {
                            Image(uiImage: avatar)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Rectangle()
                                .fill(Color.blue.opacity(0.08))
                                .overlay {
                                    Image(systemName: "book.closed.fill")
                                        .font(Constants.Fonts.homeCardPlaceholderIcon)
                                        .foregroundColor(.blue.opacity(0.25))
                                }
                        }

                        // 制作中蒙层
                        if isMaking {
                            Rectangle()
                                .fill(Color.black.opacity(Constants.HomeCard.makingOverlayOpacity))
                            if let progress = makeProgress {
                                Text("制作中 \(Int(progress * 100))%")
                                    .font(Constants.Fonts.homeCardProgress)
                                    .foregroundColor(.white)
                                    .monospacedDigit()
                            } else {
                                Text("制作中")
                                    .font(Constants.Fonts.homeCardProgress)
                                    .foregroundColor(.white)
                            }
                        }

                        // 播放统计（图片左下角，跟标题左对齐）
                        VStack {
                            Spacer()
                            HStack {
                                Text(playStatsText)
                                    .font(Constants.Fonts.homeCardPlayStats)
                                    .foregroundColor(.white)
                                Spacer()
                            }
                            .padding(.horizontal, scaled(Constants.HomeCard.titleHorizontalPadding))
                            .padding(.bottom, scaled(4))
                        }
                    }
                }
                .clipped()

            // 名称栏（去掉日期前缀）
            HStack {
                Text(displayName)
                    .font(Constants.Fonts.homeCardTitle)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, scaled(Constants.HomeCard.titleHorizontalPadding))
            .padding(.vertical, scaled(Constants.HomeCard.titleVerticalPadding))
            .background(isTodo ? Constants.HomeCard.todoCardBottomBackgroundColor : Color.clear)
        }
        .background(isTodo ? Constants.HomeCard.todoCardBackgroundColor : Color(.white))
        .clipShape(RoundedRectangle(cornerRadius: scaled(Constants.HomeCard.cornerRadius)))
        .shadow(color: .black.opacity(0.08), radius: 4, x: 0, y: 2)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isMaking else { return }
            onTap()
        }
        .onAppear { loadAvatarImage() }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.coverImageDidUpdate)) { notification in
            if let updatedId = notification.userInfo?["sessionId"] as? String, updatedId == metadata.id {
                SessionRecordManager.shared.invalidateHomeCardCoverCache(sessionId: updatedId)
                loadAvatarImage()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.avatarImageDidUpdate)) { notification in
            if let updatedId = notification.userInfo?["sessionId"] as? String, updatedId == metadata.id {
                SessionRecordManager.shared.invalidateHomeCardCoverCache(sessionId: updatedId)
                loadAvatarImage()
            }
        }
    }

    private func loadAvatarImage() {
        guard metadata.totalImageCount > 0 else { return }
        let sid = metadata.id
        loadingId = sid
        let maxDim = Constants.HomeCard.coverAvatarMaxDimension
        DispatchQueue.global(qos: .utility).async {
            let image = SessionRecordManager.shared.loadHomeCardCover(
                sessionId: sid,
                avatarImageIndex: metadata.avatarImageIndex,
                totalImageCount: metadata.totalImageCount,
                maxDimension: maxDim
            )
            DispatchQueue.main.async {
                if loadingId == sid { avatarImage = image }
            }
        }
    }
}

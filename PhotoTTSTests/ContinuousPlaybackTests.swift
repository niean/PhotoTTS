import XCTest
@testable import PhotoTTS

final class ContinuousPlaybackTests: XCTestCase {

    private var suiteName: String?
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let name = "ContinuousPlaybackTests-\(UUID().uuidString)"
        suiteName = name
        defaults = UserDefaults(suiteName: name)
    }

    override func tearDownWithError() throws {
        // 清理完成检查用例创建的临时会话目录
        for id in createdSessionIds {
            _ = SessionRecordManager.shared.deleteSession(id: id)
        }
        createdSessionIds = []
        if let name = suiteName {
            defaults.removePersistentDomain(forName: name)
        }
        defaults = nil
        suiteName = nil
        try super.tearDownWithError()
    }

    func testPlaybackTimelineLocatesSegmentAndOffset() {
        let timeline = PlaybackTimeline(segmentDurations: [10, 15, 8])
        let location = timeline.locate(globalTime: 12, segmentDurations: [10, 15, 8])

        XCTAssertEqual(location.segmentIndex, 1)
        XCTAssertEqual(location.localTime, 2, accuracy: 0.001)
    }

    func testPlaybackTimelineReturnsGlobalTime() {
        let timeline = PlaybackTimeline(segmentDurations: [10, 15, 8])
        let globalTime = timeline.globalTime(forSegmentIndex: 2, localTime: 3)

        XCTAssertEqual(globalTime, 28, accuracy: 0.001)
    }

    func testPlaybackSessionTrackerInvalidatesPreviousSession() {
        var tracker = PlaybackSessionTracker()
        let firstToken = tracker.currentToken

        XCTAssertTrue(tracker.isCurrent(firstToken))

        let secondToken = tracker.beginNewSession()

        XCTAssertFalse(tracker.isCurrent(firstToken))
        XCTAssertTrue(tracker.isCurrent(secondToken))

        tracker.invalidate()

        XCTAssertFalse(tracker.isCurrent(secondToken))
    }

    /// 测试：从指定记录开始，收集名称前缀同日期的后续记录
    func testBuildSameDateQueue_normalCase() {
        // 名称前缀日期相同（26.03.26），但 createdAt 可能不同
        let metadataList: [SessionRecordMetadata] = [
            makeMetadata(id: "a", name: "26.03.26 小红帽"),
            makeMetadata(id: "b", name: "26.03.26 三只小猪"),
            makeMetadata(id: "c", name: "26.03.25 白雪公主"),  // 名称前缀日期不同
            makeMetadata(id: "d", name: "26.03.26 灰姑娘"),
        ]

        let queue = SessionRecordManager.buildSameDateQueue(from: "a", in: metadataList)
        // c 名称前缀日期不同停止，d 在 c 之后不可达
        XCTAssertEqual(queue, ["a", "b"])
    }

    /// 测试：从中间记录开始
    func testBuildSameDateQueue_startFromMiddle() {
        let metadataList: [SessionRecordMetadata] = [
            makeMetadata(id: "a", name: "26.03.26 小红帽"),
            makeMetadata(id: "b", name: "26.03.26 三只小猪"),
            makeMetadata(id: "c", name: "26.03.26 白雪公主"),
        ]

        let queue = SessionRecordManager.buildSameDateQueue(from: "b", in: metadataList)
        XCTAssertEqual(queue, ["b", "c"])
    }

    /// 测试：只有一条记录
    func testBuildSameDateQueue_singleRecord() {
        let metadataList: [SessionRecordMetadata] = [
            makeMetadata(id: "a", name: "26.03.26 小红帽"),
        ]

        let queue = SessionRecordManager.buildSameDateQueue(from: "a", in: metadataList)
        XCTAssertEqual(queue, ["a"])
    }

    /// 测试：起始 ID 不存在
    func testBuildSameDateQueue_idNotFound() {
        let metadataList: [SessionRecordMetadata] = [
            makeMetadata(id: "a", name: "26.03.26 小红帽"),
        ]

        let queue = SessionRecordManager.buildSameDateQueue(from: "nonexistent", in: metadataList)
        XCTAssertEqual(queue, [])
    }

    /// 测试：跳过 makeStatus 非 completed 的记录
    func testBuildSameDateQueue_skipIncomplete() {
        let metadataList: [SessionRecordMetadata] = [
            makeMetadata(id: "a", name: "26.03.26 小红帽", makeStatus: .completed),
            makeMetadata(id: "b", name: "26.03.26 三只小猪", makeStatus: .making),
            makeMetadata(id: "c", name: "26.03.26 白雪公主", makeStatus: .completed),
        ]

        let queue = SessionRecordManager.buildSameDateQueue(from: "a", in: metadataList)
        XCTAssertEqual(queue, ["a", "c"])
    }

    /// 测试：名称前缀格式不正确时回退到 createdAt
    func testBuildSameDateQueue_fallbackToCreatedAt() {
        let today = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today)!

        // 名称无日期前缀，使用 createdAt 判断
        let metadataList: [SessionRecordMetadata] = [
            makeMetadata(id: "a", name: "无前缀名称", createdAt: today),
            makeMetadata(id: "b", name: "无前缀名称2", createdAt: today),
            makeMetadata(id: "c", name: "无前缀名称3", createdAt: yesterday),  // createdAt 不同
            makeMetadata(id: "d", name: "无前缀名称4", createdAt: today),
        ]

        let queue = SessionRecordManager.buildSameDateQueue(from: "a", in: metadataList)
        // c 的 createdAt 不同停止，d 在 c 之后不可达
        XCTAssertEqual(queue, ["a", "b"])
    }

    /// 测试：名称前缀日期与 createdAt 不同时，使用名称前缀日期
    func testBuildSameDateQueue_namePrefixOverridesCreatedAt() {
        let today = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today)!

        // 名称前缀日期为今天，但 createdAt 为昨天
        let metadataList: [SessionRecordMetadata] = [
            makeMetadata(id: "a", name: "26.03.26 小红帽", createdAt: today),
            makeMetadata(id: "b", name: "26.03.26 三只小猪", createdAt: yesterday),  // 名称前缀日期相同
            makeMetadata(id: "c", name: "26.03.25 白雪公主", createdAt: today),  // 名称前缀日期不同
        ]

        let queue = SessionRecordManager.buildSameDateQueue(from: "a", in: metadataList)
        // b 名称前缀日期相同包含在内，c 名称前缀日期不同停止
        XCTAssertEqual(queue, ["a", "b"])
    }

    // MARK: - 播放计划快照接线（T2：首页派生、批次发布门禁、点击队列与历史完成检查）

    private let fixedNow = Date(timeIntervalSince1970: 1_765_000_000)
    /// 固定日历：时区取当前，与名称前缀日期解析（设备本地时区午夜）保持一致
    private let fixedCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }()
    /// 派生用例的当日本地日字符串
    private let todayDayString = "2026-12-13"

    /// 构造快照分组（day 为 nil 表示纯已播组）
    private func makeGroup(day: String?, _ members: [(String, PlayPlanMemberKind)]) -> PlayPlanSnapshotGroup {
        PlayPlanSnapshotGroup(
            dayStart: day.map {
                fixedCalendar.startOfDay(for: makeMetadata(id: "probe-\($0)", name: "\($0) 基准").namePrefixDate)
            },
            members: members.map { PlayPlanSnapshotMember(id: $0.0, kind: $0.1) }
        )
    }

    private func makeSnapshot(groups: [PlayPlanSnapshotGroup], completedDay: String? = nil) -> PlayPlanSnapshot {
        PlayPlanSnapshot(
            version: PlayPlanSnapshotFormat.current,
            revision: "rev-\(UUID().uuidString)",
            generatedAt: fixedNow,
            completedDay: completedDay,
            groups: groups
        )
    }

    /// 可用性映射夹具：列出成员 ID，默认全部可用，overrides 覆盖指定项
    private func availability(
        ids: [String],
        overriding: [String: PlayPlanMemberAvailability] = [:]
    ) -> [String: PlayPlanMemberAvailability] {
        var map: [String: PlayPlanMemberAvailability] = [:]
        for id in ids {
            map[id] = overriding[id] ?? .available
        }
        return map
    }

    private func derive(
        sortMode: HomeSessionSortMode = .list,
        playPlanEnabled: Bool = true,
        snapshot: PlayPlanSnapshot?,
        memberAvailability: [String: PlayPlanMemberAvailability],
        todayDayString: String = "2026-12-13"
    ) -> HomePagePlayPlanHelper.HomePlanDerivation {
        HomePagePlayPlanHelper.deriveHomePlanVisibility(
            sortMode: sortMode,
            playPlanEnabled: playPlanEnabled,
            snapshot: snapshot,
            memberAvailability: memberAvailability,
            todayDayString: todayDayString
        )
    }

    /// 测试：计划生效时第 1 组可用成员按快照顺序置前，后续组未播来源隐藏，已播来源不隐藏
    func testDeriveVisibilityPinsFirstGroupAvailableMembersAndHidesLaterUnplayed() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("u1", .unplayed), ("s1", .played)]),
            makeGroup(day: "26.12.11", [("u2", .unplayed), ("u3", .unplayed)]),
            makeGroup(day: nil, [("p1", .played)]),
        ])
        let memberAvailability = availability(
            ids: ["u1", "s1", "u2", "u3", "p1"],
            overriding: ["u3": .deleted]
        )
        let derivation = derive(snapshot: snapshot, memberAvailability: memberAvailability)

        XCTAssertTrue(derivation.isPlanActive)
        XCTAssertEqual(derivation.pinnedIds, ["u1", "s1"])
        // 第 2 组及以后未播来源完全隐藏；纯已播组与后续组已播来源按普通记录显示
        XCTAssertEqual(derivation.hiddenIds, ["u2", "u3"])
    }

    /// 测试：完成当日无置前，当前快照所有组（含刚升位的第 1 组）的未播来源继续隐藏
    func testDeriveVisibilityCompletedTodayHidesAllUnplayedWithoutPinning() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.11", [("u1", .unplayed), ("u2", .unplayed)]),
            makeGroup(day: "26.12.12", [("u3", .unplayed), ("p1", .played)]),
        ], completedDay: todayDayString)
        let memberAvailability = availability(ids: ["u1", "u2", "u3", "p1"])
        let derivation = derive(snapshot: snapshot, memberAvailability: memberAvailability)

        XCTAssertFalse(derivation.isPlanActive)
        XCTAssertTrue(derivation.pinnedIds.isEmpty)
        XCTAssertEqual(derivation.hiddenIds, ["u1", "u2", "u3"])
    }

    /// 测试：完成日为过去日期时计划恢复生效，第 1 组重新置前
    func testDeriveVisibilityReactivatesWhenCompletedDayIsYesterday() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.11", [("u1", .unplayed), ("p1", .played)]),
            makeGroup(day: "26.12.12", [("u2", .unplayed)]),
        ], completedDay: "2026-12-12")
        let memberAvailability = availability(ids: ["u1", "p1", "u2"])
        let derivation = derive(snapshot: snapshot, memberAvailability: memberAvailability)

        XCTAssertTrue(derivation.isPlanActive)
        XCTAssertEqual(derivation.pinnedIds, ["u1", "p1"])
        XCTAssertEqual(derivation.hiddenIds, ["u2"])
    }

    /// 测试：关开关、系列模式或无有效快照时沿用基础展示（无置前、无隐藏）
    func testDeriveVisibilityFallsBackToBaseDisplay() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("u1", .unplayed)]),
            makeGroup(day: "26.12.11", [("u2", .unplayed)]),
        ])
        let memberAvailability = availability(ids: ["u1", "u2"])

        // 关开关
        XCTAssertEqual(
            derive(playPlanEnabled: false, snapshot: snapshot, memberAvailability: memberAvailability),
            .empty
        )
        // 系列模式不参与计划
        XCTAssertEqual(
            derive(sortMode: .series, snapshot: snapshot, memberAvailability: memberAvailability),
            .empty
        )
        // 无有效快照
        XCTAssertEqual(
            derive(snapshot: nil, memberAvailability: memberAvailability),
            .empty
        )
        // 无效载荷按无快照处理
        XCTAssertEqual(
            derive(snapshot: nil, memberAvailability: [:]),
            .empty
        )
    }

    // MARK: 默认未读日期分组（开关开启但无有效快照时模拟计划展示）

    /// 构造播放统计映射
    private func defaultStats(_ pairs: [(String, Int)]) -> [String: PlayStatInfo] {
        Dictionary(uniqueKeysWithValues: pairs.map { ($0.0, PlayStatInfo(lastPlayedAt: fixedNow, playCount: $0.1)) })
    }

    /// 测试：默认分组今日状态派生——第 1 组可用成员计入（口径与快照派生一致），空组或无可用按暂无可播
    func testDeriveTodayStatusFromDefaultGroups() {
        let metadataMap = [
            "u1": makeMetadata(id: "u1", name: "26.12.08 未读甲"),
            "u2": makeMetadata(id: "u2", name: "26.12.08 未读乙"),
        ]

        // 第 1 组 2 个可用成员，固定时长 10 秒 → 预计时长 20
        XCTAssertEqual(
            PlayPlanTodayStatus.deriveFromDefaultGroups(
                groups: [
                    makeGroup(day: "26.12.08", [("u1", .unplayed), ("u2", .unplayed)]),
                    makeGroup(day: "26.12.10", [("u3", .unplayed)]),
                ],
                metadataMap: metadataMap
            ),
            .playable(duration: 20)
        )

        // 第 1 组成员全部失效：仅可用成员计入，其余组不参与
        XCTAssertEqual(
            PlayPlanTodayStatus.deriveFromDefaultGroups(
                groups: [
                    makeGroup(day: "26.12.08", [("u1", .unplayed), ("u2", .unplayed)]),
                ],
                metadataMap: ["u1": metadataMap["u1"]!]
            ),
            .playable(duration: 10)
        )

        // 第 1 组无可用成员：暂无可播内容
        XCTAssertEqual(
            PlayPlanTodayStatus.deriveFromDefaultGroups(
                groups: [makeGroup(day: "26.12.08", [("u1", .unplayed)])],
                metadataMap: [:]
            ),
            .noPlayableContent
        )

        // 无未读记录（空分组）：暂无可播内容
        XCTAssertEqual(
            PlayPlanTodayStatus.deriveFromDefaultGroups(groups: [], metadataMap: metadataMap),
            .noPlayableContent
        )
    }

    /// 测试：无快照时未读按本地日从老到新分组，最老日期组置前（组内维持输入顺序），其余日期组未读隐藏
    func testDeriveDefaultPlanVisibilityPinsOldestUnreadDayAndHidesLaterDays() {
        // 输入维持 .list 排序口径（日期从新到旧）
        let filtered = [
            makeMetadata(id: "x", name: "26.12.12 已播新"),
            makeMetadata(id: "y", name: "26.12.12 未读新组"),
            makeMetadata(id: "u1", name: "26.12.08 未读甲"),
            makeMetadata(id: "u2", name: "26.12.08 未读乙"),
            makeMetadata(id: "p", name: "26.12.05 已播旧"),
        ]
        let playStats = defaultStats([("x", 3), ("p", 1)])

        let derivation = HomePagePlayPlanHelper.deriveDefaultPlanVisibility(
            filteredItems: filtered,
            playStats: playStats
        )

        XCTAssertTrue(derivation.isPlanActive)
        XCTAssertEqual(derivation.pinnedIds, ["u1", "u2"])
        // 第 2 组及以后的未读完全隐藏；已播记录不参与分组
        XCTAssertEqual(derivation.hiddenIds, ["y"])
    }

    /// 测试：默认分组派生经应用后置前最老未读日期并移除后续组未读，其余维持基础顺序
    func testApplyingDefaultPlanOrdering() {
        let filtered = [
            makeMetadata(id: "x", name: "26.12.12 已播新"),
            makeMetadata(id: "y", name: "26.12.12 未读新组"),
            makeMetadata(id: "u1", name: "26.12.08 未读甲"),
            makeMetadata(id: "u2", name: "26.12.08 未读乙"),
            makeMetadata(id: "p", name: "26.12.05 已播旧"),
        ]
        let derivation = HomePagePlayPlanHelper.deriveDefaultPlanVisibility(
            filteredItems: filtered,
            playStats: defaultStats([("x", 3), ("p", 1)])
        )

        let result = HomePagePlayPlanHelper.applyingPlanOrdering(to: filtered, derivation: derivation)
        XCTAssertEqual(result.map(\.id), ["u1", "u2", "x", "p"])
    }

    /// 测试：全部已播（无未读）时返回基础展示
    func testDeriveDefaultPlanVisibilityReturnsBaseDisplayWithoutUnread() {
        let filtered = [makeMetadata(id: "x", name: "26.12.12 已播")]
        let derivation = HomePagePlayPlanHelper.deriveDefaultPlanVisibility(
            filteredItems: filtered,
            playStats: defaultStats([("x", 2)])
        )
        XCTAssertEqual(derivation, .empty)
    }

    /// 测试：置前 ID 按快照顺序去重；重复 ID 的后续组未播位置不重复隐藏（每 ID 一张卡）
    func testDeriveVisibilityDeduplicatesPinnedIdsAndKeepsStoredOrder() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("u1", .unplayed), ("s1", .played), ("u1", .unplayed)]),
            makeGroup(day: "26.12.11", [("u1", .unplayed), ("u2", .unplayed)]),
        ])
        let memberAvailability = availability(ids: ["u1", "s1", "u2"])
        let derivation = derive(snapshot: snapshot, memberAvailability: memberAvailability)

        XCTAssertEqual(derivation.pinnedIds, ["u1", "s1"])
        // u1 已置前显示一张卡，第 2 组同名位置不再隐藏；u2 照常隐藏
        XCTAssertEqual(derivation.hiddenIds, ["u2"])
    }

    /// 测试：应用派生结果时先移除隐藏来源，再把置前 ID 提到筛选结果最前，其余记录维持基础相对顺序
    func testApplyingPlanOrderingPinsFilteredMembersAndHidesHiddenSources() {
        let filtered = [
            makeMetadata(id: "x", name: "26.12.12 X"),
            makeMetadata(id: "u2", name: "26.12.11 隐藏来源"),
            makeMetadata(id: "u1", name: "26.12.10 置前一"),
            makeMetadata(id: "y", name: "26.12.09 Y"),
            makeMetadata(id: "s1", name: "26.12.10 置前二"),
        ]
        let derivation = HomePagePlayPlanHelper.HomePlanDerivation(isPlanActive: true, pinnedIds: ["u1", "s1"], hiddenIds: ["u2"])
        let result = HomePagePlayPlanHelper.applyingPlanOrdering(to: filtered, derivation: derivation)

        XCTAssertEqual(result.map(\.id), ["u1", "s1", "x", "y"])
    }

    /// 测试：计划未生效时保持基础顺序，仅移除隐藏来源（完成当日的隐藏口径）
    func testApplyingPlanOrderingWithoutActivePlanKeepsBaseOrder() {
        let filtered = [
            makeMetadata(id: "x", name: "26.12.12 X"),
            makeMetadata(id: "u1", name: "26.12.11 隐藏来源"),
            makeMetadata(id: "y", name: "26.12.09 Y"),
        ]

        // 无计划影响：完全保持基础顺序
        XCTAssertEqual(
            HomePagePlayPlanHelper.applyingPlanOrdering(to: filtered, derivation: .empty).map(\.id),
            ["x", "u1", "y"]
        )
        // 完成当日：无置前但隐藏继续生效
        let completedDerivation = HomePagePlayPlanHelper.HomePlanDerivation(isPlanActive: false, pinnedIds: [], hiddenIds: ["u1"])
        XCTAssertEqual(
            HomePagePlayPlanHelper.applyingPlanOrdering(to: filtered, derivation: completedDerivation).map(\.id),
            ["x", "y"]
        )
    }

    /// 测试：置前 ID 不在当前筛选结果中时自然跳过，不产生卡片也不影响其余顺序
    func testApplyingPlanOrderingSkipsPinnedIdsMissingFromFilteredItems() {
        let filtered = [
            makeMetadata(id: "x", name: "26.12.12 X"),
            makeMetadata(id: "y", name: "26.12.09 Y"),
        ]
        let derivation = HomePagePlayPlanHelper.HomePlanDerivation(isPlanActive: true, pinnedIds: ["ghost", "y"], hiddenIds: [])
        let result = HomePagePlayPlanHelper.applyingPlanOrdering(to: filtered, derivation: derivation)

        XCTAssertEqual(result.map(\.id), ["y", "x"])
    }

    /// 测试：批次发布门禁核对代际、筛选、开关、快照修订与本地日；任一变化即拒绝发布
    func testBatchResultGuardRejectsStaleGenerationFiltersRevisionAndDay() {
        func isCurrent(
            generation: Int = 1,
            keyword: String = "",
            series: String? = nil,
            readStatus: SessionReadStatusFilter? = nil,
            playPlanEnabled: Bool = true,
            revision: String? = "rev-1",
            day: String = "2026-12-13"
        ) -> Bool {
            HomePagePlayPlanHelper.isBatchResultCurrent(
                generation: generation,
                currentGeneration: 1,
                keyword: keyword,
                currentKeyword: "",
                seriesFilter: series,
                currentSeriesFilter: nil,
                readStatusFilter: readStatus,
                currentReadStatusFilter: nil,
                playPlanEnabled: playPlanEnabled,
                currentPlayPlanEnabled: true,
                snapshotRevision: revision,
                currentSnapshotRevision: "rev-1",
                capturedDayString: day,
                currentDayString: "2026-12-13"
            )
        }

        XCTAssertTrue(isCurrent())
        // 后台结果乱序：旧代际回调不发布
        XCTAssertFalse(isCurrent(generation: 0))
        // 筛选变化
        XCTAssertFalse(isCurrent(keyword: "小红帽"))
        XCTAssertFalse(isCurrent(series: "系列A"))
        XCTAssertFalse(isCurrent(readStatus: .unread))
        // 开关变化
        XCTAssertFalse(isCurrent(playPlanEnabled: false))
        // 加载期间快照修订更新
        XCTAssertFalse(isCurrent(revision: "rev-2"))
        // 午夜跨日
        XCTAssertFalse(isCurrent(day: "2026-12-12"))
    }

    /// 测试：首次加载修订种子化——计划开启且快照有效返回修订；关闭或无快照为 nil。
    /// 回归背景：捕获态未同步到视图时，发布门禁比较"捕获修订 vs nil"永远失败，首页卡在加载中。
    func testSeededPlanRevisionFollowsSnapshotAndSwitch() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("u1", .unplayed)]),
        ])

        // 计划开启 + 有效快照：种子化为其修订（门禁捕获态 == 当前态，首批即可发布）
        XCTAssertEqual(
            HomePagePlayPlanHelper.seededPlanRevision(playPlanEnabled: true, snapshot: snapshot),
            snapshot.revision
        )
        // 计划关闭：无计划影响，种子化为 nil
        XCTAssertNil(HomePagePlayPlanHelper.seededPlanRevision(playPlanEnabled: false, snapshot: snapshot))
        // 计划开启但无快照：种子化为 nil
        XCTAssertNil(HomePagePlayPlanHelper.seededPlanRevision(playPlanEnabled: true, snapshot: nil))
    }

    /// 测试：今日状态共享派生——仅第 1 组可用成员计入，覆盖未生成/无效/已完成/可播/无可播五态
    func testPlayPlanTodayStatusDerivation() {
        let today = "2026-12-13"

        // 无快照 / 无效载荷
        XCTAssertEqual(
            PlayPlanTodayStatus.derive(snapshot: nil, isSnapshotInvalid: false, metadataMap: [:], todayDayString: today),
            .notGenerated
        )
        XCTAssertEqual(
            PlayPlanTodayStatus.derive(snapshot: nil, isSnapshotInvalid: true, metadataMap: [:], todayDayString: today),
            .snapshotInvalid
        )

        // 当日完成标记命中今天
        let completed = makeSnapshot(
            groups: [makeGroup(day: "26.12.10", [("u1", .unplayed)])],
            completedDay: today
        )
        XCTAssertEqual(
            PlayPlanTodayStatus.derive(snapshot: completed, isSnapshotInvalid: false, metadataMap: [:], todayDayString: today),
            .completedToday
        )

        // 第 1 组可用成员计入时长和（夹具 audioDuration 固定 10）；第 2 组成员不计入
        let map: [String: SessionRecordMetadata] = [
            "u1": makeMetadata(id: "u1", name: "甲"),
            "s1": makeMetadata(id: "s1", name: "乙"),
            "u2": makeMetadata(id: "u2", name: "丙"),
        ]
        let playable = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("u1", .unplayed), ("s1", .played)]),
            makeGroup(day: "26.12.11", [("u2", .unplayed)]),
        ])
        XCTAssertEqual(
            PlayPlanTodayStatus.derive(snapshot: playable, isSnapshotInvalid: false, metadataMap: map, todayDayString: today),
            .playable(duration: 20)
        )

        // 第 1 组全部成员不可用（不在元数据中视为已删除）
        let allUnavailable = makeSnapshot(groups: [makeGroup(day: "26.12.10", [("gone", .unplayed)])])
        XCTAssertEqual(
            PlayPlanTodayStatus.derive(snapshot: allUnavailable, isSnapshotInvalid: false, metadataMap: map, todayDayString: today),
            .noPlayableContent
        )

        // 完成标记非今天时不判已完成
        let completedYesterday = makeSnapshot(
            groups: [makeGroup(day: "26.12.10", [("u1", .unplayed)])],
            completedDay: "2026-12-12"
        )
        XCTAssertEqual(
            PlayPlanTodayStatus.derive(
                snapshot: completedYesterday,
                isSnapshotInvalid: false,
                metadataMap: map,
                todayDayString: today
            ),
            .playable(duration: 10)
        )
    }

    /// 测试：点击队列从所点 ID 首次出现处取第 1 组后缀，按位置跳过不可用成员并保留重复
    func testBuildHomePlanQueueTakesSuffixFromFirstOccurrenceKeepingDuplicates() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("a", .unplayed), ("b", .played), ("a", .unplayed), ("c", .unplayed), ("d", .played)]),
        ])
        let memberAvailability = availability(ids: ["a", "b", "c", "d"], overriding: ["c": .deleted])

        XCTAssertEqual(
            HomePagePlayPlanHelper.buildHomePlanQueue(clickedId: "a", snapshot: snapshot, memberAvailability: memberAvailability),
            ["a", "b", "a", "d"]
        )
        XCTAssertEqual(
            HomePagePlayPlanHelper.buildHomePlanQueue(clickedId: "b", snapshot: snapshot, memberAvailability: memberAvailability),
            ["b", "a", "d"]
        )
        XCTAssertEqual(
            HomePagePlayPlanHelper.buildHomePlanQueue(clickedId: "d", snapshot: snapshot, memberAvailability: memberAvailability),
            ["d"]
        )
    }

    /// 测试：所点记录已失效时后缀首项不再是所点 ID，调用方据此回退普通单本
    func testBuildHomePlanQueueSkipsUnavailableClickedIdForFallback() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("a", .unplayed), ("c", .unplayed), ("d", .played)]),
        ])
        let memberAvailability = availability(ids: ["a", "c", "d"], overriding: ["c": .deleted])

        let queue = HomePagePlayPlanHelper.buildHomePlanQueue(clickedId: "c", snapshot: snapshot, memberAvailability: memberAvailability)
        XCTAssertEqual(queue, ["d"])
        XCTAssertNotEqual(queue.first, "c")
    }

    /// 测试：只剩所点 ID 一项时仍是计划队列
    func testBuildHomePlanQueueSingleRemainingItemStillPlanQueue() {
        let snapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("a", .unplayed), ("b", .unplayed)]),
        ])
        let memberAvailability = availability(ids: ["a", "b"], overriding: ["b": .deleted])

        XCTAssertEqual(
            HomePagePlayPlanHelper.buildHomePlanQueue(clickedId: "a", snapshot: snapshot, memberAvailability: memberAvailability),
            ["a"]
        )
    }

    /// 测试：非成员点击或空组返回空队列
    func testBuildHomePlanQueueReturnsEmptyForNonMemberOrEmptyGroup() {
        let memberSnapshot = makeSnapshot(groups: [
            makeGroup(day: "26.12.10", [("a", .unplayed), ("b", .played)]),
        ])
        let emptyGroupSnapshot = makeSnapshot(groups: [makeGroup(day: nil, [])])
        let memberAvailability = availability(ids: ["a", "b"])

        XCTAssertEqual(
            HomePagePlayPlanHelper.buildHomePlanQueue(clickedId: "z", snapshot: memberSnapshot, memberAvailability: memberAvailability),
            []
        )
        XCTAssertEqual(
            HomePagePlayPlanHelper.buildHomePlanQueue(clickedId: "a", snapshot: emptyGroupSnapshot, memberAvailability: memberAvailability),
            []
        )
    }

    // MARK: - 历史触发完成检查（T2）

    /// 已创建的临时会话目录 ID，tearDownWithError 统一清理
    private var createdSessionIds: [String] = []

    /// 创建真实落盘的已完成会话（完成检查依赖真实播放统计读盘）
    private func makeRealCompletedSession(id: String, name: String) throws {
        let record = SessionRecord(
            id: id,
            name: name,
            createdAt: Date(),
            updatedAt: Date(),
            imageDataList: [],
            ocrText: "完成检查",
            ocrTextSegments: ["完成检查"],
            audioDataBase64: "",
            audioFormat: "mp3",
            audioSegments: [],
            audioDuration: 1,
            ocrDuration: 1,
            llmDuration: 0,
            ttsDuration: 1,
            validImageCount: 1,
            totalImageCount: 1,
            textLength: 4,
            audioSize: 0,
            voiceSettings: nil,
            avatarImageIndex: 0,
            storageSize: 0,
            makeStatus: .completed,
            storyHighlights: nil,
            hasVirtualPage: false,
            animationStyle: .rightToLeft,
            coverImagePath: nil
        )
        let saved = SessionRecordManager.shared.saveSession(record)
        XCTAssertTrue(saved.success)
        createdSessionIds.append(id)
    }

    /// 等待一次快照提交通知，返回提交修订
    private func waitForSnapshotCommit(timeout: TimeInterval = 5) -> String? {
        let committed = expectation(description: "播放计划快照提交")
        var revision: String? = nil
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidCommit,
            object: nil,
            queue: nil
        ) { note in
            revision = note.userInfo?["revision"] as? String
            committed.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        wait(for: [committed], timeout: timeout)
        return revision
    }

    /// 等待完成检查流水走完（主 actor 捕获 -> 后台统计 -> 主 actor 复核）且未提交
    private func drainCompletionPipeline() {
        let drained = expectation(description: "完成检查流水结束")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { drained.fulfill() }
        wait(for: [drained], timeout: 3)
    }

    /// 测试：第 1 组未播成员未显示在任何分页或搜索结果时，recordPlay 仍触发完成升序提交
    /// 完成检查独立于首页是否存在；历史追加次数与通知保持不变
    @MainActor
    func testRecordPlayCompletesFirstGroupIndependentOfHomePage() throws {
        let sessionA = "plan-complete-a-\(UUID().uuidString.prefix(8))"
        try makeRealCompletedSession(id: sessionA, name: "26.11.01 完成检查甲")
        let committed = try XCTUnwrap(
            SessionRecordManager.commitPlayPlanSnapshot(
                groups: [
                    makeGroup(day: "26.11.01", [(sessionA, .unplayed)]),
                    makeGroup(day: "26.11.02", [("ghost-b", .unplayed)]),
                ],
                completedDay: nil,
                generatedAt: fixedNow,
                defaults: defaults
            )
        )
        // 完成检查流水消费同一注入存储中的播放计划开关
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        PlayHistoryManager.shared.planSnapshotDefaults = defaults
        defer {
            PlayHistoryManager.shared.planSnapshotDefaults = .standard
            createdSessionIds = []
        }

        PlayHistoryManager.shared.recordPlay(sessionId: sessionA, name: "完成检查甲", playedAt: Date())
        let committedRevision = try XCTUnwrap(waitForSnapshotCommit(), "完成检查应触发一次快照提交")
        XCTAssertNotEqual(committedRevision, committed.revision, "完成升序提交生成新修订")

        guard case .valid(let snapshot) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            return XCTFail("完成升序后快照应保持有效")
        }
        XCTAssertEqual(snapshot.revision, committedRevision)
        XCTAssertEqual(snapshot.completedDay, SessionRecordManager.playPlanDayString(for: Date(), calendar: Calendar.current))
        // 第 1 组整组删除，剩余组前移，不补组
        XCTAssertEqual(snapshot.groups.count, 1)
        XCTAssertEqual(snapshot.groups.first?.members.first?.id, "ghost-b")

        // 历史追加保留一次，playHistoryDidUpdate 通知照常发布
        let stats = SessionRecordManager.shared.loadPlayStats(sessionIds: [sessionA])
        XCTAssertEqual(stats[sessionA]?.playCount, 1)
    }

    /// 测试：第 1 组未播成员未全部播完时不提交，修订与分组保持原值，历史追加保留
    @MainActor
    func testRecordPlayKeepsSnapshotWhenFirstGroupHasRemainingUnplayed() throws {
        let sessionA = "plan-remain-a-\(UUID().uuidString.prefix(8))"
        let sessionB = "plan-remain-b-\(UUID().uuidString.prefix(8))"
        try makeRealCompletedSession(id: sessionA, name: "26.11.01 未完检查甲")
        try makeRealCompletedSession(id: sessionB, name: "26.11.01 未完检查乙")
        let committed = try XCTUnwrap(
            SessionRecordManager.commitPlayPlanSnapshot(
                groups: [
                    makeGroup(day: "26.11.01", [(sessionA, .unplayed), (sessionB, .unplayed)]),
                    makeGroup(day: "26.11.02", [("ghost-c", .unplayed)]),
                ],
                completedDay: nil,
                generatedAt: fixedNow,
                defaults: defaults
            )
        )
        // 完成检查流水消费同一注入存储中的播放计划开关
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        PlayHistoryManager.shared.planSnapshotDefaults = defaults
        defer {
            PlayHistoryManager.shared.planSnapshotDefaults = .standard
            createdSessionIds = []
        }

        PlayHistoryManager.shared.recordPlay(sessionId: sessionA, name: "未完检查甲", playedAt: Date())
        drainCompletionPipeline()

        guard case .valid(let snapshot) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            return XCTFail("未完成时快照应保持有效")
        }
        XCTAssertEqual(snapshot.revision, committed.revision)
        XCTAssertNil(snapshot.completedDay)
        XCTAssertEqual(snapshot.groups.count, 2)
        XCTAssertEqual(snapshot.groups.first?.members.count, 2)

        // 历史追加保留一次
        let stats = SessionRecordManager.shared.loadPlayStats(sessionIds: [sessionA])
        XCTAssertEqual(stats[sessionA]?.playCount, 1)
    }

    /// 测试：重叠事件中最新检查覆盖旧结果，最终按最新统计提交一次
    @MainActor
    func testOverlappingRecordPlayEventsCommitLatestCompletionOnly() throws {
        let sessionA = "plan-race-a-\(UUID().uuidString.prefix(8))"
        let sessionB = "plan-race-b-\(UUID().uuidString.prefix(8))"
        try makeRealCompletedSession(id: sessionA, name: "26.11.01 竞态检查甲")
        try makeRealCompletedSession(id: sessionB, name: "26.11.01 竞态检查乙")
        _ = try XCTUnwrap(
            SessionRecordManager.commitPlayPlanSnapshot(
                groups: [
                    makeGroup(day: "26.11.01", [(sessionA, .unplayed), (sessionB, .unplayed)]),
                    makeGroup(day: "26.11.02", [("ghost-c", .unplayed)]),
                ],
                completedDay: nil,
                generatedAt: fixedNow,
                defaults: defaults
            )
        )
        // 完成检查流水消费同一注入存储中的播放计划开关
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        PlayHistoryManager.shared.planSnapshotDefaults = defaults
        defer {
            PlayHistoryManager.shared.planSnapshotDefaults = .standard
            createdSessionIds = []
        }

        // 同一运行循环内连续触发两次记录，先触发的检查不得以早到的旧统计覆盖最新读取
        PlayHistoryManager.shared.recordPlay(sessionId: sessionA, name: "竞态检查甲", playedAt: Date())
        PlayHistoryManager.shared.recordPlay(sessionId: sessionB, name: "竞态检查乙", playedAt: Date())
        _ = waitForSnapshotCommit()
        drainCompletionPipeline()

        guard case .valid(let snapshot) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            return XCTFail("完成升序后快照应保持有效")
        }
        XCTAssertEqual(snapshot.completedDay, SessionRecordManager.playPlanDayString(for: Date(), calendar: Calendar.current))
        XCTAssertEqual(snapshot.groups.count, 1)
        XCTAssertEqual(snapshot.groups.first?.members.first?.id, "ghost-c")
        XCTAssertEqual(snapshot.groups.first?.members.count, 1)
    }

    /// 测试：导入与重置通知只触发派生刷新，不得通过刷新触发完成提交；真实播放仍可完成
    @MainActor
    func testImportAndResetNotificationsDoNotTriggerCompletionCommit() throws {
        let sessionA = "plan-import-a-\(UUID().uuidString.prefix(8))"
        try makeRealCompletedSession(id: sessionA, name: "26.11.01 导入检查甲")
        // 模拟已导入的历史：绕过 recordPlay 直接追加播放事件
        SessionRecordManager.shared.addPlayEvent(sessionId: sessionA, timestamp: Date(), identity: "导入")
        let committed = try XCTUnwrap(
            SessionRecordManager.commitPlayPlanSnapshot(
                groups: [
                    makeGroup(day: "26.11.01", [(sessionA, .unplayed)]),
                    makeGroup(day: "26.11.02", [("ghost-b", .unplayed)]),
                ],
                completedDay: nil,
                generatedAt: fixedNow,
                defaults: defaults
            )
        )
        // 完成检查流水消费同一注入存储中的播放计划开关
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        PlayHistoryManager.shared.planSnapshotDefaults = defaults
        defer {
            PlayHistoryManager.shared.planSnapshotDefaults = .standard
            createdSessionIds = []
        }

        // 导入与播放统计刷新通知不得触发完成提交
        NotificationCenter.default.post(name: Constants.NotificationNames.sessionsDidImport, object: nil)
        NotificationCenter.default.post(name: Constants.NotificationNames.playHistoryDidUpdate, object: nil)
        drainCompletionPipeline()

        guard case .valid(let snapshot) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            return XCTFail("导入后快照应保持有效")
        }
        XCTAssertEqual(snapshot.revision, committed.revision)
        XCTAssertNil(snapshot.completedDay)
        XCTAssertEqual(snapshot.groups.count, 2)

        // 真实播放仍可完成
        PlayHistoryManager.shared.recordPlay(sessionId: sessionA, name: "导入检查甲", playedAt: Date())
        _ = waitForSnapshotCommit()
        guard case .valid(let completedSnapshot) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            return XCTFail("完成升序后快照应保持有效")
        }
        XCTAssertEqual(completedSnapshot.completedDay, SessionRecordManager.playPlanDayString(for: Date(), calendar: Calendar.current))
        XCTAssertEqual(completedSnapshot.groups.count, 1)
    }

    /// 测试：总开关关闭时完成检查走快速路径，不提交且快照冻结；重新开启后的首次播放事件补上检查
    @MainActor
    func testCompletionPipelineSkipsWhileMasterSwitchOff() throws {
        let sessionA = "plan-switch-a-\(UUID().uuidString.prefix(8))"
        try makeRealCompletedSession(id: sessionA, name: "26.11.01 开关检查甲")
        let committed = try XCTUnwrap(
            SessionRecordManager.commitPlayPlanSnapshot(
                groups: [
                    makeGroup(day: "26.11.01", [(sessionA, .unplayed)]),
                    makeGroup(day: "26.11.02", [("ghost-b", .unplayed)]),
                ],
                completedDay: nil,
                generatedAt: fixedNow,
                defaults: defaults
            )
        )
        PlayHistoryManager.shared.planSnapshotDefaults = defaults
        defer {
            PlayHistoryManager.shared.planSnapshotDefaults = .standard
            createdSessionIds = []
        }

        // 开关关闭：首组全部播完也不捕获、不读统计、不提交
        defaults.set(false, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        PlayHistoryManager.shared.recordPlay(sessionId: sessionA, name: "开关检查甲", playedAt: Date())
        drainCompletionPipeline()

        guard case .valid(let frozen) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            return XCTFail("开关关闭期间快照应保持有效")
        }
        XCTAssertEqual(frozen.revision, committed.revision)
        XCTAssertNil(frozen.completedDay)
        XCTAssertEqual(frozen.groups.count, 2)
        // 历史追加不受开关影响
        let offStats = SessionRecordManager.shared.loadPlayStats(sessionIds: [sessionA])
        XCTAssertEqual(offStats[sessionA]?.playCount, 1)

        // 重新开启后再次真实播放：首次历史更新自然补上完成检查
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        PlayHistoryManager.shared.recordPlay(sessionId: sessionA, name: "开关检查甲", playedAt: Date())
        _ = waitForSnapshotCommit()

        guard case .valid(let completed) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            return XCTFail("重新开启后完成升序应提交")
        }
        XCTAssertEqual(completed.completedDay, SessionRecordManager.playPlanDayString(for: Date(), calendar: Calendar.current))
        XCTAssertEqual(completed.groups.count, 1)
        XCTAssertEqual(completed.groups.first?.members.first?.id, "ghost-b")
        let onStats = SessionRecordManager.shared.loadPlayStats(sessionIds: [sessionA])
        XCTAssertEqual(onStats[sessionA]?.playCount, 2)
    }


    /// 测试：请求 A 取消后请求 B 获取互斥；A 迟到回调不发布结果且不释放 B 的互斥
    func testPlanRequestCoordinatorHandsMutexToSecondRequestAfterCancel() {
        var coordinator = PlanPlaybackRequestCoordinator()
        XCTAssertNil(coordinator.currentToken)

        let tokenA = coordinator.beginRequest()
        XCTAssertTrue(coordinator.isCurrent(tokenA))

        // 取消请求 A：仍持有互斥，调用方需释放
        XCTAssertTrue(coordinator.cancel(tokenA))
        XCTAssertNil(coordinator.currentToken)
        XCTAssertFalse(coordinator.isCurrent(tokenA))

        // 请求 B 获取互斥，令牌不与 A 复用
        let tokenB = coordinator.beginRequest()
        XCTAssertNotEqual(tokenB, tokenA)
        XCTAssertTrue(coordinator.isCurrent(tokenB))

        // A 的迟到回调：消费失败不发布结果，也不释放 B 持有的互斥
        XCTAssertFalse(coordinator.consume(tokenA))
        XCTAssertTrue(coordinator.isCurrent(tokenB))

        // B 正常发布：消费成功后互斥交给播放器，事后取消不再释放
        XCTAssertTrue(coordinator.consume(tokenB))
        XCTAssertNil(coordinator.currentToken)
        XCTAssertFalse(coordinator.cancel(tokenB))
    }

    /// 测试：取消不存在的令牌不释放互斥，消费后令牌不再可用
    func testPlanRequestCoordinatorIgnoresUnknownTokens() {
        var coordinator = PlanPlaybackRequestCoordinator()
        let foreign = PlanPlaybackRequestToken(rawValue: UUID())

        XCTAssertFalse(coordinator.cancel(foreign))
        XCTAssertFalse(coordinator.consume(foreign))

        let token = coordinator.beginRequest()
        XCTAssertTrue(coordinator.consume(token))
        // 已消费令牌再次取消与消费均失败
        XCTAssertFalse(coordinator.cancel(token))
        XCTAssertFalse(coordinator.consume(token))
    }

    // MARK: - Helper

    private func makeMetadata(id: String, name: String, createdAt: Date? = nil, makeStatus: MakeStatus? = nil) -> SessionRecordMetadata {
        let date = createdAt ?? Date()
        return SessionRecordMetadata(
            id: id, name: name, createdAt: date, updatedAt: date,
            totalImageCount: 1, validImageCount: 1, textLength: 100,
            audioDuration: 10, avatarImageIndex: 0, storageSize: 1000,
            makeStatus: makeStatus
        )
    }
}

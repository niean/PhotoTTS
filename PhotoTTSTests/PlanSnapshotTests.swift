import XCTest
@testable import PhotoTTS

// 播放计划分组快照测试：持久化与错误路径、生成采样、重选、完成升序
// 每个用例使用独立 UUID suite 隔离偏好存储，随机源与日历全部注入，不共享 .standard
@MainActor
final class PlanSnapshotTests: XCTestCase {

    private var suiteName: String?
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let name = "PlanSnapshotTests-\(UUID().uuidString)"
        suiteName = name
        defaults = UserDefaults(suiteName: name)
    }

    override func tearDownWithError() throws {
        if let name = suiteName {
            defaults.removePersistentDomain(forName: name)
        }
        defaults = nil
        suiteName = nil
        try super.tearDownWithError()
    }

    // MARK: - 夹具

    private var snapshotKey: String { Constants.UserDefaultsKeys.playPlanSnapshot }

    /// 随当前时区的固定日历，保证与名称前缀解析（同样使用当前时区）一致
    private let fixedCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        return calendar
    }()

    private let fixedNow = Date(timeIntervalSince1970: 1_765_000_000)

    private struct TestEncodeError: Error {}

    /// 构造元数据夹具（同 PlanSupplementTests 模式），时长默认 600 秒
    private func makeMetadata(
        id: String,
        name: String,
        makeStatus: MakeStatus? = nil,
        audioDuration: TimeInterval = 600
    ) -> SessionRecordMetadata {
        let date = Date(timeIntervalSince1970: 1_800_000)
        return SessionRecordMetadata(
            id: id, name: name, createdAt: date, updatedAt: date,
            totalImageCount: 1, validImageCount: 1, textLength: 100,
            audioDuration: audioDuration, avatarImageIndex: 0, storageSize: 1000,
            makeStatus: makeStatus
        )
    }

    /// 记录名称：日期前缀 + 标题
    private func planName(_ day: String, _ title: String) -> String { "\(day) \(title)" }

    /// 由名称前缀推导的本地日 startOfDay，作为预期分组键
    private func dayStart(of day: String) -> Date {
        fixedCalendar.startOfDay(for: makeMetadata(id: "probe-\(day)", name: planName(day, "基准")).namePrefixDate)
    }

    /// 构造播放统计映射
    private func stats(_ pairs: [(String, Int)]) -> [String: PlayStatInfo] {
        Dictionary(uniqueKeysWithValues: pairs.map { ($0.0, PlayStatInfo(lastPlayedAt: fixedNow, playCount: $0.1)) })
    }

    /// 构造分组夹具；day 为 nil 表示纯已播组
    private func makeGroup(day: String?, _ members: [(String, PlayPlanMemberKind)]) -> PlayPlanSnapshotGroup {
        PlayPlanSnapshotGroup(
            dayStart: day.map { dayStart(of: $0) },
            members: members.map { PlayPlanSnapshotMember(id: $0.0, kind: $0.1) }
        )
    }

    private func encodePayload(_ snapshot: PlayPlanSnapshot) -> Data {
        // 与生产编码策略一致（秒级时间戳），保证预置载荷可被 loadPlayPlanSnapshot 正确解码
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try! encoder.encode(snapshot)
    }

    private func makeSnapshot(
        groups: [PlayPlanSnapshotGroup],
        completedDay: String? = nil,
        generatedAt: Date? = nil
    ) -> PlayPlanSnapshot {
        PlayPlanSnapshot(
            version: PlayPlanSnapshotFormat.current,
            revision: "rev-\(UUID().uuidString)",
            generatedAt: generatedAt ?? fixedNow,
            completedDay: completedDay,
            groups: groups
        )
    }

    /// 预置原始载荷（绕过提交入口，用于注入非法载荷）
    private func seedRawPayload(_ snapshot: PlayPlanSnapshot) {
        defaults.set(encodePayload(snapshot), forKey: snapshotKey)
    }

    /// 经真实提交入口预置一份快照
    @discardableResult
    private func seedSnapshot(groups: [PlayPlanSnapshotGroup], completedDay: String? = nil) throws -> PlayPlanSnapshot {
        try XCTUnwrap(
            SessionRecordManager.commitPlayPlanSnapshot(
                groups: groups, completedDay: completedDay, generatedAt: fixedNow, defaults: defaults
            )
        )
    }

    /// 收集快照提交通知的修订标识（复用 withCommitNotifications 的观察者样板）
    private func collectCommitNotifications(_ body: () -> Void) -> [String] {
        withCommitNotifications(body).revisions
    }

    /// 执行闭包并返回其结果与期间发布的提交通知修订
    private func withCommitNotifications<Result>(_ body: () -> Result) -> (result: Result, revisions: [String]) {
        var revisions: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidCommit,
            object: nil,
            queue: nil
        ) { note in
            revisions.append(note.userInfo?["revision"] as? String ?? "")
        }
        let result = body()
        NotificationCenter.default.removeObserver(observer)
        return (result, revisions)
    }

    /// 已存储的原始载荷字节
    private func storedPayload() -> Data? {
        defaults.object(forKey: snapshotKey) as? Data
    }

    /// 注入随机序列，耗尽后回退 0.5
    private func randomSequence(_ values: [Double]) -> () -> Double {
        var iterator = values.makeIterator()
        return { iterator.next() ?? 0.5 }
    }

    // MARK: - 读取：缺键、有效与无效

    /// 测试：缺键返回 missing
    func testLoadReturnsMissingWhenKeyAbsent() {
        XCTAssertEqual(SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults), .missing)
    }

    /// 测试：提交后读取返回有效快照且内容一致
    func testLoadReturnsValidAfterCommit() throws {
        let snapshot = try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(snapshot)
        )
    }

    /// 测试：非 Data 载荷按无效处理且原样保留
    func testLoadRejectsNonDataPayloadAndPreservesBytes() {
        defaults.set("plain string", forKey: snapshotKey)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.notData)
        )
        XCTAssertFalse(defaults.object(forKey: snapshotKey) is Data)
    }

    /// 测试：未知版本按无效处理
    func testLoadRejectsUnknownVersion() {
        defaults.set(Data("{\"version\":999}".utf8), forKey: snapshotKey)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.unknownVersion)
        )
    }

    /// 测试：无法解码的载荷按无效处理
    func testLoadRejectsUndecodablePayload() {
        defaults.set(Data("not json".utf8), forKey: snapshotKey)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.decodeFailed)
        )

        defaults.set(Data(), forKey: snapshotKey)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.decodeFailed)
        )
    }

    /// 测试：零组按无效处理
    func testLoadRejectsZeroGroups() {
        seedRawPayload(makeSnapshot(groups: []))
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.zeroGroups)
        )
    }

    /// 测试：空成员 ID 按无效处理
    func testLoadRejectsEmptyMemberId() {
        seedRawPayload(makeSnapshot(groups: [makeGroup(day: "26.01.01", [("", .unplayed)])]))
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.emptyMemberId)
        )
    }

    /// 测试：纯已播组出现在日期组之前按结构异常处理
    func testLoadRejectsPurePlayedGroupBeforeDatedGroup() {
        let groups = [
            makeGroup(day: nil, [("p1", .played)]),
            makeGroup(day: "26.01.01", [("u1", .unplayed)]),
        ]
        seedRawPayload(makeSnapshot(groups: groups))
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.invalidGroupStructure)
        )
    }

    /// 测试：日期组日期重复或倒序按结构异常处理
    func testLoadRejectsUnorderedDuplicateDateGroups() {
        let unordered = [
            makeGroup(day: "26.01.02", [("u2", .unplayed)]),
            makeGroup(day: "26.01.01", [("u1", .unplayed)]),
        ]
        seedRawPayload(makeSnapshot(groups: unordered))
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.invalidGroupStructure)
        )

        let duplicated = [
            makeGroup(day: "26.01.01", [("u1", .unplayed)]),
            makeGroup(day: "26.01.01", [("u1b", .unplayed)]),
        ]
        defaults.removeObject(forKey: snapshotKey)
        seedRawPayload(makeSnapshot(groups: duplicated))
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.invalidGroupStructure)
        )
    }

    /// 测试：日期组无成员按结构异常处理
    func testLoadRejectsEmptyDatedGroup() {
        seedRawPayload(makeSnapshot(groups: [makeGroup(day: "26.01.01", [])]))
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.invalidGroupStructure)
        )
    }

    /// 测试：完成升序后的非零小快照合法；完成标记不匹配今天不参与结构校验
    func testLoadAcceptsSmallSnapshotWithStaleCompletedDay() {
        let snapshot = makeSnapshot(
            groups: [
                makeGroup(day: "26.01.01", [("u1", .unplayed)]),
                makeGroup(day: nil, [("p1", .played)]),
            ],
            completedDay: "2000-01-01"
        )
        seedRawPayload(snapshot)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(snapshot)
        )
    }

    // MARK: - 集中提交

    /// 测试：提交返回快照并落盘（读取与返回一致），每次提交生成新修订
    func testCommitPersistsSnapshotWithNewRevisionEachTime() throws {
        let first = try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(first)
        )

        let second = SessionRecordManager.commitPlayPlanSnapshot(
            groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])],
            completedDay: nil,
            generatedAt: fixedNow,
            defaults: defaults
        )
        let reloaded = try XCTUnwrap(second)
        XCTAssertNotEqual(reloaded.revision, first.revision)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(reloaded)
        )
    }

    /// 测试：成功提交恰好发布一条通知且携带新修订
    func testCommitPostsSingleNotificationWithRevision() throws {
        let revisions = collectCommitNotifications {
            _ = SessionRecordManager.commitPlayPlanSnapshot(
                groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])],
                completedDay: nil,
                generatedAt: fixedNow,
                defaults: defaults
            )
        }
        XCTAssertEqual(revisions.count, 1)
        let snapshot = try XCTUnwrap(SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults))
        if case .valid(let loaded) = snapshot {
            XCTAssertEqual(revisions.first, loaded.revision)
        } else {
            XCTFail("提交后应读到有效快照")
        }
    }

    /// 测试：编码失败保留旧字节且不发布通知
    func testCommitEncodeFailureKeepsOldBytesAndSkipsNotification() throws {
        let old = try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let oldBytes = try XCTUnwrap(storedPayload())

        let revisions = collectCommitNotifications {
            let result = SessionRecordManager.commitPlayPlanSnapshot(
                groups: [makeGroup(day: "26.01.01", [("u2", .unplayed)])],
                completedDay: nil,
                generatedAt: fixedNow,
                defaults: defaults,
                encodePayload: { _ in throw TestEncodeError() }
            )
            XCTAssertNil(result)
        }
        XCTAssertEqual(revisions, [])
        XCTAssertEqual(storedPayload(), oldBytes)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(old)
        )
    }

    /// 测试：默认禁止零组提交
    func testCommitRejectsZeroGroupsByDefault() throws {
        let old = try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let oldBytes = try XCTUnwrap(storedPayload())

        let revisions = collectCommitNotifications {
            let result = SessionRecordManager.commitPlayPlanSnapshot(
                groups: [], completedDay: nil, generatedAt: fixedNow, defaults: defaults
            )
            XCTAssertNil(result)
        }
        XCTAssertEqual(revisions, [])
        XCTAssertEqual(storedPayload(), oldBytes)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(old)
        )
    }

    /// 测试：完成升序路径允许零组提交（读取时按无效处理）
    func testCommitAllowsZeroGroupsForCompletionPath() {
        let revisions = collectCommitNotifications {
            let result = SessionRecordManager.commitPlayPlanSnapshot(
                groups: [], completedDay: "2026-12-13", generatedAt: fixedNow,
                defaults: defaults, allowZeroGroups: true
            )
            XCTAssertNotNil(result)
        }
        XCTAssertEqual(revisions.count, 1)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.zeroGroups)
        )
    }

    // MARK: - 生成：资格与日期分组

    /// 测试：8 个含合格未播的日期生成 8 组（超过 7 组扩展），按日期从老到新排列，
    /// 输入乱序与超过 30 天的记录不影响结果
    func testGenerationGroupsEightDatesOldestFirstRegardlessOfInputOrder() {
        let days = ["26.01.01", "26.01.02", "26.01.03", "26.01.04", "26.01.05", "26.01.06", "26.01.07", "25.11.20"]
        let metadataList = days.enumerated().reversed().map { offset, day in
            makeMetadata(id: "u\(offset)", name: planName(day, "书\(offset)"))
        }

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: [:], targetCount: 2,
            calendar: fixedCalendar, randomDouble: { 0.5 }
        )

        let expectedDays = (["25.11.20"] + days.prefix(7)).map { dayStart(of: $0) }
        XCTAssertEqual(groups.count, 8)
        XCTAssertEqual(groups.map(\.dayStart), expectedDays)
        for group in groups {
            XCTAssertEqual(group.members.count, 1)
            XCTAssertEqual(group.members.first?.kind, .unplayed)
        }
    }

    /// 测试：生成排除默认会话、未命名、制作中与未完成记录，旧版 nil 状态视为完成，
    /// 按正数播放次数区分已播与未播，重复 ID 保留首现
    func testGenerationFiltersIneligibleAndClassifiesByPlayCount() {
        let metadataList: [SessionRecordMetadata] = [
            makeMetadata(id: "played", name: planName("26.01.01", "已播书"), makeStatus: .completed),
            makeMetadata(id: "unplayed", name: planName("26.01.01", "未播书")),
            makeMetadata(id: "old-nil", name: planName("26.01.02", "旧数据")),
            makeMetadata(id: "m", name: planName("26.01.02", "制作中"), makeStatus: .making),
            makeMetadata(id: "i", name: planName("26.01.02", "未完成"), makeStatus: .incomplete),
            makeMetadata(id: Constants.DefaultSession.id, name: planName("26.01.02", "默认")),
            makeMetadata(id: "u", name: planName("26.01.03", "未命名")),
            makeMetadata(id: "z", name: planName("26.01.03", "zero-count")),
            makeMetadata(id: "dup", name: planName("26.01.03", "alpha-first")),
            makeMetadata(id: "dup", name: planName("26.01.04", "alpha-second")),
        ]
        let statsMap = stats([
            ("played", 3), ("m", 2), ("i", 2),
            (Constants.DefaultSession.id, 2), ("u", 2), ("z", 0),
        ])

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 2,
            calendar: fixedCalendar, randomDouble: { 0 }
        )

        // 三个未播日期组（26.01.04 不存在：重复 ID 保留首现），其余为纯已播组
        XCTAssertEqual(groups.count, Constants.PlayPlanQueue.minGroupCount)
        XCTAssertEqual(
            groups.prefix(3).map(\.dayStart),
            [dayStart(of: "26.01.01"), dayStart(of: "26.01.02"), dayStart(of: "26.01.03")]
        )
        XCTAssertEqual(groups[0].members.first?.id, "unplayed")
        XCTAssertEqual(groups[0].members.first?.kind, .unplayed)
        XCTAssertEqual(groups[1].members.first?.id, "old-nil")
        XCTAssertEqual(groups[2].members.map(\.id), ["dup", "z"])
        XCTAssertEqual(groups[2].members.map(\.kind), [.unplayed, .unplayed])

        // 唯一合格已播候选 played 在各组重复出现（池每轮耗尽后重开），不合格 ID 不出现
        let allIdSet = Set(groups.flatMap { $0.members.map(\.id) })
        for ineligible in ["m", "i", Constants.DefaultSession.id, "u"] {
            XCTAssertFalse(allIdSet.contains(ineligible), "不合格 ID 出现在分组: \(ineligible)，全部: \(allIdSet.sorted())")
        }
        XCTAssertTrue(allIdSet.contains("played"))
        XCTAssertTrue(groups.dropFirst(3).allSatisfy { !$0.members.isEmpty })
    }

    /// 测试：组内未播沿用 .list 基准比较（系列、名称），基准等价时按 ID 升序决胜
    func testGenerationOrdersMembersByListRuleWithIdTiebreak() {
        let metadataList = [
            makeMetadata(id: "b", name: planName("26.01.01", "aa-x2")),
            makeMetadata(id: "a", name: planName("26.01.01", "aa-x2")),
            makeMetadata(id: "c", name: planName("26.01.01", "bb-y")),
            makeMetadata(id: "d", name: planName("26.01.01", "aa-x1")),
        ]

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: [:], targetCount: 2,
            calendar: fixedCalendar, randomDouble: { 0.5 }
        )

        XCTAssertEqual(groups.first?.members.map(\.id), ["d", "a", "b", "c"])
    }

    // MARK: - 生成：数量、轮次、权重与时长

    /// 测试：未播数小于 N 补已播至 N；等于 N 不加已播；大于 N 完整保留全部未播
    /// （即使组总时长超过上限），其余以纯已播组填充到最少组数
    func testGenerationKeepsAllUnplayedAndSupplementsBelowTarget() {
        let metadataList = [
            makeMetadata(id: "one", name: planName("26.01.01", "one")),
            makeMetadata(id: "two-a", name: planName("26.01.02", "two-a")),
            makeMetadata(id: "two-b", name: planName("26.01.02", "two-b")),
            makeMetadata(id: "three-a", name: planName("26.01.03", "three-a"), audioDuration: 1000),
            makeMetadata(id: "three-b", name: planName("26.01.03", "three-b"), audioDuration: 1000),
            makeMetadata(id: "three-c", name: planName("26.01.03", "three-c"), audioDuration: 1000),
            makeMetadata(id: "p1", name: planName("26.06.01", "p1")),
            makeMetadata(id: "p2", name: planName("26.06.01", "p2")),
        ]
        let statsMap = stats([("p1", 1), ("p2", 2)])

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 2,
            calendar: fixedCalendar, randomDouble: { 0 }
        )

        XCTAssertEqual(groups.count, Constants.PlayPlanQueue.minGroupCount)
        XCTAssertEqual(groups[0].members.count, 2)
        XCTAssertEqual(groups[0].members[0].id, "one")
        XCTAssertEqual(groups[0].members[0].kind, .unplayed)
        XCTAssertEqual(groups[0].members[1].kind, .played)
        XCTAssertEqual(groups[0].members[1].id, "p1")
        XCTAssertEqual(groups[1].members.map(\.id), ["two-a", "two-b"])
        XCTAssertEqual(groups[1].members.map(\.kind), [.unplayed, .unplayed])
        XCTAssertEqual(groups[2].members.map(\.id), ["three-a", "three-b", "three-c"])
        XCTAssertEqual(groups[2].members.map(\.kind), [.unplayed, .unplayed, .unplayed])
        // 4 个纯已播组，各补至 N
        let pureGroups = groups.dropFirst(3)
        XCTAssertEqual(pureGroups.count, 4)
        for group in pureGroups {
            XCTAssertNil(group.dayStart)
            XCTAssertEqual(group.members.count, 2)
            XCTAssertTrue(group.members.allSatisfy { $0.kind == .played })
        }
    }

    /// 测试：空库生成 7 个空纯已播组，提交后读取为有效快照
    func testGenerationEmptyLibraryProducesSevenEmptyPurePlayedGroups() throws {
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        let snapshot = try XCTUnwrap(
            SessionRecordManager.generatePlayPlanSnapshot(
                metadata: [], statsMap: [:], targetCount: 2,
                calendar: fixedCalendar, now: fixedNow, defaults: defaults
            )
        )
        XCTAssertEqual(snapshot.groups.count, Constants.PlayPlanQueue.minGroupCount)
        for group in snapshot.groups {
            XCTAssertNil(group.dayStart)
            XCTAssertTrue(group.members.isEmpty)
        }
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(snapshot)
        )
    }

    /// 测试：无合格已播候选时保留实际填入的成员，纯已播组保留展示位
    func testGenerationLeavesPositionsUnfilledWhenNoPlayedCandidates() {
        let metadataList = [
            makeMetadata(id: "u1", name: planName("26.01.01", "书一")),
            makeMetadata(id: "u2", name: planName("26.01.02", "书二")),
        ]

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: [:], targetCount: 2,
            calendar: fixedCalendar, randomDouble: { 0.5 }
        )

        XCTAssertEqual(groups.count, Constants.PlayPlanQueue.minGroupCount)
        XCTAssertEqual(groups[0].members.map(\.id), ["u1"])
        XCTAssertEqual(groups[1].members.map(\.id), ["u2"])
        for group in groups.dropFirst(2) {
            XCTAssertTrue(group.members.isEmpty)
        }
    }

    /// 测试：加权采样概率边界，权重 1/2 与 1/6 的占比 0.75 两侧分别命中
    func testGenerationWeightedSamplingBoundary() {
        let metadataList = [
            makeMetadata(id: "c1", name: planName("26.01.01", "候选一")),
            makeMetadata(id: "c5", name: planName("26.01.01", "候选五")),
        ]
        let statsMap = stats([("c1", 1), ("c5", 5)])

        // 无未播候选（两条均已播）→ 7 个纯已播组，首个已播位置由首个随机值决定
        let low = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 1,
            calendar: fixedCalendar, randomDouble: randomSequence([0.74])
        )
        XCTAssertEqual(low.first?.members.first?.id, "c1")

        let high = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 1,
            calendar: fixedCalendar, randomDouble: randomSequence([0.76])
        )
        XCTAssertEqual(high.first?.members.first?.id, "c5")
    }

    /// 测试：抽取后按剩余权重重新累计
    func testGenerationRescalesWeightsAfterPick() {
        let metadataList = [
            makeMetadata(id: "c1", name: planName("26.01.01", "候选一")),
            makeMetadata(id: "c2", name: planName("26.01.01", "候选二")),
            makeMetadata(id: "c5", name: planName("26.01.01", "候选五")),
        ]
        let statsMap = stats([("c1", 1), ("c2", 2), ("c5", 5)])

        // 无未播 → 7 个纯已播组各 1 位；前两次抽取使用随机序列 [0, 0.60]
        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 1,
            calendar: fixedCalendar, randomDouble: randomSequence([0, 0.60])
        )
        XCTAssertEqual(groups[0].members.first?.id, "c1")
        XCTAssertEqual(groups[1].members.first?.id, "c2")
    }

    /// 测试：同一轮内无放回（同组内不重复）
    func testGenerationKeepsRoundUniqueWithoutReplacement() {
        let metadataList = [
            makeMetadata(id: "c1", name: planName("26.01.01", "候选一")),
            makeMetadata(id: "c2", name: planName("26.01.01", "候选二")),
        ]
        let statsMap = stats([("c1", 1), ("c2", 2)])

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 2,
            calendar: fixedCalendar, randomDouble: { 0.5 }
        )
        for group in groups {
            let playedIds = group.members.filter { $0.kind == .played }.map(\.id)
            XCTAssertEqual(Set(playedIds).count, playedIds.count, "同一轮内抽取不应重复")
        }
    }

    /// 测试：池耗尽后才重开下一轮，允许跨轮重复
    func testGenerationRestartsPoolAfterExhaustionWithRepeat() {
        let metadataList = [
            makeMetadata(id: "solo", name: planName("26.01.01", "唯一候选")),
        ]
        let statsMap = stats([("solo", 1)])

        // 7 个纯已播组各 1 位，唯一候选在每轮耗尽后重复出现
        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 1,
            calendar: fixedCalendar, randomDouble: { 0.5 }
        )
        XCTAssertEqual(groups.count, Constants.PlayPlanQueue.minGroupCount)
        for group in groups {
            XCTAssertEqual(group.members.map(\.id), ["solo"])
            XCTAssertEqual(group.members.first?.kind, .played)
        }
    }

    /// 测试：Int.max 播放次数权重有限，不发生溢出
    func testGenerationWeightHandlesMaxPlayCountWithoutOverflow() {
        let metadataList = [
            makeMetadata(id: "big", name: planName("26.01.01", "大次数")),
            makeMetadata(id: "c1", name: planName("26.01.01", "候选一")),
        ]
        let statsMap = stats([("big", Int.max), ("c1", 1)])

        let candidates = SessionRecordManager.eligibleSupplementCandidates(in: metadataList, statsMap: statsMap)
        XCTAssertEqual(candidates.count, 2)
        for candidate in candidates {
            XCTAssertTrue(candidate.weight.isFinite)
        }

        // dart=0 恒命中池首位（播放次数最小的候选一），采样全程有限
        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 1,
            calendar: fixedCalendar, randomDouble: { 0 }
        )
        XCTAssertEqual(groups.first?.members.first?.id, "c1")
    }

    /// 测试：优先在加入后组总时长不超上限的候选中抽取
    func testGenerationPrefersDurationFittingCandidates() {
        let metadataList = [
            makeMetadata(id: "base", name: planName("26.01.01", "长未播"), audioDuration: 1700),
            makeMetadata(id: "pLong", name: planName("26.06.01", "pLong"), audioDuration: 600),
            makeMetadata(id: "pShort", name: planName("26.06.01", "pShort"), audioDuration: 60),
        ]
        let statsMap = stats([("pLong", 1), ("pShort", 5)])

        // pLong 池序在前且权重更大，但加入后超 1800 秒，应优先抽 pShort
        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 2,
            calendar: fixedCalendar, randomDouble: randomSequence([0])
        )
        XCTAssertEqual(groups.first?.members.map(\.id), ["base", "pShort"])
    }

    /// 测试：无满足时长的候选时仍补足到 N，不留空位
    func testGenerationFallsBackWhenNoDurationFittingCandidate() {
        let metadataList = [
            makeMetadata(id: "base", name: planName("26.01.01", "长未播"), audioDuration: 1700),
            makeMetadata(id: "pLong", name: planName("26.06.01", "pLong"), audioDuration: 600),
        ]
        let statsMap = stats([("pLong", 1)])

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 2,
            calendar: fixedCalendar, randomDouble: randomSequence([0])
        )
        XCTAssertEqual(groups.first?.members.map(\.id), ["base", "pLong"])
    }

    /// 测试：时长缺失、非有限或负值按零处理
    func testGenerationTreatsInvalidDurationAsZero() {
        let metadataList = [
            makeMetadata(id: "base", name: planName("26.01.01", "临界未播"), audioDuration: 1800),
            makeMetadata(id: "pInf", name: planName("26.06.01", "pInf"), audioDuration: .infinity),
            makeMetadata(id: "pNeg", name: planName("26.06.01", "pNeg"), audioDuration: -100),
        ]
        // 两条已播记录时长均按零处理，加入后仍不超上限；N=3 补 2 个已播
        let statsMap = stats([("pInf", 1), ("pNeg", 2)])

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 3,
            calendar: fixedCalendar, randomDouble: randomSequence([0, 0])
        )
        XCTAssertEqual(groups.first?.members.map(\.id), ["base", "pInf", "pNeg"])
    }

    // MARK: - 默认未播日期分组

    /// 测试：默认分组仅含合格未播记录，按本地日从老到新分组，组内沿用未播成员排序
    func testBuildDefaultUnreadDateGroupsGroupsUnreadByDayAscending() {
        let metadataList = [
            makeMetadata(id: "u2", name: planName("26.12.10", "童话B-二"), makeStatus: .completed),
            makeMetadata(id: "s1", name: planName("26.12.10", "童话A-一"), makeStatus: .completed),
            makeMetadata(id: "p1", name: planName("26.12.09", "已播"), makeStatus: .completed),
            makeMetadata(id: "u1", name: planName("26.12.08", "童话A-三"), makeStatus: .completed),
            makeMetadata(id: "incomplete", name: planName("26.12.07", "未完成"), makeStatus: .incomplete),
        ]
        let statsMap = stats([("p1", 1)])

        let groups = SessionRecordManager.buildDefaultUnreadDateGroups(
            metadata: metadataList, statsMap: statsMap, calendar: fixedCalendar
        )

        // 仅两个未播日期组，从老到新；已播与未完成不参与
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].dayStart, dayStart(of: "26.12.08"))
        XCTAssertEqual(groups[0].members.map(\.id), ["u1"])
        XCTAssertEqual(groups[1].dayStart, dayStart(of: "26.12.10"))
        // 组内沿用未播成员排序（系列升序）：童话A 的 s1 在童话B 的 u2 前
        XCTAssertEqual(groups[1].members.map(\.id), ["s1", "u2"])
        for group in groups {
            for member in group.members {
                XCTAssertEqual(member.kind, .unplayed)
            }
        }
    }

    /// 测试：全部已播时无默认分组
    func testBuildDefaultUnreadDateGroupsEmptyWhenAllPlayed() {
        let metadataList = [makeMetadata(id: "p1", name: planName("26.12.09", "已播"))]
        let groups = SessionRecordManager.buildDefaultUnreadDateGroups(
            metadata: metadataList, statsMap: stats([("p1", 1)]), calendar: fixedCalendar
        )
        XCTAssertTrue(groups.isEmpty)
    }

    // MARK: - 自动重生成协调器

    /// 测试：资格不满足时不调度生成（防抖窗口内无生成调用）
    func testAutoRegenerateSkipsWhenNotEligible() async throws {
        var generateCount = 0
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.05,
            isEligible: { false },
            generate: { generateCount += 1 }
        )

        coordinator.handleLibraryChanged()
        // 防抖窗口早已过，不应有生成调用
        let exp = expectation(description: "无生成调用")
        exp.isInverted = true
        await fulfillment(of: [exp], timeout: 0.3)
        XCTAssertEqual(generateCount, 0)
    }

    /// 测试：防抖窗口内的多条事件（如传输批量导入）合并为一次生成
    func testAutoRegenerateCoalescesBurstEventsIntoSingleGeneration() async throws {
        var generateCount = 0
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.1,
            isEligible: { true },
            generate: { generateCount += 1 }
        )

        coordinator.handleLibraryChanged()
        coordinator.handleLibraryChanged()
        coordinator.handleLibraryChanged()

        let generated = expectation(description: "一次生成")
        generated.assertForOverFulfill = true
        // 闭包在主 actor 执行，轮询等待首次生成完成
        while generateCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
            if generateCount > 0 { generated.fulfill() }
        }
        await fulfillment(of: [generated], timeout: 2)

        // 窗口后再无第二次生成
        let exp = expectation(description: "无第二次生成")
        exp.isInverted = true
        await fulfillment(of: [exp], timeout: 0.4)
        XCTAssertEqual(generateCount, 1)
    }

    /// 测试：生成期间的新事件记为尾随请求，单飞结束后防抖重跑一次
    func testAutoRegenerateTrailsEventsArrivingDuringGeneration() async throws {
        var generateCount = 0
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.05,
            isEligible: { true },
            generate: { generateCount += 1 }
        )

        // 第一次生成（注入的生成体不回调 generationDidFinish，模拟在途）
        coordinator.handleLibraryChanged()
        let first = expectation(description: "首次生成")
        while generateCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
            if generateCount > 0 { first.fulfill() }
        }
        await fulfillment(of: [first], timeout: 2)

        // 生成期间新事件：只记尾随，不并发生成
        coordinator.handleLibraryChanged()
        let idle = expectation(description: "单飞期间无第二次生成")
        idle.isInverted = true
        await fulfillment(of: [idle], timeout: 0.3)
        XCTAssertEqual(generateCount, 1)

        // 生成结束：尾随请求防抖重跑
        coordinator.generationDidFinish()
        let second = expectation(description: "尾随生成")
        while generateCount < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
            if generateCount >= 2 { second.fulfill() }
        }
        await fulfillment(of: [second], timeout: 2)
        XCTAssertEqual(generateCount, 2)
    }

    // MARK: - 开机一致性检查调度

    /// 测试：开机检查重复调用不重复安排；首次检查与生成均不早于延迟；恰有入口与 beginGeneration 两次资格检查
    func testPerformLaunchCheckSchedulesOnceAndFiresAfterDelay() async throws {
        let admitted = expectation(description: "启动到期")
        let generated = expectation(description: "生成")
        var checks = 0
        var calls = 0
        let enabled = true
        var start: UInt64 = 0
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.05,
            isEligible: {
                checks += 1
                if checks == 1 {
                    XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - start, 100_000_000)
                    admitted.fulfill()
                }
                return enabled
            },
            generate: {
                XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - start, 100_000_000)
                calls += 1
                if calls == 1 { generated.fulfill() } else { XCTFail("重复生成") }
            }
        )
        defer { withExtendedLifetime(coordinator) {} }
        start = DispatchTime.now().uptimeNanoseconds
        coordinator.performLaunchCheck(delay: 0.1)
        coordinator.performLaunchCheck(delay: 0.1)
        await fulfillment(of: [admitted], timeout: 2)
        await fulfillment(of: [generated], timeout: 2)
        coordinator.generationDidFinish()
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(calls, 1)
    }

    /// 测试：延迟窗口内资格由关闭转开启，到期资格满足可生成
    func testPerformLaunchCheckGeneratesWhenEligibilityTurnsOnDuringDelay() async throws {
        let generated = expectation(description: "生成")
        var calls = 0
        var enabled = false
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.01,
            isEligible: { enabled },
            generate: {
                calls += 1
                if calls == 1 { generated.fulfill() } else { XCTFail("重复生成") }
            }
        )
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.performLaunchCheck(delay: 0.1)
        enabled = true
        await fulfillment(of: [generated], timeout: 2)
        coordinator.generationDidFinish()
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(calls, 1)
    }

    /// 测试：到期时资格关闭则不生成，且启动入口不重试；后续直接库事件仍可生成
    func testPerformLaunchCheckSkipsWhenIneligibleAtDeadlineAndDoesNotRetry() async throws {
        var enabled = false
        var generateCount = 0
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.01,
            isEligible: { enabled },
            generate: { generateCount += 1 }
        )
        defer { withExtendedLifetime(coordinator) {} }
        let none = expectation(description: "到期无生成")
        none.isInverted = true
        coordinator.performLaunchCheck(delay: 0.1)
        await fulfillment(of: [none], timeout: 0.35)
        XCTAssertEqual(generateCount, 0)

        // 再开启并重复调用启动入口：单次生命周期已消费，不重试
        enabled = true
        coordinator.performLaunchCheck(delay: 0.1)
        let none2 = expectation(description: "重复调用仍无生成")
        none2.isInverted = true
        await fulfillment(of: [none2], timeout: 0.35)
        XCTAssertEqual(generateCount, 0)

        // 直接库事件可生成
        coordinator.handleLibraryChanged()
        let generated = expectation(description: "库事件可生成")
        while generateCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
            if generateCount > 0 { generated.fulfill() }
        }
        await fulfillment(of: [generated], timeout: 2)
        XCTAssertEqual(generateCount, 1)
    }

    /// 测试：首次资格通过后、防抖窗口内资格转关闭，beginGeneration 复核不通过，零生成
    func testPerformLaunchCheckSkipsWhenIneligibleDuringDebounce() async throws {
        var enabled = true
        var generateCount = 0
        var firstCheckDone = false
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.3,
            isEligible: {
                if !firstCheckDone {
                    firstCheckDone = true
                    enabled = false
                }
                return enabled
            },
            generate: { generateCount += 1 }
        )
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.performLaunchCheck(delay: 0.05)
        let none = expectation(description: "防抖中关闭无生成")
        none.isInverted = true
        await fulfillment(of: [none], timeout: 0.5)
        XCTAssertEqual(generateCount, 0)
    }

    /// 测试：启动检查进入防抖后注入库事件，合并为一次生成，生成距最后事件至少一个防抖窗口
    func testPerformLaunchCheckCoalescesWithLateLibraryEvent() async throws {
        let admitted = expectation(description: "启动到期")
        let generated = expectation(description: "生成")
        var checks = 0
        var calls = 0
        var injectedAt: UInt64 = 0
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.3,
            isEligible: {
                checks += 1
                if checks == 1 { admitted.fulfill() }
                return true
            },
            generate: {
                XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - injectedAt, 300_000_000)
                calls += 1
                if calls == 1 { generated.fulfill() } else { XCTFail("重复生成") }
            }
        )
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.performLaunchCheck(delay: 0.1)
        await fulfillment(of: [admitted], timeout: 2)
        try await Task.sleep(nanoseconds: 100_000_000)
        injectedAt = DispatchTime.now().uptimeNanoseconds
        coordinator.handleLibraryChanged()
        await fulfillment(of: [generated], timeout: 2)
        coordinator.generationDidFinish()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(calls, 1)
    }

    /// 测试：库事件先至并完成生成后，稍后到期的启动入口仍能独立生成一次
    func testLaunchCheckGeneratesIndependentlyAfterCompletedLibraryGeneration() async throws {
        let firstGenerated = expectation(description: "首轮库事件生成")
        let secondGenerated = expectation(description: "启动独立生成")
        var calls = 0
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.05,
            isEligible: { true },
            generate: {
                calls += 1
                if calls == 1 { firstGenerated.fulfill() }
                if calls == 2 { secondGenerated.fulfill() }
            }
        )
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.performLaunchCheck(delay: 0.5)
        coordinator.handleLibraryChanged()
        // 首轮在防抖后生成（早于启动到期），释放单飞
        await fulfillment(of: [firstGenerated], timeout: 2)
        coordinator.generationDidFinish()
        // 启动到期后独立生成一次
        await fulfillment(of: [secondGenerated], timeout: 2)
        coordinator.generationDidFinish()
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(calls, 2)
    }

    /// 测试：生成期间启动到期与连续库事件均只记尾随，释放后仅尾随生成一次，无并发生成
    func testLaunchCheckTrailsDuringInFlightGeneration() async throws {
        let firstGenerated = expectation(description: "首轮生成")
        let secondGenerated = expectation(description: "尾随生成")
        var calls = 0
        var active = 0
        var peakActive = 0
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.05,
            isEligible: { true },
            generate: {
                calls += 1
                active += 1
                peakActive = max(peakActive, active)
                active -= 1
                if calls == 1 { firstGenerated.fulfill() }
                if calls == 2 { secondGenerated.fulfill() }
            }
        )
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.handleLibraryChanged()
        await fulfillment(of: [firstGenerated], timeout: 2)
        // 首轮未释放（单飞占用）期间：启动到期 + 连续库事件，均只记尾随
        coordinator.performLaunchCheck(delay: 0.1)
        try await Task.sleep(nanoseconds: 200_000_000)
        coordinator.handleLibraryChanged()
        coordinator.handleLibraryChanged()
        coordinator.handleLibraryChanged()
        let idle = expectation(description: "单飞期间无并发生成")
        idle.isInverted = true
        await fulfillment(of: [idle], timeout: 0.3)
        XCTAssertEqual(calls, 1)
        // 释放：尾随请求防抖重跑一次
        coordinator.generationDidFinish()
        await fulfillment(of: [secondGenerated], timeout: 2)
        coordinator.generationDidFinish()
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(peakActive, 1)
    }

    // MARK: - 开机一致性扫描结果应用

    /// 测试辅助：构造无采样扫描组并应用扫描结果
    private func applyScan(
        _ coordinator: PlayPlanAutoRegenerateCoordinator,
        revision: String,
        metadata: [SessionRecordMetadata],
        counts: [(String, Int)] = [],
        target: Int = 2
    ) -> PlayPlanSnapshot? {
        let map = stats(counts)
        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadata, statsMap: map, calendar: fixedCalendar
        )
        return coordinator.applyScannedLibraryState(
            expectedRevision: revision,
            metadata: metadata,
            statsMap: map,
            scannedGroups: groups,
            targetCount: target,
            calendar: fixedCalendar,
            defaults: defaults
        )
    }

    /// 加载隔离存储中的有效快照
    private func loadedSnapshot() -> PlayPlanSnapshot? {
        if case .valid(let snapshot) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) {
            return snapshot
        }
        return nil
    }

    /// 读取快照的未播投影
    private func storedUnplayedProjection(
        _ snapshot: PlayPlanSnapshot
    ) -> [PlayPlanAutoRegenerateCoordinator.UnplayedDateProjectionGroup] {
        PlayPlanAutoRegenerateCoordinator.unplayedDateProjection(of: snapshot.groups)
    }

    /// 断言应用结果为提交：恰好一次提交、磁盘快照有效、revision 更新、completedDay 清空、投影符合预期
    @discardableResult
    private func assertCommitted(
        _ result: (result: PlayPlanSnapshot?, revisions: [String]),
        oldRevision: String,
        expectedUnplayed: [PlayPlanAutoRegenerateCoordinator.UnplayedDateProjectionGroup],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> PlayPlanSnapshot {
        XCTAssertEqual(result.revisions.count, 1, file: file, line: line)
        let disk = try XCTUnwrap(loadedSnapshot(), file: file, line: line)
        XCTAssertNotEqual(disk.revision, oldRevision, file: file, line: line)
        XCTAssertNil(disk.completedDay, file: file, line: line)
        XCTAssertEqual(storedUnplayedProjection(disk), expectedUnplayed, file: file, line: line)
        return disk
    }

    /// 断言应用结果为跳过：零提交、载荷字节不变
    private func assertSkipped(
        _ result: (result: PlayPlanSnapshot?, revisions: [String]),
        before: Data?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(result.revisions.count, 0, file: file, line: line)
        XCTAssertEqual(storedPayload(), before, file: file, line: line)
    }

    /// 提交例共用准备：开关开启、独立协调器、预置带完成标记的快照
    private func makeApplyFixture(
        groups: [PlayPlanSnapshotGroup]
    ) throws -> (coordinator: PlayPlanAutoRegenerateCoordinator, old: PlayPlanSnapshot) {
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.01,
            isEligible: { true },
            generate: { XCTFail("意外调度") }
        )
        let old = try seedSnapshot(groups: groups, completedDay: "2026-01-01")
        return (coordinator, old)
    }

    /// 测试：计划内未播成员已被删除（扫描缺失该 ID）-> 重建提交；重复相同输入零提交
    func testApplyScannedStateRebuildsWhenMemberDeletedAndSkipsRepeat() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed), ("u2", .unplayed)])])
        let input = [makeMetadata(id: "u2", name: planName("26.01.01", "保留的书"))]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input)
        }
        let disk = try assertCommitted(
            result,
            oldRevision: old.revision,
            expectedUnplayed: [.init(dayStart: dayStart(of: "26.01.01"), memberIds: ["u2"])]
        )
        XCTAssertFalse(disk.groups.flatMap { $0.members.map(\.id) }.contains("u1"))

        // 相同输入重复应用：投影一致，零提交
        let repeatResult = withCommitNotifications {
            applyScan(c, revision: disk.revision, metadata: input)
        }
        assertSkipped(repeatResult, before: storedPayload())
    }

    /// 测试：计划内未播成员已失效（制作未完成）-> 重建提交，成员消失
    func testApplyScannedStateRebuildsWhenMemberInvalidated() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed), ("u2", .unplayed)])])
        let input = [
            makeMetadata(id: "u1", name: planName("26.01.01", "未完成的书"), makeStatus: .incomplete),
            makeMetadata(id: "u2", name: planName("26.01.01", "保留的书"))
        ]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input)
        }
        let disk = try assertCommitted(
            result,
            oldRevision: old.revision,
            expectedUnplayed: [.init(dayStart: dayStart(of: "26.01.01"), memberIds: ["u2"])]
        )
        XCTAssertFalse(disk.groups.flatMap { $0.members.map(\.id) }.contains("u1"))
    }

    /// 测试：未播成员转已播——次数 0 时跳过，次数 1 时重建提交且未播投影清空
    func testApplyScannedStateRebuildsWhenMemberBecamePlayed() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let input = [makeMetadata(id: "u1", name: planName("26.01.01", "绘本"))]

        // 次数 0：未播口径不变，跳过
        let skipResult = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input, counts: [("u1", 0)])
        }
        assertSkipped(skipResult, before: storedPayload())

        // 次数 1：最后一个未播消失，提交后未播投影为空（u1 可作为已播补位）
        let commitResult = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input, counts: [("u1", 1)])
        }
        try assertCommitted(commitResult, oldRevision: old.revision, expectedUnplayed: [])
    }

    /// 测试：库中合格未播记录未列在计划中 -> 重建提交并纳入对应日期组
    func testApplyScannedStateRebuildsWhenUnplayedMissingFromPlan() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let input = [
            makeMetadata(id: "u1", name: planName("26.01.01", "旧书")),
            makeMetadata(id: "u2", name: planName("26.01.02", "新书"))
        ]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input)
        }
        try assertCommitted(
            result,
            oldRevision: old.revision,
            expectedUnplayed: [
                .init(dayStart: dayStart(of: "26.01.01"), memberIds: ["u1"]),
                .init(dayStart: dayStart(of: "26.01.02"), memberIds: ["u2"])
            ]
        )
    }

    /// 测试：纯已播计划首次出现未播记录 -> 重建提交
    func testApplyScannedStateRebuildsWhenPurePlayedPlanGainsUnplayed() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: nil, [("p1", .played)])])
        let input = [
            makeMetadata(id: "p1", name: planName("26.01.02", "已播书"), audioDuration: 300),
            makeMetadata(id: "u2", name: planName("26.01.02", "新书"))
        ]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input, counts: [("p1", 1)])
        }
        try assertCommitted(
            result,
            oldRevision: old.revision,
            expectedUnplayed: [.init(dayStart: dayStart(of: "26.01.02"), memberIds: ["u2"])]
        )
    }

    /// 测试：未播一致时随机已播补位变化不触发提交，完成标记与载荷字节不变
    func testApplyScannedStateSkipsWhenPlayedSupplementDiffers() throws {
        let (c, old) = try makeApplyFixture(groups: [
            makeGroup(day: "26.01.01", [("u1", .unplayed), ("p1", .played)]),
            makeGroup(day: nil, [("p4", .played)])
        ])
        let before = try XCTUnwrap(storedPayload())
        let input = [
            makeMetadata(id: "u1", name: planName("26.01.01", "绘本")),
            makeMetadata(id: "p2", name: planName("26.01.03", "已播B"), audioDuration: 300),
            makeMetadata(id: "p3", name: planName("26.01.04", "已播C"), audioDuration: 300)
        ]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input, counts: [("p2", 1), ("p3", 1)])
        }
        assertSkipped(result, before: before)
        XCTAssertEqual(loadedSnapshot()?.completedDay, "2026-01-01")
    }

    /// 测试：仅补入目标本数变化（同一计划与库）不触发提交
    func testApplyScannedStateSkipsWhenOnlyTargetCountChanges() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed), ("p1", .played)])])
        let input = [
            makeMetadata(id: "u1", name: planName("26.01.01", "绘本")),
            makeMetadata(id: "p1", name: planName("26.01.02", "已播书"), audioDuration: 300)
        ]
        let before = try XCTUnwrap(storedPayload())

        let result2 = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input, counts: [("p1", 1)], target: 2)
        }
        assertSkipped(result2, before: before)
        let result4 = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input, counts: [("p1", 1)], target: 4)
        }
        assertSkipped(result4, before: before)
    }

    /// 测试：仅未播记录改日期（名称前缀日期移动）-> 提交更新分组
    func testApplyScannedStateCommitsWhenUnplayedDateMoved() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let input = [makeMetadata(id: "u1", name: planName("26.01.02", "改名后的绘本"))]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input)
        }
        try assertCommitted(
            result,
            oldRevision: old.revision,
            expectedUnplayed: [.init(dayStart: dayStart(of: "26.01.02"), memberIds: ["u1"])]
        )
    }

    /// 测试：仅同日未播成员排序变化 -> 提交更新成员顺序
    func testApplyScannedStateCommitsWhenUnplayedOrderChanged() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u2", .unplayed), ("u1", .unplayed)])])
        let input = [
            makeMetadata(id: "u1", name: planName("26.01.01", "同名书")),
            makeMetadata(id: "u2", name: planName("26.01.01", "同名书"))
        ]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input)
        }
        try assertCommitted(
            result,
            oldRevision: old.revision,
            expectedUnplayed: [.init(dayStart: dayStart(of: "26.01.01"), memberIds: ["u1", "u2"])]
        )
    }

    /// 测试：新增默认会话/未命名/制作中/制作未完成记录不构成未播差异，不提交
    func testApplyScannedStateSkipsForIneligibleNewRecords() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let before = try XCTUnwrap(storedPayload())
        let input = [
            makeMetadata(id: "u1", name: planName("26.01.01", "绘本")),
            makeMetadata(id: Constants.DefaultSession.id, name: planName("26.01.03", "默认会话")),
            makeMetadata(id: "unnamed-1", name: "未命名 1"),
            makeMetadata(id: "making-1", name: planName("26.01.03", "制作中"), makeStatus: .making),
            makeMetadata(id: "incomplete-1", name: planName("26.01.03", "未完成"), makeStatus: .incomplete)
        ]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input)
        }
        assertSkipped(result, before: before)
    }

    /// 测试：重复 ID 去重与非正播放统计（缺失/0/负数）均按未播口径处理，不提交
    func testApplyScannedStateSkipsForDuplicateIdsAndNonPositiveStats() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let before = try XCTUnwrap(storedPayload())
        let input = [
            makeMetadata(id: "u1", name: planName("26.01.01", "绘本")),
            makeMetadata(id: "u1", name: planName("26.01.01", "绘本"))
        ]

        // 缺统计
        let r1 = withCommitNotifications { applyScan(c, revision: old.revision, metadata: input) }
        assertSkipped(r1, before: before)
        // 0 次
        let r2 = withCommitNotifications { applyScan(c, revision: old.revision, metadata: input, counts: [("u1", 0)]) }
        assertSkipped(r2, before: before)
        // 负数
        let r3 = withCommitNotifications { applyScan(c, revision: old.revision, metadata: input, counts: [("u1", -1)]) }
        assertSkipped(r3, before: before)
    }

    /// 测试：修订过期（扫描期间快照被替换，模拟手动生成/重选/完成升序提交）-> 丢弃扫描结果不提交
    func testApplyScannedStateDiscardsStaleRevision() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let staleRevision = old.revision
        _ = try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u3", .unplayed)])])
        let before = try XCTUnwrap(storedPayload())
        let input = [makeMetadata(id: "u2", name: planName("26.01.02", "新书"))]

        let result = withCommitNotifications {
            applyScan(c, revision: staleRevision, metadata: input)
        }
        assertSkipped(result, before: before)
    }

    /// 测试：清除快照后重开开关，旧扫描结果不恢复快照
    func testApplyScannedStateDoesNotRestoreClearedSnapshot() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        defaults.set(false, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        SessionRecordManager.clearPlayPlanSnapshot(defaults: defaults)
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        XCTAssertNil(storedPayload())
        let input = [makeMetadata(id: "u2", name: planName("26.01.02", "新书"))]

        let result = withCommitNotifications {
            applyScan(c, revision: old.revision, metadata: input)
        }
        XCTAssertEqual(result.revisions.count, 0)
        XCTAssertNil(storedPayload())
    }

    /// 测试：无效载荷（坏字节/零组）下应用差异输入不提交、不修复载荷
    func testApplyScannedStateSkipsOnInvalidPayload() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let staleRevision = old.revision
        let input = [makeMetadata(id: "u2", name: planName("26.01.02", "新书"))]

        // 坏字节
        defaults.set(Data([0xff]), forKey: snapshotKey)
        let badResult = withCommitNotifications {
            applyScan(c, revision: staleRevision, metadata: input)
        }
        XCTAssertEqual(badResult.revisions.count, 0)
        XCTAssertEqual(storedPayload(), Data([0xff]))

        // 零组载荷
        seedRawPayload(makeSnapshot(groups: []))
        let zeroResult = withCommitNotifications {
            applyScan(c, revision: staleRevision, metadata: input)
        }
        XCTAssertEqual(zeroResult.revisions.count, 0)
        XCTAssertNotEqual(storedPayload(), Data([0xff]))
    }

    /// 测试：应用期资格判定为 false 时跳过（合法开关与差异输入也不提交）
    func testApplyScannedStateSkipsWhenEligibilityGateTurnedOff() throws {
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        var eligible = true
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.01,
            isEligible: { eligible },
            generate: { XCTFail("意外调度") }
        )
        let old = try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])], completedDay: "2026-01-01")
        let before = try XCTUnwrap(storedPayload())
        eligible = false
        let input = [makeMetadata(id: "u2", name: planName("26.01.02", "新书"))]

        let result = withCommitNotifications {
            applyScan(coordinator, revision: old.revision, metadata: input)
        }
        assertSkipped(result, before: before)
    }

    /// 测试：开关异常载荷（false/缺键/非布尔字符串）由严格生成门禁拒绝，快照不变
    func testApplyScannedStateStrictGateRejectsAbnormalSwitchValues() throws {
        let (c, old) = try makeApplyFixture(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let input = [makeMetadata(id: "u2", name: planName("26.01.02", "新书"))]

        // 开关 false
        defaults.set(false, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        let before1 = try XCTUnwrap(storedPayload())
        let r1 = withCommitNotifications { applyScan(c, revision: old.revision, metadata: input) }
        assertSkipped(r1, before: before1)

        // 移除键（缺省按关闭处理）
        defaults.removeObject(forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        let r2 = withCommitNotifications { applyScan(c, revision: old.revision, metadata: input) }
        assertSkipped(r2, before: before1)

        // 非布尔字符串
        defaults.set("true", forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        let r3 = withCommitNotifications { applyScan(c, revision: old.revision, metadata: input) }
        assertSkipped(r3, before: before1)
    }

    /// 测试：真实 handleLibraryChanged 流程下，跳过轮次不卡死单飞，后续差异轮提交、末轮恢复处理能力
    func testLaunchCheckRecoversThroughSkipAndSuccessRounds() async throws {
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        let old = try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])], completedDay: "2026-01-01")
        var metadataInput = [makeMetadata(id: "u1", name: planName("26.01.01", "绘本"))]
        var applyCalls = 0
        var commitCount = 0
        var coordinatorRef: PlayPlanAutoRegenerateCoordinator?
        let coordinator = PlayPlanAutoRegenerateCoordinator(
            debounceInterval: 0.05,
            isEligible: { true },
            generate: {
                applyCalls += 1
                guard let coordinator = coordinatorRef else { return }
                let revision = self.loadedSnapshot()?.revision ?? ""
                let result = self.applyScan(coordinator, revision: revision, metadata: metadataInput)
                if result != nil { commitCount += 1 }
            }
        )
        coordinatorRef = coordinator
        defer { withExtendedLifetime(coordinator) {} }

        // 轮次 1（跳过）：扫描与计划投影一致；先注入两次库事件合并为一次处理
        coordinator.handleLibraryChanged()
        coordinator.handleLibraryChanged()
        try await waitUntilMainActor { applyCalls == 1 }
        XCTAssertEqual(commitCount, 0)
        XCTAssertEqual(loadedSnapshot()?.revision, old.revision)

        // 轮次 2（提交）：库中新增未播记录
        metadataInput = [
            makeMetadata(id: "u1", name: planName("26.01.01", "绘本")),
            makeMetadata(id: "u2", name: planName("26.01.02", "新书"))
        ]
        coordinator.handleLibraryChanged()
        try await waitUntilMainActor { commitCount == 1 }
        XCTAssertEqual(applyCalls, 2)
        XCTAssertNotEqual(loadedSnapshot()?.revision, old.revision)

        // 轮次 3（恢复确认）：相同输入再次处理不卡死且零提交
        coordinator.handleLibraryChanged()
        try await waitUntilMainActor { applyCalls == 3 }
        XCTAssertEqual(commitCount, 1)
    }

    /// 主 actor 轮询等待条件成立（Task.sleep 让出主 actor，使排队的协调器任务得以执行）
    private func waitUntilMainActor(
        _ condition: @escaping @MainActor () -> Bool,
        timeout seconds: TimeInterval = 2
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("等待条件超时")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: - 快照清除

    /// 统计清除通知次数
    private func collectClearNotifications(_ body: () -> Void) -> Int {
        var clearCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidClear,
            object: nil,
            queue: nil
        ) { _ in clearCount += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        body()
        return clearCount
    }

    /// 测试：清除快照移除存储键并恰好发布一条清除通知
    func testClearPlayPlanSnapshotRemovesKeyAndPostsNotification() throws {
        try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])

        let clearCount = collectClearNotifications {
            SessionRecordManager.clearPlayPlanSnapshot(defaults: defaults)
        }

        XCTAssertEqual(clearCount, 1)
        guard case .missing = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) else {
            return XCTFail("清除后应读不到快照")
        }
        XCTAssertNil(storedPayload())
    }

    /// 测试：无快照时清除为无操作，不发布通知
    func testClearPlayPlanSnapshotIsNoOpWhenMissing() {
        let clearCount = collectClearNotifications {
            SessionRecordManager.clearPlayPlanSnapshot(defaults: defaults)
        }
        XCTAssertEqual(clearCount, 0)
    }

    /// 测试：总开关关闭时生成入口直接跳过，不落盘新快照且旧快照保留
    func testGenerateSkipsCommitWhenMasterSwitchOff() throws {
        try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let oldBytes = try XCTUnwrap(storedPayload())
        defaults.set(false, forKey: Constants.UserDefaultsKeys.playPlanEnabled)

        let metadataList = [makeMetadata(id: "u2", name: planName("26.01.02", "书二"))]
        let revisions = collectCommitNotifications {
            let result = SessionRecordManager.generatePlayPlanSnapshot(
                metadata: metadataList, statsMap: [:], targetCount: 2,
                calendar: fixedCalendar, now: fixedNow, defaults: defaults
            )
            XCTAssertNil(result)
        }
        XCTAssertTrue(revisions.isEmpty)
        XCTAssertEqual(storedPayload(), oldBytes)
    }

    // MARK: - 生成：已播系列偏好

    /// 测试：已播候选优先选择与已放置已播成员不同系列的记录（全计划累计）
    func testGenerationPrefersDifferentSeriesAcrossGroups() {
        let metadataList = [
            makeMetadata(id: "a1", name: planName("26.06.01", "童话A-一")),
            makeMetadata(id: "a2", name: planName("26.06.02", "童话A-二")),
            makeMetadata(id: "b1", name: planName("26.06.03", "童话B-一")),
        ]
        let statsMap = stats([("a1", 1), ("a2", 2), ("b1", 3)])

        // 第 1 组抽 a1（系列 童话A），第 2 组池序 a2 在前但同系列，应优先抽 b1；
        // 第 3 组仅剩同系列 a2，回退补足
        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 1,
            calendar: fixedCalendar, randomDouble: { 0 }
        )
        XCTAssertEqual(groups[0].members.map(\.id), ["a1"])
        XCTAssertEqual(groups[1].members.map(\.id), ["b1"])
        XCTAssertEqual(groups[2].members.map(\.id), ["a2"])
    }

    /// 测试：无不同系列候选时回退同系列补足，不产生空位
    func testGenerationFallsBackToSameSeriesWhenNoAlternative() {
        let metadataList = [
            makeMetadata(id: "a1", name: planName("26.06.01", "童话A-一")),
            makeMetadata(id: "a2", name: planName("26.06.02", "童话A-二")),
        ]
        let statsMap = stats([("a1", 1), ("a2", 2)])

        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 2,
            calendar: fixedCalendar, randomDouble: randomSequence([0, 0])
        )
        XCTAssertEqual(groups[0].members.map(\.id), ["a1", "a2"])
    }

    /// 测试：无法提取系列（未分类）的已播记录不参与系列限制
    func testGenerationUncategorizedSeriesExemptFromRestriction() {
        let metadataList = [
            makeMetadata(id: "u1", name: planName("26.06.01", "无系列一")),
            makeMetadata(id: "u2", name: planName("26.06.02", "无系列二")),
        ]
        let statsMap = stats([("u1", 1), ("u2", 2)])

        // 名称无连字符，系列均为未分类：两条可同计划共存
        let groups = SessionRecordManager.buildPlayPlanGroups(
            metadata: metadataList, statsMap: statsMap, targetCount: 2,
            calendar: fixedCalendar, randomDouble: randomSequence([0, 0])
        )
        XCTAssertEqual(groups[0].members.map(\.id), ["u1", "u2"])
    }

    // MARK: - 生成：提交入口

    /// 测试：生成经提交入口落盘并清除完成标记，恰好发布一条通知；
    /// 生成请求开始时捕获 N，Stepper 变化只供下次请求
    func testGenerateCommitsClearsCompletedDayAndNotifiesOnce() throws {
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        _ = SessionRecordManager.setPlayPlanQueueTargetCount(3, defaults: defaults)
        try seedSnapshot(
            groups: [makeGroup(day: "26.01.01", [("u", .unplayed)])],
            completedDay: SessionRecordManager.playPlanDayString(for: fixedNow, calendar: fixedCalendar)
        )

        let metadataList = [
            makeMetadata(id: "u1", name: planName("26.01.01", "书一")),
            makeMetadata(id: "u2", name: planName("26.01.02", "书二")),
            makeMetadata(id: "p1", name: planName("26.06.01", "p1")),
        ]
        let statsMap = stats([("p1", 1)])

        let revisions = collectCommitNotifications {
            _ = SessionRecordManager.generatePlayPlanSnapshot(
                metadata: metadataList, statsMap: statsMap, targetCount: 3,
                calendar: fixedCalendar, now: fixedNow, defaults: defaults
            )
        }
        let loaded = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults)
        guard case .valid(let generated) = loaded else {
            return XCTFail("生成后应读到有效快照")
        }
        XCTAssertEqual(revisions.count, 1)
        XCTAssertEqual(revisions.first, generated.revision)
        // 成功生成清除完成标记
        XCTAssertNil(generated.completedDay)
        XCTAssertEqual(generated.groups.count, Constants.PlayPlanQueue.minGroupCount)

        // 生成期间 Stepper 改为 5，已捕获的 N=3 不受影响
        _ = SessionRecordManager.setPlayPlanQueueTargetCount(5, defaults: defaults)
        let again = SessionRecordManager.generatePlayPlanSnapshot(
            metadata: metadataList, statsMap: statsMap, targetCount: 3,
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        let pureCounts = (again?.groups ?? []).filter { $0.dayStart == nil }.map { $0.members.count }
        XCTAssertEqual(pureCounts, [3, 3, 3, 3, 3])
    }

    /// 测试：生成恰好发布一条提交通知且携带落盘修订
    func testGeneratePostsSingleNotificationWithRevision() {
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        let metadataList = [
            makeMetadata(id: "u1", name: planName("26.01.01", "书一")),
        ]
        let revisions = collectCommitNotifications {
            _ = SessionRecordManager.generatePlayPlanSnapshot(
                metadata: metadataList, statsMap: [:], targetCount: 2,
                calendar: fixedCalendar, now: fixedNow, defaults: defaults
            )
        }
        XCTAssertEqual(revisions.count, 1)
        if case .valid(let loaded) = SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults) {
            XCTAssertEqual(revisions.first, loaded.revision)
        } else {
            XCTFail("生成后应读到有效快照")
        }
    }

    /// 测试：生成编码失败保留旧快照且不发布通知
    func testGenerateEncodeFailureKeepsPreviousSnapshotAndSkipsNotification() throws {
        defaults.set(true, forKey: Constants.UserDefaultsKeys.playPlanEnabled)
        let old = try seedSnapshot(groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])])
        let oldBytes = try XCTUnwrap(storedPayload())

        let metadataList = [makeMetadata(id: "u2", name: planName("26.01.02", "书二"))]
        let revisions = collectCommitNotifications {
            let result = SessionRecordManager.generatePlayPlanSnapshot(
                metadata: metadataList, statsMap: [:], targetCount: 2,
                calendar: fixedCalendar, now: fixedNow, defaults: defaults,
                encodePayload: { _ in throw TestEncodeError() }
            )
            XCTAssertNil(result)
        }
        XCTAssertEqual(revisions, [])
        XCTAssertEqual(storedPayload(), oldBytes)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(old)
        )
    }

    // MARK: - 重选

    /// 测试：唯一未用候选替换指定位置并提交，其它位置与完成标记保持不变
    func testRerollReplacesSinglePositionAndCommits() throws {
        let old = try seedSnapshot(
            groups: [
                makeGroup(day: "26.01.01", [("u1", .unplayed), ("p1", .played)]),
                makeGroup(day: nil, [("p2", .played)]),
            ],
            completedDay: "2000-01-01"
        )
        let metadataList = [
            makeMetadata(id: "u1", name: planName("26.01.01", "书一")),
            makeMetadata(id: "p1", name: planName("26.06.01", "p1")),
            makeMetadata(id: "p2", name: planName("26.06.01", "p2")),
            makeMetadata(id: "p3", name: planName("26.06.01", "p3")),
        ]
        let statsMap = stats([("p1", 1), ("p2", 1), ("p3", 2)])

        let (result, revisions) = withCommitNotifications {
            SessionRecordManager.rerollPlayPlanSnapshotMember(
                groupIndex: 0, memberIndex: 1,
                expectedRevision: old.revision, expectedMemberId: "p1",
                metadata: metadataList, statsMap: statsMap, defaults: defaults,
                randomDouble: randomSequence([0]),
                encodePayload: {
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .secondsSince1970
                    return try encoder.encode($0)
                }
            )
        }
        XCTAssertEqual(revisions.count, 1)

        guard case .committed(let committed) = result else {
            return XCTFail("应有唯一候选可替换")
        }
        XCTAssertEqual(committed.groups[0].members[0], PlayPlanSnapshotMember(id: "u1", kind: .unplayed))
        XCTAssertEqual(committed.groups[0].members[1], PlayPlanSnapshotMember(id: "p3", kind: .played))
        XCTAssertEqual(committed.groups[1].members[0], PlayPlanSnapshotMember(id: "p2", kind: .played))
        XCTAssertNotEqual(committed.revision, old.revision)
        XCTAssertEqual(committed.completedDay, old.completedDay)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(committed)
        )
    }

    /// 测试：优先池为空时才允许与其它已播位置重复
    func testRerollFallsBackToUsedPlayedIdsWhenPreferredPoolEmpty() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: "26.01.01", [("u1", .unplayed)]),
            makeGroup(day: nil, [("p1", .played)]),
            makeGroup(day: nil, [("p2", .played)]),
        ])
        let metadataList = [
            makeMetadata(id: "u1", name: planName("26.01.01", "书一")),
            makeMetadata(id: "p1", name: planName("26.06.01", "p1")),
            makeMetadata(id: "p2", name: planName("26.06.01", "p2")),
        ]
        let statsMap = stats([("p1", 1), ("p2", 1)])

        let result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 1, memberIndex: 0,
            expectedRevision: old.revision, expectedMemberId: "p1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults,
            randomDouble: randomSequence([0])
        )
        guard case .committed(let committed) = result else {
            return XCTFail("优先池为空时应回退允许重复")
        }
        XCTAssertEqual(committed.groups[1].members[0], PlayPlanSnapshotMember(id: "p2", kind: .played))
        XCTAssertEqual(committed.groups[0].members[0].id, "u1")
    }

    /// 测试：仅剩原 ID 或无候选时不写入并保留快照
    func testRerollReturnsNoReplacementWhenPoolOnlyHasOriginalOrEmpty() throws {
        // 场景一：候选池排除原 ID 后为空
        let old = try seedSnapshot(groups: [makeGroup(day: nil, [("p1", .played)])])
        let metadataOnlyOriginal = [makeMetadata(id: "p1", name: planName("26.06.01", "p1"))]
        let statsOnlyOriginal = stats([("p1", 1)])
        let oldBytes = try XCTUnwrap(storedPayload())

        let onlyOriginal = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 0,
            expectedRevision: old.revision, expectedMemberId: "p1",
            metadata: metadataOnlyOriginal, statsMap: statsOnlyOriginal, defaults: defaults
        )
        XCTAssertEqual(onlyOriginal, .noReplacement)
        XCTAssertEqual(storedPayload(), oldBytes)

        // 场景二：全库无合格已播候选
        defaults.removeObject(forKey: snapshotKey)
        let empty = try seedSnapshot(groups: [makeGroup(day: nil, [("p1", .played)])])
        let metadataNoCandidates = [makeMetadata(id: "u1", name: planName("26.01.01", "书一"))]
        let emptyBytes = try XCTUnwrap(storedPayload())

        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidCommit, object: nil, queue: nil
        ) { _ in notifications += 1 }

        let emptyResult = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 0,
            expectedRevision: empty.revision, expectedMemberId: "p1",
            metadata: metadataNoCandidates, statsMap: [:], defaults: defaults
        )
        NotificationCenter.default.removeObserver(observer)
        XCTAssertEqual(emptyResult, .noReplacement)
        XCTAssertEqual(notifications, 0)
        XCTAssertEqual(storedPayload(), emptyBytes)
    }

    /// 测试：修订、位置、原 ID 或成员类型不符时按过期处理且不写入
    func testRerollReturnsStaleOnRevisionPositionIdOrKindMismatch() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: "26.01.01", [("u1", .unplayed), ("p1", .played)]),
        ])
        let metadataList = [
            makeMetadata(id: "u1", name: planName("26.01.01", "书一")),
            makeMetadata(id: "p1", name: planName("26.06.01", "p1")),
        ]
        let statsMap = stats([("p1", 1)])
        let oldBytes = try XCTUnwrap(storedPayload())

        // 修订不符
        var result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 1,
            expectedRevision: "stale-revision", expectedMemberId: "p1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults
        )
        XCTAssertEqual(result, .stale)

        // 组序号越界
        result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 5, memberIndex: 1,
            expectedRevision: old.revision, expectedMemberId: "p1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults
        )
        XCTAssertEqual(result, .stale)

        // 组内索引越界
        result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 9,
            expectedRevision: old.revision, expectedMemberId: "p1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults
        )
        XCTAssertEqual(result, .stale)

        // 原 ID 不符
        result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 1,
            expectedRevision: old.revision, expectedMemberId: "wrong",
            metadata: metadataList, statsMap: statsMap, defaults: defaults
        )
        XCTAssertEqual(result, .stale)

        // 位置为未播成员，重选不适用
        result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 0,
            expectedRevision: old.revision, expectedMemberId: "u1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults
        )
        XCTAssertEqual(result, .stale)

        XCTAssertEqual(storedPayload(), oldBytes)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(old)
        )
    }

    /// 测试：重复 ID 的第二个位置可单独重选，第一位置保持不变
    func testRerollSecondDuplicatePositionIndependently() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: nil, [("p1", .played)]),
            makeGroup(day: nil, [("p1", .played)]),
        ])
        let metadataList = [
            makeMetadata(id: "p1", name: planName("26.06.01", "p1")),
            makeMetadata(id: "p3", name: planName("26.06.01", "p3")),
        ]
        let statsMap = stats([("p1", 1), ("p3", 2)])

        let result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 1, memberIndex: 0,
            expectedRevision: old.revision, expectedMemberId: "p1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults,
            randomDouble: randomSequence([0])
        )
        guard case .committed(let committed) = result else {
            return XCTFail("重复 ID 第二位置应可重选")
        }
        XCTAssertEqual(committed.groups[0].members[0].id, "p1")
        XCTAssertEqual(committed.groups[1].members[0].id, "p3")
    }

    /// 测试：重选遵循目标组移除旧位置后的时长约束
    func testRerollRespectsDurationConstraint() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: "26.01.01", [("u1", .unplayed), ("p1", .played)]),
        ])
        let metadataList = [
            makeMetadata(id: "u1", name: planName("26.01.01", "长未播"), audioDuration: 1700),
            makeMetadata(id: "p1", name: planName("26.06.01", "p1"), audioDuration: 100),
            makeMetadata(id: "pLong", name: planName("26.06.01", "pLong"), audioDuration: 600),
            makeMetadata(id: "pShort", name: planName("26.06.01", "pShort"), audioDuration: 60),
        ]
        let statsMap = stats([("p1", 1), ("pLong", 1), ("pShort", 5)])

        // pLong 池序在前，但加入后超上限；应优先抽 pShort
        let result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 1,
            expectedRevision: old.revision, expectedMemberId: "p1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults,
            randomDouble: randomSequence([0])
        )
        guard case .committed(let committed) = result else {
            return XCTFail("应有满足时长的候选可替换")
        }
        XCTAssertEqual(committed.groups[0].members[1].id, "pShort")
    }

    /// 测试：重选优先选择与其它已播位置不同系列的候选
    func testRerollPrefersDifferentSeriesCandidate() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: nil, [("p1", .played), ("a1", .played)]),
        ])
        let metadataList = [
            makeMetadata(id: "p1", name: planName("26.06.01", "童话A-一")),
            makeMetadata(id: "a1", name: planName("26.06.02", "童话A-二")),
            makeMetadata(id: "a2", name: planName("26.06.03", "童话A-三")),
            makeMetadata(id: "b1", name: planName("26.06.04", "童话B-一")),
        ]
        let statsMap = stats([("p1", 1), ("a1", 1), ("a2", 2), ("b1", 3)])

        // 重选 a1：另一位置 p1 为系列 童话A；池序 a2 在前但同系列，应优先抽 b1
        let result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 1,
            expectedRevision: old.revision, expectedMemberId: "a1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults,
            randomDouble: randomSequence([0])
        )
        guard case .committed(let committed) = result else {
            return XCTFail("应提交不同系列的重选结果")
        }
        XCTAssertEqual(committed.groups[0].members[1].id, "b1")
    }

    /// 测试：重选无不同系列候选时回退同系列补位，不返回无候选
    func testRerollFallsBackToSameSeriesWhenNoAlternative() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: nil, [("p1", .played), ("a1", .played)]),
        ])
        let metadataList = [
            makeMetadata(id: "p1", name: planName("26.06.01", "童话A-一")),
            makeMetadata(id: "a1", name: planName("26.06.02", "童话A-二")),
            makeMetadata(id: "a2", name: planName("26.06.03", "童话A-三")),
        ]
        let statsMap = stats([("p1", 1), ("a1", 1), ("a2", 2)])

        // 仅剩同系列 a2：回退补位而非无候选
        let result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 1,
            expectedRevision: old.revision, expectedMemberId: "a1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults,
            randomDouble: randomSequence([0])
        )
        guard case .committed(let committed) = result else {
            return XCTFail("无不同系列候选时应回退同系列补位")
        }
        XCTAssertEqual(committed.groups[0].members[1].id, "a2")
    }

    /// 测试：重选保存失败保留旧字节且不发布通知
    func testRerollSaveFailureKeepsOldBytesAndSkipsNotification() throws {
        let old = try seedSnapshot(groups: [makeGroup(day: nil, [("p1", .played)])])
        let metadataList = [
            makeMetadata(id: "p1", name: planName("26.06.01", "p1")),
            makeMetadata(id: "p3", name: planName("26.06.01", "p3")),
        ]
        let statsMap = stats([("p1", 1), ("p3", 2)])
        let oldBytes = try XCTUnwrap(storedPayload())

        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidCommit, object: nil, queue: nil
        ) { _ in notifications += 1 }

        let result = SessionRecordManager.rerollPlayPlanSnapshotMember(
            groupIndex: 0, memberIndex: 0,
            expectedRevision: old.revision, expectedMemberId: "p1",
            metadata: metadataList, statsMap: statsMap, defaults: defaults,
            randomDouble: randomSequence([0]),
            encodePayload: { _ in throw TestEncodeError() }
        )
        NotificationCenter.default.removeObserver(observer)
        XCTAssertEqual(result, .saveFailed)
        XCTAssertEqual(notifications, 0)
        XCTAssertEqual(storedPayload(), oldBytes)
    }

    // MARK: - 完成升序

    /// 测试：第 1 组全部未播变为已播时整组删除、余组前移、合并当日标记并发布通知
    func testCompletionRemovesFirstGroupShiftsAndMarksToday() throws {
        let old = try seedSnapshot(
            groups: [
                makeGroup(day: "26.01.01", [("u1", .unplayed), ("p1", .played)]),
                makeGroup(day: "26.01.02", [("u2", .unplayed)]),
                makeGroup(day: nil, [("p2", .played)]),
            ],
            completedDay: "2000-01-01"
        )
        let today = SessionRecordManager.playPlanDayString(for: fixedNow, calendar: fixedCalendar)
        var notifications: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidCommit, object: nil, queue: nil
        ) { note in
            notifications.append(note.userInfo?["revision"] as? String ?? "")
        }

        let result = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: old.revision,
            statsMap: stats([("u1", 1)]),
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        NotificationCenter.default.removeObserver(observer)

        guard case .committed(let committed) = result else {
            return XCTFail("全部未播已播后应判定完成")
        }
        XCTAssertEqual(committed.groups.count, 2)
        XCTAssertEqual(committed.groups[0], old.groups[1])
        XCTAssertEqual(committed.groups[1], old.groups[2])
        XCTAssertEqual(committed.completedDay, today)
        XCTAssertNotEqual(committed.revision, old.revision)
        XCTAssertEqual(committed.generatedAt, old.generatedAt)
        XCTAssertEqual(notifications, [committed.revision])
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(committed)
        )
    }

    /// 测试：未播未全部播完（统计为零或缺失）保持原值且不发布通知
    func testCompletionKeepsSnapshotWhenUnplayedNotAllPlayed() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: "26.01.01", [("u1", .unplayed), ("u2", .unplayed)]),
        ])
        let oldBytes = try XCTUnwrap(storedPayload())
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidCommit, object: nil, queue: nil
        ) { _ in notifications += 1 }

        let zeroCount = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: old.revision,
            statsMap: stats([("u1", 2)]),
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        XCTAssertEqual(zeroCount, .notCompleted)

        let missingStat = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: old.revision,
            statsMap: [:],
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        XCTAssertEqual(missingStat, .notCompleted)

        NotificationCenter.default.removeObserver(observer)
        XCTAssertEqual(notifications, 0)
        XCTAssertEqual(storedPayload(), oldBytes)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(old)
        )
    }

    /// 测试：纯已播组与空组升至位次 1 不触发自动完成
    func testCompletionSkipsPurePlayedOrEmptyFirstGroup() throws {
        let purePlayed = try seedSnapshot(groups: [makeGroup(day: nil, [("p1", .played)])])
        let result = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: purePlayed.revision,
            statsMap: stats([("p1", 5)]),
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        XCTAssertEqual(result, .notCompleted)

        defaults.removeObject(forKey: snapshotKey)
        let empty = try seedSnapshot(groups: [makeGroup(day: nil, [])])
        let emptyResult = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: empty.revision,
            statsMap: stats([("p1", 5)]),
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        XCTAssertEqual(emptyResult, .notCompleted)
    }

    /// 测试：同日已标记保持原值且不发布通知
    func testCompletionKeepsSnapshotWhenAlreadyCompletedToday() throws {
        let today = SessionRecordManager.playPlanDayString(for: fixedNow, calendar: fixedCalendar)
        let old = try seedSnapshot(
            groups: [makeGroup(day: "26.01.01", [("u1", .unplayed)])],
            completedDay: today
        )
        let oldBytes = try XCTUnwrap(storedPayload())
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidCommit, object: nil, queue: nil
        ) { _ in notifications += 1 }

        let result = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: old.revision,
            statsMap: stats([("u1", 3)]),
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        NotificationCenter.default.removeObserver(observer)
        XCTAssertEqual(result, .alreadyCompleted)
        XCTAssertEqual(notifications, 0)
        XCTAssertEqual(storedPayload(), oldBytes)
    }

    /// 测试：修订过期保持原值
    func testCompletionStaleOnRevisionMismatch() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: "26.01.01", [("u1", .unplayed)]),
        ])
        let result = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: "stale-revision",
            statsMap: stats([("u1", 3)]),
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        XCTAssertEqual(result, .stale)
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .valid(old)
        )
    }

    /// 测试：完成删除最后一组允许写入零组快照；读取按无效处理且坏载荷不删除
    func testCompletionWritesZeroGroupSnapshotWhenLastGroupCompletes() throws {
        let old = try seedSnapshot(groups: [
            makeGroup(day: "26.01.01", [("u1", .unplayed)]),
        ])
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Constants.NotificationNames.playPlanSnapshotDidCommit, object: nil, queue: nil
        ) { _ in notifications += 1 }

        let result = SessionRecordManager.completePlayPlanFirstGroupIfDone(
            expectedRevision: old.revision,
            statsMap: stats([("u1", 2)]),
            calendar: fixedCalendar, now: fixedNow, defaults: defaults
        )
        NotificationCenter.default.removeObserver(observer)
        guard case .committed(let committed) = result else {
            return XCTFail("删除最后一组应允许提交")
        }
        XCTAssertTrue(committed.groups.isEmpty)
        XCTAssertEqual(notifications, 1)
        XCTAssertNotNil(storedPayload())
        XCTAssertEqual(
            SessionRecordManager.loadPlayPlanSnapshot(defaults: defaults),
            .invalid(.zeroGroups)
        )
    }

    // MARK: - 成员可用性

    /// 测试：共享成员解析区分可用、已删除与失效
    func testMemberAvailabilityClassifiesDeletedAndInvalidated() {
        let metadataList = [
            makeMetadata(id: "ok", name: planName("26.01.01", "可用")),
            makeMetadata(id: "ok", name: planName("26.01.02", "重复次现")),
            makeMetadata(id: "making", name: planName("26.01.01", "制作中"), makeStatus: .making),
            makeMetadata(id: "incomplete", name: planName("26.01.01", "未完成"), makeStatus: .incomplete),
            makeMetadata(id: Constants.DefaultSession.id, name: planName("26.01.01", "默认")),
            makeMetadata(id: "unnamed", name: planName("26.01.01", "未命名书")),
        ]
        let metadataMap = SessionRecordManager.playPlanMetadataMap(from: metadataList)

        // 重复 ID 保留首次出现
        XCTAssertEqual(metadataMap["ok"]?.name, planName("26.01.01", "可用"))

        XCTAssertEqual(
            SessionRecordManager.playPlanMemberAvailability(id: "ok", metadataMap: metadataMap),
            .available
        )
        for invalidId in ["making", "incomplete", Constants.DefaultSession.id, "unnamed"] {
            XCTAssertEqual(
                SessionRecordManager.playPlanMemberAvailability(id: invalidId, metadataMap: metadataMap),
                .invalidated
            )
        }
        XCTAssertEqual(
            SessionRecordManager.playPlanMemberAvailability(id: "missing", metadataMap: metadataMap),
            .deleted
        )
    }

    // MARK: - 生成计划脚注状态文本

    /// 固定时刻 2026-12-31T16:05:59Z：UTC 下为 261231 16:05，UTC+8 下为 270101 00:05
    private let fixedGeneratedAt = Date(timeIntervalSince1970: 1_798_733_159)

    func testGenerationStatusTextValidSnapshotFormatsGeneratedAtInGivenTimeZone() {
        let snapshot = makeSnapshot(
            groups: [makeGroup(day: nil, [("id-1", .played)])],
            generatedAt: fixedGeneratedAt
        )
        // 无效标记优先于快照内容：无效时直接返回重新生成提示
        XCTAssertEqual(
            PlayPlanView.generationStatusText(snapshot: snapshot, isSnapshotInvalid: true, timeZone: .current),
            "快照无效，请重新生成"
        )
        let utc = PlayPlanView.generationStatusText(
            snapshot: snapshot, isSnapshotInvalid: false, timeZone: TimeZone(secondsFromGMT: 0)!
        )
        XCTAssertEqual(utc, "当前计划生成于261231 16:05")

        let plus8 = PlayPlanView.generationStatusText(
            snapshot: snapshot, isSnapshotInvalid: false, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!
        )
        XCTAssertEqual(plus8, "当前计划生成于270101 00:05")

        // 缓存的 formatter 每次按传入时区重设：再次格式化 UTC 结果不漂移
        let utcAgain = PlayPlanView.generationStatusText(
            snapshot: snapshot, isSnapshotInvalid: false, timeZone: TimeZone(secondsFromGMT: 0)!
        )
        XCTAssertEqual(utcAgain, "当前计划生成于261231 16:05")
    }

    func testGenerationStatusTextMissingSnapshotShowsDefaultPlan() {
        XCTAssertEqual(
            PlayPlanView.generationStatusText(snapshot: nil, isSnapshotInvalid: false, timeZone: .current),
            "使用默认的未播日期分组(默认计划)"
        )
    }

    func testGenerationStatusTextInvalidSnapshotShowsRegenerateHint() {
        XCTAssertEqual(
            PlayPlanView.generationStatusText(snapshot: nil, isSnapshotInvalid: true, timeZone: .current),
            "快照无效，请重新生成"
        )
    }

    func testGenerationStatusTextKeepsGeneratedAtAcrossRevisions() {
        // 同一 generatedAt、不同 revision（模拟完成升序/重选沿用原值提交）：文本不变
        let first = makeSnapshot(groups: [makeGroup(day: nil, [("id-1", .played)])], generatedAt: fixedGeneratedAt)
        let second = makeSnapshot(groups: [makeGroup(day: nil, [("id-1", .played)])], generatedAt: fixedGeneratedAt)
        XCTAssertNotEqual(first.revision, second.revision)
        for snapshot in [first, second] {
            XCTAssertEqual(
                PlayPlanView.generationStatusText(
                    snapshot: snapshot, isSnapshotInvalid: false, timeZone: TimeZone(secondsFromGMT: 0)!
                ),
                "当前计划生成于261231 16:05"
            )
        }
    }
}

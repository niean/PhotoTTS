import XCTest
@testable import PhotoTTS

// 播放计划目标本数配置读写与已播候选资格测试
// 每个用例使用独立 UUID suite 隔离偏好存储，避免共享 .standard
@MainActor
final class PlanSupplementTests: XCTestCase {

    private var suiteName: String?
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let name = "PlanSupplementTests-\(UUID().uuidString)"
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

    private var targetCountKey: String { Constants.UserDefaultsKeys.playPlanQueueTargetCount }

    /// 固定日历（含时区），保证 startOfDay 归一化结果稳定
    private let fixedCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return calendar
    }()

    /// 固定当前时刻
    private let fixedNow = Date(timeIntervalSince1970: 1_765_000_000)

    /// 构造元数据夹具，默认名称带日期前缀便于 namePrefixDate 判定
    private func makePlanMetadata(id: String, name: String? = nil, makeStatus: MakeStatus? = nil) -> SessionRecordMetadata {
        let date = Date(timeIntervalSince1970: 1_800_000)
        return SessionRecordMetadata(
            id: id, name: name ?? "26.12.13 \(id)", createdAt: date, updatedAt: date,
            totalImageCount: 1, validImageCount: 1, textLength: 100,
            audioDuration: 10, avatarImageIndex: 0, storageSize: 1000,
            makeStatus: makeStatus
        )
    }

    /// 构造补入候选
    private func makeCandidate(id: String, name: String, playCount: Int) -> PlanSupplementCandidate {
        PlanSupplementCandidate(id: id, name: name, playCount: playCount)
    }

    // MARK: - N 读取校验

    /// 测试：缺键时 N 返回缺省值 2
    func testTargetCountDefaultsToTwoWhenKeyMissing() {
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)
    }

    /// 测试：合法边界值 1 和 10 均按原值读取
    func testTargetCountAcceptsBoundaryValues() {
        defaults.set(1, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 1)

        defaults.set(10, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 10)
    }

    /// 测试：越界值 0 和 11 统一按缺省值 2 处理
    func testTargetCountRejectsOutOfBoundsValues() {
        defaults.set(0, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)

        defaults.set(11, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)
    }

    /// 测试：布尔值不隐式转换为 N
    func testTargetCountRejectsBooleanValues() {
        defaults.set(true, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)

        defaults.set(false, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)
    }

    /// 测试：数字字符串不隐式转换为 N
    func testTargetCountRejectsNumericStrings() {
        defaults.set("5", forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)
    }

    /// 测试：分数不作为 N
    func testTargetCountRejectsFractionalValues() {
        defaults.set(2.5, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)

        defaults.set(0.5, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)
    }

    /// 测试：超出 Int 表达范围的数值按缺省值处理
    func testTargetCountRejectsOverflowValues() {
        defaults.set(1e30, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)
    }

    /// 测试：负整数原始落盘按缺省值处理
    func testTargetCountRejectsNegativeRawValues() {
        defaults.set(-3, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 2)
    }

    // MARK: - N 写入规则

    /// 测试：setter 写入有效值并返回该值
    func testSetterWritesValidValue() {
        XCTAssertEqual(SessionRecordManager.setPlayPlanQueueTargetCount(7, defaults: defaults), 7)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 7)
    }

    /// 测试：setter 忽略越界输入并返回当前有效值，不产生写入
    func testSetterIgnoresOutOfBoundsInputAndReturnsCurrentValidValue() {
        XCTAssertEqual(SessionRecordManager.setPlayPlanQueueTargetCount(0, defaults: defaults), 2)
        XCTAssertEqual(SessionRecordManager.setPlayPlanQueueTargetCount(11, defaults: defaults), 2)
        XCTAssertNil(defaults.object(forKey: targetCountKey))

        defaults.set(5, forKey: targetCountKey)
        XCTAssertEqual(SessionRecordManager.setPlayPlanQueueTargetCount(-3, defaults: defaults), 5)
        XCTAssertEqual(SessionRecordManager.playPlanQueueTargetCount(defaults: defaults), 5)
    }

    // MARK: - 候选资格

    /// 测试：资格只接受已完成（含 nil 旧数据）且播放次数为正的记录，
    /// 排除默认会话、未命名记录，按 ID 去重，并按次数、名称、ID 排序
    func testEligibleCandidatesFilterStatusCountsAndSort() {
        let metadataList: [SessionRecordMetadata] = [
            makePlanMetadata(id: "id-a", name: "书一", makeStatus: .completed),
            makePlanMetadata(id: "id-c", name: "书二"),
            makePlanMetadata(id: "m", makeStatus: .making),
            makePlanMetadata(id: "i", makeStatus: .incomplete),
            makePlanMetadata(id: Constants.DefaultSession.id, name: "默认"),
            makePlanMetadata(id: "u", name: "26.12.13 未命名记录"),
            makePlanMetadata(id: "ns", name: "无统计"),
            makePlanMetadata(id: "z0", name: "零次数"),
            makePlanMetadata(id: "zn", name: "负次数"),
            makePlanMetadata(id: "id-a", name: "书一重复", makeStatus: .completed),
            makePlanMetadata(id: "id-b", name: "书一", makeStatus: .completed),
        ]
        let stats: [String: PlayStatInfo] = [
            "id-a": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 3),
            "id-c": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 1),
            "m": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 5),
            "i": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 5),
            Constants.DefaultSession.id: PlayStatInfo(lastPlayedAt: fixedNow, playCount: 5),
            "u": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 5),
            "z0": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 0),
            "zn": PlayStatInfo(lastPlayedAt: fixedNow, playCount: -2),
            "id-b": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 3),
        ]

        let candidates = SessionRecordManager.eligibleSupplementCandidates(in: metadataList, statsMap: stats)
        XCTAssertEqual(candidates.map(\.id), ["id-c", "id-a", "id-b"])
        XCTAssertEqual(candidates.map(\.playCount), [1, 3, 3])
    }

    /// 测试：播放次数相同、名称不同时按名称次序决胜
    func testEligibleCandidatesTieBreaksByNameWhenCountsEqual() {
        let metadataList = [
            makePlanMetadata(id: "m-jia", name: "名称甲", makeStatus: .completed),
            makePlanMetadata(id: "m-yi", name: "名称乙", makeStatus: .completed),
        ]
        let stats = [
            "m-jia": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 4),
            "m-yi": PlayStatInfo(lastPlayedAt: fixedNow, playCount: 4),
        ]

        let candidates = SessionRecordManager.eligibleSupplementCandidates(in: metadataList, statsMap: stats)
        XCTAssertEqual(candidates.map(\.id), ["m-yi", "m-jia"])
    }

    /// 测试：权重先转 Double 再加 1，Int.max 播放次数不溢出
    func testWeightHandlesMaxPlayCountWithoutOverflow() {
        let candidate = makeCandidate(id: "big", name: "大次数", playCount: Int.max)
        XCTAssertTrue(candidate.weight.isFinite)
        XCTAssertEqual(candidate.weight, 1 / (Double(Int.max) + 1), accuracy: 1e-30)
    }
}

<!-- SUMMARY: 项目教训：PhotoTTS开发中踩过的坑和经验，AI自主维护 -->
# 项目教训

AI 自主维护，人工可通过提示或建议触发新增/修正。
项目教训绑定 PhotoTTS，不随 Harness 模板提取。

---

### P001: MultipeerConnectivity 重复传输失败 -- MCSession stale 状态 + SwiftUI alert 互斥

现象：设备间传输记录一次后，再次传输时看不到对方设备，或点击传输后无响应（等待 300s 超时）。

根因：
1. 接收方传输完成后 MCSession 处于 stale 状态（已断连的 peer 仍在 session 中），同一 MCPeerID 再次连接时 MPC 框架可能无法正常建立连接
2. 接收方 "接收完成" alert 阻塞了新到达的邀请 alert（SwiftUI 同一视图多个 .alert 只显示一个），用户关闭完成 alert 时 reset() 清除了新邀请的 pendingInvitation 且未 reject，导致发送方 invitationHandler 永远得不到响应
3. 发送方 DeviceTransferView.onDisappear 中 reset() 停止了广播（advertising）但未重启，设备对其他设备不可见

教训：
- MPC 传输完成/失败后必须 teardown + recreate MCSession，不可复用已断连的 session
- 清除 pendingInvitation 前必须先 reject（调用 handler(false)），否则对端等待超时
- 任何停止 advertising 的路径都必须有对应的重启路径
- SwiftUI 同一视图上多个 .alert 会互相阻塞，接收新邀请时应先清理已完成状态

来源：2026-04-19 传输记录二次传输失败修复

### P002: 设备传输判重不能依赖短时 metadata 缓存

现象：发送方再次制作后沿用原 session ID，接收方即使已经删除旧记录，重新传输时仍可能被判定为“ID 重复”并直接跳过。

根因：
1. `SessionRecordManager.getAllSessionMetadata()` 有 2 秒短时缓存，适合首页等读多写少场景
2. `PeerTransferManager` 邀请阶段的重复检查，以及导入阶段的 ID 判重，直接复用了这层缓存
3. 当本地删除刚发生、磁盘已变化但缓存尚未刷新时，传输链路会把已删除记录误判成仍然存在

教训：
- 任何“删除后立即判重”的传输/导入路径，都必须强制刷盘读取 metadata，不能复用短时缓存
- 短时缓存只适用于展示和普通查询；影响导入/覆盖/去重决策的路径，必须优先保证一致性

来源：2026-05-01 再次制作后设备传输误判重复修复

### P003: 导出快照的完整性清单必须基于目标快照文件

现象：再次制作后的记录在发送端本地可正常使用，但传输到接收方后会被判定为“完整性校验失败”。

根因：
1. 导出快照时，文件是先从源目录复制到导出目录
2. 旧实现生成 `integrity.json` 时，对多数文件使用的是“源目录文件”的 MD5/size，而不是“导出目录里的实际快照文件”
3. 一旦导出过程中源目录文件发生回写，哪怕用户是在再次制作完成很久以后才发起传输，导出包里的文件和完整性清单仍可能不一致

教训：
- `integrity.json` 的职责是描述“导出快照本身”，因此 MD5/size 必须全部从目标快照文件读取
- 任何快照/归档/备份流程，只要存在“先复制、后校验”的步骤，校验源都必须指向复制结果，不能混用在线源文件

来源：2026-05-01 再次制作记录传输完整性校验失败修复

### P004: 要点媒体进度条依赖要点 TTS 独立分段

现象：播放到要点视频时，视频能作为要点媒体播放，但进度条上没有体现要点页独立位置；早期要点图片场景曾能体现。

根因：
1. PlayView 进度条的可跳转位置来自 `textSegmentRanges`，但实际连续播放和时间显示由 `TTSAudioSegment.duration` 组成的 `PlaybackTimeline` 驱动
2. `ImageToSpeechCoordinator.buildTTSSegments` 会把相邻短文本聚合到同一个 TTS 段
3. 当 LLM 要点文本较短且前一页正文也较短时，末尾要点虚拟页会被合并进前一段，导致要点媒体页没有独立音频段时间点

教训：
- 要点媒体是否为图片或视频不应影响进度条；关键是 `hasVirtualPage` 对应的要点 TTS 必须独立分段
- 排查播放进度问题时，不能只看 PlayView UI；必须同时追踪 Coordinator 输出的 `audioSegments` 和 SessionRecord 持久化结果
- 修改 TTS 聚合策略时，要保留“普通短页可合并”和“要点虚拟页独立”的双重约束，并用单测覆盖

来源：2026-06-13 要点视频未体现在播放进度条修复

### P005: MultipeerConnectivity 无法强制 WiFi-Only，仅蓝牙时"能发现能连但传输失败"

现象：发送方仅有蓝牙（无 Wi-Fi/局域网）时，能发现接收方、能建连、接收方还能判重，但数据传输失败。曾尝试改用 send 分片支持蓝牙，但蓝牙下 send 单条过大触发会话断开、且 send 不阻塞导致发送方进度失真，问题过多，最终放弃蓝牙、改全链路 WiFi-Only。

根因：
1. MCSession.sendResource(at:) 的文件资源传输仅 Wi-Fi 可用；仅蓝牙连接下不可用
2. MCSession.send(_:toPeers:with:) 小消息支持 Wi-Fi 与蓝牙，故发现/建连/邀请信令均能在蓝牙下完成，表现为"能连上但传不动"
3. MultipeerConnectivity 无 transport 控制 API，无法强制"仅 Wi-Fi、禁用蓝牙"，MPC 自动选路（优先 Wi-Fi、蓝牙兜底）

教训：
- MPC 设备间传输不要尝试支持仅蓝牙场景：sendResource 仅 Wi-Fi；send 分片虽支持蓝牙但单条过大断连、不阻塞致进度失真，代价过大
- 要实现"WiFi-Only、不支持蓝牙"，不能用 MPC 的 transport 控制（无此 API），而用 NWPathMonitor 检测 Wi-Fi 可用性作前置门禁：无 Wi-Fi 时不发现/不广播，蓝牙-only 设备被排除在发现阶段之外，失败清晰
- NWPathMonitor 检测 Wi-Fi 接口已关联（availableInterfaces 含 .wifi），局域网即可、不要求互联网；AWDL（Wi-Fi 开但无 LAN）测不到，若需支持无 LAN 点对点要改用 Network framework + Bonjour

来源：2026-08-03 仅蓝牙下设备传输失败、改全链路 WiFi-Only

### P006: 首页待办状态实时刷新不能只更新播放统计
- 现象：播放计划内 2 本绘本，只播完第 1 本，退出播放器后首页第 1 本卡片仍显示未读（日期样式），与实际已播不符
- 根因：HomePageView 收到 playHistoryDidUpdate 后仅合并 playStatsMap；todoRecordIds 只在全量刷新（applySort）或整日播完（checkAndMarkTodoDateIfNeeded）时才重算；且卡片 playStatsText 中 isTodo 分支优先于 playStats 分支，待办样式遮蔽了已播状态
- 教训：派生状态（todoRecordIds）与源数据（playStatsMap）分离存放时，任何源数据实时更新路径都必须同步重算派生状态；展示层多状态分支要明确优先级（实际状态 > 计划样式）
- 来源：2026-10-24 prd/03-prd-specs.md 播放 Issue（2个计划只听第1个状态未更新）

### P007: 并行运行两个 xcodebuild test 会产生假失败

现象：全量单元测试运行中出现 1 例与变更无关的失败（PhotoTTSAppTests.testPreloadHomeCardCoverCachesFallbackImage），同期另一 subagent 正在并发运行仅含单测试类的 xcodebuild 并移动源文件。

根因：两个 xcodebuild test 进程同时构建/占用同一模拟器克隆池，且其中一个在构建窗口内移动了源文件，导致被并发运行的测试拿到中间状态的构建产物或资源竞争，出现与代码无关的偶发失败。

教训：
- 不要并行运行两个 xcodebuild（build 或 test）；需要并行扫描/审查时，构建与测试串行安排
- 出现与变更模块无交集的测试失败时，先在无并发构建的条件下重跑全量验证，再判定是否真实回归

来源：2026-12-12 播放计划自动退出迭代 Phase 5 验收

### P008: 跨记录去重不能用对象地址（ObjectIdentifier）做长期键

现象：连播队列切换到下一条记录后，新记录的 AVAudioPlayer 播完回调可能被去重逻辑静默拒绝，播放挂起（不自动连播、不退出）。

根因：旧记录的 AVAudioPlayer 释放后，内存分配器可能把同一地址分配给新记录的播放器；按 ObjectIdentifier 维护的"已消费"集合跨记录不清空时，新播放器的合法回调被误判为重复回调。要点媒体等待分支（先释放旧播放器、异步后创建新播放器）同样触发地址复用。

教训：
- 以对象地址做去重键时，去重集合的生命周期必须短于地址可被复用的间隔（新对象赋值处重置），或改用弱引用/每记录作用域
- 同类陷阱同样适用于以指针/句柄为键的字典与集合

来源：2026-12-12 PlayView 完成去重代码审查

### P009: 数据旁路写入必须补发变更通知（播放记录传输覆盖 history 后计划不更新）

- 现象：playOnly 传输播放记录、部分记录从未播变为已播后，播放计划页、首页派生、我的页今日状态均不更新，计划自动重生成与完成升序判定也不触发
- 根因：playOnly 接收路径经 applyHistoryPackage 直接覆盖 history.json 后只更新传输状态，不发布 playHistoryDidUpdate/sessionsDidImport，也不触发 PlayHistoryManager 完成升序检查；而计划页/首页/我的页刷新、PlayPlanAutoRegenerateCoordinator 自动重生成、完成升序判定全部依赖这些通知感知
- 教训：
- 不经正常业务入口（recordPlay/importSessions）的旁路数据写入，必须在写盘成功后补齐该入口对应的全部变更通知与下游判定触发，口径对齐正常路径
- 新增数据写入路径时，逐个排查通知订阅方（ NotificationCenter 监听处）确认感知链路完整，而不是只验证落盘正确
- 来源：2026-12-14 播放记录传输后计划未及时更新修复

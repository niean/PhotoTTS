<!-- SUMMARY: 关键模式：跨Tab协调/PlayView横竖屏/图片按需加载/OCR并发/全屏覆盖/多任务后台制作(OCR闸门)/默认会话保护/iPad适配/错误分层/防息屏/日志双写/播放记录传输(WiFi-Only门禁)/传输空间预检/记录筛选统一查询(最近制作)/计划播完自动退出/播放计划快照 -->
# 关键代码模式

项目中反复出现但不易从单个文件推断的模式，供新功能实现时参照。

## 模式一：管理页->制作跨 Tab 协调

SessionRecordListView 的记录制作/前台操作写入 AppState.sessionIdToLoadIntoMake / makeTaskIdToReconnect，设 selectedTab=1。MakeView 在 .onAppear 和 .onChange(of: selectedTab) 中同时检测并消费（立即置 nil）。新建入口位于制作页右上角菜单，直接打开相机或选图，无需跨 Tab 标志；取消后留在空白制作页。

陷阱：不能只在 onAppear 消费，Tab 切换时 onAppear 不一定触发（视图可能已存在），必须同时监听 onChange。

## 模式二：PlayView 竖屏播放器 + 横屏控制层

设备始终竖屏，不做横屏旋转。控制层（PlayerControlLayer）按横屏布局，通过 .rotationEffect(.degrees(90)) 旋转覆盖在竖屏图片之上。旋转映射（+90° CW）：HStack 左→右在用户横屏视角下保持不变。

### 入参
两种互斥入参，均通过 .fullScreenCover 打开：
- recordId：已保存记录，按需 loadImage，禁止 getImages() 全量加载
- preloadedRecord：未保存制作中记录，图片已在内存

### 图片切换
三种方式：(1) 播放中音频进度自动驱动（updateCurrentImageIndex 基于 textSegmentRanges）；(2) 拖动进度条跳转（seekToRatio snap 到最近分割点，维持原播放状态）；(3) 暂停后滑动手势（DragGesture on 底层 Color，方向受 animationStyle 管控）。

### 多段音频连续播放
PlayView 通过 `PlaybackTimeline` 将多个 `TTSAudioSegment.duration` 抽象成统一全局时间轴，再把全局时间映射为“当前段索引 + 段内时间”。段结束时自动切到下一段继续播放，进度条、自动翻页、暂停后手势翻页都始终基于全局时间工作，因此用户感知仍是一条连续朗读。旧记录 `audioSegments` 为空时回退到单 `AVAudioPlayer` 路径。

### 要点媒体视觉层
要点虚拟页的 EndPicts 媒体由 PlayView 在记录进入播放后预加载并且每条记录只消费一次轮询队列，PlayerImageView 只渲染 PlayView 传入的 highlightsImage 或 highlightsPlayer。图片按播放全屏尺寸降采样；视频使用静音 AVPlayer 预先等待 ready，要点 TTS 段覆盖虚拟页索引时，如视频未 ready 则延迟该段 TTS 启动，ready 后同步启动 TTS 与静音循环视频。AVPlayer 必须 isMuted=true，不展示系统控制，不接管音频会话；TTS 的 AVAudioPlayer 仍是唯一有声播放源。暂停/恢复、进度跳转、连播切换或退出视图时，PlayView 负责同步暂停/seek 视频并移除 KVO、循环 observer 与 player。

要点媒体池变化由 SessionRecordManager 重置轮询队列，并通过 Constants.NotificationNames.endPictQueueDidReset 携带 direction 通知管理页队列子视图刷新。通知必须在主线程发布；EndPictQueueSectionView 只响应 direction 匹配的通知，避免横向/纵向队列互相刷新。

### 控制层
PlayerControlLayer 悬浮在图片之上（isOverlayVisible 控制显隐），通过回调与 PlayView 交互。用户横屏 bottom-left：播放/暂停 + 进度条（PlayerProgressBar）。用户横屏 top-right：退出 + "播完本集"开关（autoStopEnabled，默认开启）。

### 连播队列
queueRecordIds 参数（默认空），由 HomePageView 根据播放计划开关和记录是否在计划内选择不同策略：
- 播放计划关闭或记录不在计划内：queueRecordIds = [id]（仅单条播放）
- 播放计划开启且记录在计划内：经 buildHomePlanQueue 构建快照第1组后缀队列（位置跳过 + 重复保留，见"播放计划快照"）
播完后 advanceToNextRecord：过渡页面 -> 预加载 -> 自动播放。MakeView 不传队列。UI 文本显示为"计划内连播"。PlayHistoryManager 记录播放后发送 playHistoryDidUpdate，HomePageView 刷新可见卡片播放统计并按快照派生结果即时更新卡片（第2+组未播成员保持隐藏，已播卡片播放次数优先于待办样式），避免已播的计划内绘本仍显示为未读。

### 播放计划快照
计划从"每日补入队列"重构为持久化分组快照 PlayPlanSnapshot（UserDefaults 单键 play_plan_snapshot，JSON Data，固定 .secondsSince1970 编解码，载荷结构见 04-data-boundaries.md）。生成：全库 metadata（无 30 天窗口），未播按 namePrefixDate 本地日升序分组，每个日期组保留全部未播（不足 N 本补已播、达到 N 本不再补）；已播填充组按权重 1/(playCount+1) 从共享无放回池采样（池耗尽重开一轮），优先保持组总时长 <= Constants.PlayPlanQueue.groupDurationLimitSeconds=1800；同一系列的已播记录全计划仅保留一个（优先不同系列，无可用时回退补足不产生空位；未分类回退值不参与限制，playPlanSeriesKey 单一口径，生成与重选共用）。组数 = max(7, 未播日期数)（Constants.PlayPlanQueue.minGroupCount）。仅"生成计划"按钮触发生成（存在有效快照时覆盖需确认），生成重置 completedDay；生成入口受总开关门禁（isPlayPlanMasterSwitchOn 严格读取，关闭时跳过生成），关闭总开关即经 clearPlayPlanSnapshot 清空快照（发布 playPlanSnapshotDidClear，首页/我的/计划页订阅重载），重新开启需再次生成。自动重生成：PlayPlanAutoRegenerateCoordinator（main actor 单例，应用启动 start() 订阅 sessionMetadataDidUpdate/sessionsDidImport）在开关开启且存在有效快照时，未播记录变更（新制作/传输导入/改名改日期，updateSession 成功后补发元数据通知）触发后台重生成；一致性靠 2 秒尾随防抖（批量导入合并）+ 单飞尾随（生成期间新事件完成后重跑）+ 未播投影比对跳过无变化提交（防无关事件重置当日配额）；updateSession 原本不发布元数据通知，改名触达计划与首页依赖该补发。开机一致性检查：应用启动经 performLaunchCheck 延迟 Constants.PlayPlanQueue.launchConsistencyCheckDelaySeconds=3 秒走同一 handleLibraryChanged 管线（进程生命周期至多安排一次，资格不满足不重试），兜底通知链路遗漏导致的计划与真实库不一致（成员删除/失效、未播转已播、遗漏未播未入计划三类，双向比对）。比对提交决策收口 coordinator.applyScannedLibraryState（四重守卫：资格、快照有效、expectedRevision 匹配、未播投影差异，全部通过才经 generatePlayPlanSnapshot 完整生成，结束 defer generationDidFinish 恰好一次）；投影比对用 unplayedDateProjection（仅 dayStart 非空组内 kind==.unplayed 成员 ID，随机已播补位不参与比对——整组比对会因补位采样随机性误提交，2026-12-15 修复）；扫描组经 buildPlayPlanGroups 三参数重载（确定性未播日期组，与 buildDefaultUnreadDateGroups 同源无采样），revision 与日历在后台调度前于主 actor 捕获。资格判定单一来源 SessionRecordManager.eligibleSupplementCandidates(in:statsMap:)（makeStatus 经 hasCompletedMakeStatus 收口，nil 视为已完成；排除内置默认会话与未命名记录，经 isUnnamedRecord 公开谓词），生成与重选共用。

快照提交单一收口：所有变更（生成/重选/完成前移）经同一提交路径 校验 -> 编码 -> 单次 UserDefaults 写入 -> 发布一次 Constants.NotificationNames.playPlanSnapshotDidCommit；PlayPlanView 经通知驱动重载，避免多处直写偏好。generatedAt 语义：仅手动"生成计划"与自动重生成提交新快照时刷新，完成前移与重选沿用原值；PlayPlanView 脚注据此展示"当前计划生成于yyMMdd HH:mm"（POSIX 固定 24 小时制格式避免系统 12 小时制影响），分组自然更替不改变展示时间。页面展示路径（PlayPlanView 重载与 MeTabView 今日状态派生）为成员级按需同步加载 SessionRecordManager.loadPlayPlanMemberDisplayData(memberIds:)（快照成员体量有限，主线程直读逐会话 metadata.json/history.json，消除懒加载空白）；全库扫描路径（生成/重选候选池、首页派生）保留 loadPlayPlanMetadata 后台线程执行。

首页快照派生：HomePageView 不维护独立计划状态，纯派生（HomePlanDerivation：isPlanActive/pinnedIds/hiddenIds；deriveHomePlanVisibility；applyingPlanOrdering；buildHomePlanQueue = 第1组后缀 + 位置跳过 + 重复保留）。开关开启但无有效快照时走 deriveDefaultPlanVisibility 默认未读日期分组（模拟计划展示：未读按 namePrefixDate 本地日从老到新分组，最老日期组置前、其余组未读隐藏、已播不分组；无快照即无计划语义，合成第1组卡片点击回退普通单条播放），有有效快照时沿用快照派生，开关关闭一律 .empty 基础展示（2026-12-13 教训：关闭时以空统计走默认分组派生会把全部记录判为未读、只留置前位），两路径共用 applyingPlanOrdering。计划页同口径：开关开启且未生成时经 buildDefaultUnreadDateGroups（与生成共用 eligiblePlayPlanRecords 资格口径与组内排序）后台合成默认分组预览渲染（带代际守卫，不落盘）；今日状态维持既有"预计 X 分钟"模式——无快照时经 PlayPlanTodayStatus.deriveFromDefaultGroups 以默认分组第 1 组（最老未读日期）可用成员时长和派生，与快照派生同口径（我的页行摘要共用，MeTabView 无快照时走后台默认分组派生）。发布门禁 isBatchResultCurrent 覆盖生成/筛选/Tab切换/revision/本地日变化，过期批次不发布；门禁依赖的视图 planRevision 必须在 loadBatch 捕获块从持久化快照种子化（seededPlanRevision），否则首次加载"捕获修订 vs nil"恒失败、isLoading 永不清除（首页卡加载中，2026-12-13 教训）。第1组可用成员置顶于筛选结果之前（沿用既有卡片样式，无新增计划角标）；第2+组未播隐藏、已播正常展示；同一 ID 仅一张卡片。播放请求互斥沿用 PlanPlaybackRequestCoordinator（UUID 令牌，禁用对象地址防 P008）+ AppState.isPlayViewActive。

每日配额与完成升序：每日仅第1组可播/可展示；第1组未播成员全部变已播（且未播数 > 0，纯已播组/空组永不自动完成）时写入 completedDay=今天、删除第1组、其余组前移（不重采样、不补流）。当日完成后恢复正常首页排序、允许单条播放，但所有组的未播 ID 保持隐藏。完成判定挂钩 PlayHistoryManager.recordPlay 在历史追加之后（主开关 play_plan_enabled 门控，关闭时冻结），独立于首页可见性。末组完成可能写入零组快照（读为无效，计划页提示重新生成）。

生成/重选 epoch 防护：PlayPlanView 以 action epoch 守卫异步结果回写，过期动作结果不应用；重选（重选）是唯一的位置级变更：排除原 ID 与全部未播位，优先排除其他已播位，revision 校验防止并发覆盖。计划页成员标记：未播/已播·N次/已删除/失效；重名以短 ID 后缀区分。

### 计划播完自动退出
isPlanQueue 标志由 HomePageView 构建队列时随 PlayFromHomeItem 传入：队列非空且首项为所选记录才认定（含单条），错位/为空回退普通单条。PlayView 内 PlanAutoExitGate 保存本次呈现的队列资格（单向失效：手动下一条、加载失败跳过、音频失败继续、解码错误均撤销，成功结果不得恢复）与完成去重（consumeFinish 按播放器对象身份+会话令牌双校验，consume 前置；新 AVAudioPlayer 赋值处重置已消费集合，防地址复用误判）。队列末项自然播完且开关开启时启动倒计时（AutoExitCountdownController，时钟/调度可注入），到期同步核验前台活跃且无进行中制作/传输，通过后调用可注入 exitAction（生产 exit(0)）。开关持久化 UserDefaults 键 play_plan_auto_exit_enabled，读取统一走 SettingsManager.playPlanAutoExitEnabled()（严格布尔：非桥接布尔按关闭处理）。倒计时期间遮罩阻断底层交互与 VoiceOver，传输邀请/接收提示 alert 接管时取消倒计时并正常关闭播放器。

### 播放互斥
AppState.isPlayViewActive 全局标志，任意时刻只允许一个记录播放。三个触发点打开前检查，为 true 时拒绝。

### 手势分层隔离
底层 Color `.simultaneousGesture(DragGesture)` 响应滑动，`.onTapGesture` 响应单击/双击。图片层 allowsHitTesting(false)。控制层可见时两层隔离：(1) 底层 guard `!isOverlayVisible`；(2) 控制层 `.contentShape(Rectangle())` 阻止穿透。滑动方向受 animationStyle 管控。浮层 3s 无操作自动隐藏。

### 翻页动画
AnimationStyle 枚举控制方向（rightToLeft/topToBottom），@State isForwardTransition 记录方向。.transition 根据 (animationStyle, isForwardTransition) 二维组合选择插入/移除边缘。.animation(.easeInOut(duration: 0.3)) 驱动。

## 模式三：图片按需加载与缓存

用于 PlayView 全屏播放翻页。调用链：FullScreenImageContent(useOnDemand) -> OnDemandImagePage。onAppear 先查 NSCache（countLimit=6），命中同步显示；未命中后台调 loadImage（1024pt），主线程动画更新。切页 preloadAdjacentImages 预加载前后一张。loadImage 内部用 Image I/O 直接生成目标尺寸。

新增全屏图片浏览应复用 FullScreenImageContent + OnDemandImagePage。

## 模式四：OCR 并发分批处理

ImageToSpeechCoordinator.performConcurrentOCR：按 ocr_concurrent_count（config sys 节）分批 chunked，每批 withTaskGroup 并发执行 OCRService.recognizeText。失败返回 ""（保持索引）。每批完成更新进度（OCR 0~50%，LLM 50~70%，TTS 70~100%）。拼接时剔除 ocrEmptyResultIndicator，检查总长度不超 tts_text_max_length。

扩展 OCR 应在此函数修改，不在 UI 层自行并发。

## 模式六：全屏覆盖层（fullScreenKind）

AppState.fullScreenKind 控制，CustomZStack 根层渲染：fullScreenKind != .loading 时显示 MainTabView，有 kind 时叠加 FullScreenPageContainer（zIndex 100）。

新增全屏场景加 FullScreenPageKind case + FullScreenPageContainer switch 处理。PlayView 例外（通过 fullScreenCover 弹出）。

## 模式七：多任务后台制作 + OCR 跨任务串行闸门

BackgroundMakeManager 以 `tasks: [String: MakeTask]` 字典按 sessionId 索引多个并发任务，上限 `Constants.BackgroundMake.maxConcurrentTasks`（默认 10）。`hasCapacity` 判定是否可再启动；`activeTaskCount` 只统计 `!isCompleted` 任务（完成/失败不占额）。`task(for:)` 按 id 精准定位（含已完成供 UI 消费结果），`activeTask(for:)` 仅返回未完成任务，`removeTask/cancelTask` 按 id 原子清理。

启动流程：MakeView.processImages() 调 `startMaking(images:startingFrom:...reuseSessionId:)` 返回 sessionId。startMaking 先校验 `reuseSessionId` 指向的任务是否仍活跃（是则拒绝重入）、再校验 `hasCapacity`，通过后创建 MakeTask（持有独立 Coordinator，`ownerTaskId=sessionId`）写入 tasks 字典；重 I/O（草稿保存 + jpegData 转换 + Coordinator 启动）移到 `DispatchQueue.global(qos: .userInitiated)`，主线程立即返回。

OCR 跨任务串行：独立 `actor OCRGlobalSerialGate`（Core/Handlers/Image/OCRGlobalSerialGate.swift）持有 FIFO 队列。`ImageToSpeechCoordinator.performConcurrentOCR` 首行 `await OCRGlobalSerialGate.shared.acquire(taskId: ownerTaskId)`，`defer { Task { await release(taskId:) } }` 保证抛错/取消路径释放。单任务内仍按 `ocr_concurrent_count` 分批并发；跨任务 OCR 阶段整体互斥，满足 OCR API 并发配额限制。LLM/TTS 不获取闸门，跨任务自由并行。

TTS 分段制作：`ImageToSpeechCoordinator.buildTTSSegments` 以单张图片文本为最小原子，按 `Constants.TTS.segmentCharacterLimit` 聚合多个 OCR 段，并为每段分配稳定 `sequenceNumber`。存在 `hasVirtualPage` 时，末尾要点虚拟页必须独立成段，避免被前一页短文本合并后导致 PlayView 进度条和要点媒体页缺少独立时间位置。`synthesizeSegmentedSpeech` 再按 `Constants.TTS.segmentConcurrentLimit`=5 分批并发调用 TTS；日志必须包含段编号、图片范围、字符数、耗时和成功/失败状态。进度通过 `StageResults.ttsSegmentCount/ttsCompletedSegmentCount/ttsCurrentSegmentNumber/...` 透传到 `BackgroundMakeManager.IntermediateResults`，MakeView 展示“音频分段 X/Y”和当前图片范围。

前台绑定：MakeView 通过 `@State observingTaskId` 绑定当前前台任务，`.onReceive(bgMakeManager.objectWillChange)` 同步进度/结果。新发起任务后 `observingTaskId = sessionId` 立即覆写；从管理页点"制作"按钮切前台，经 `appState.makeTaskIdToReconnect` 或 `sessionIdToLoadIntoMake` 路径触发 `reconnectToBackgroundTask()`。其中，管理页对活跃 `isMaking` 记录的左滑按钮为"前台"，写入 `makeTaskIdToReconnect`；未完成但非活跃记录仍走"制作"按钮，写入 `sessionIdToLoadIntoMake`。任意时刻制作页仅观察 1 个前台任务，其它任务在后台继续运行，通过管理页记录卡"制作中 XX%"展示（`task(for: metadata.id).progress` 按 id 精准匹配）。

前台隔离：重连后台任务时，MakeView 会先清理 `failedSessionId`、错误态、OCR/TTS 结果和中间结果等前台态，再按当前 `sessionId` 从草稿记录恢复图片并同步进度。页面上的取消、继续制作、重试等操作都只以当前 `observingTaskId` 为目标，不应影响其它后台任务。

入口：制作页（MakeView）右上角"+"菜单前两项依次为"拍照制作/选图制作"，随后分隔符及原有操作，制作中仍可新建。`beginNewMaking(useCamera:)` 先解除前台观察并完整清理状态，再打开相机或选图；不取消、不移除原后台任务，新任务不复用原 sessionId。首页和管理页均无新建制作入口。

上下文隔离：MakeView 用 `makeContextID` 标识前台上下文，清空、新建、加载记录及重连时更新。记录图片加载、相机延迟提交、权限请求、草稿保存、手动保存、选图绑定读写与回调、拖拽回调均校验捕获的上下文，过期结果不更新前台。手动保存先快照数据，旧上下文保存与历史登记正常完成，但不清空或跳转新页面。`clearAllState` 同时清空中间结果、图片缓存、错误和保存状态。

完成/失败持久化：完成后后台 `updateSessionWithResults` 更新 record.json/音频/makeStatus=completed，随后 addMakeEvent 写入制作历史事件（直接调用，绕过 recordSave 的名称过滤；loadEntries 聚合时按当前名称过滤）。失败时保留草稿并标记 `makeStatus=incomplete`（通过 updateDraftMakeStatus），不删除草稿；取消时删除草稿。

列表展示：列表中 isMaking 记录显示"制作中"标签，isIncomplete 记录显示"未完成"标签。incomplete 记录允许查看/编辑/重新制作/删除，禁止播放；首页不展示 incomplete 记录（getSessionMetadataPage excludeIncomplete 参数）。

再次制作：管理 Tab 点击"制作"按钮调 loadRecordIntoMake(sessionId:)，从 SessionRecord 还原全量状态（图片/OCR/LLM/TTS 音频/IntermediateResults），设置 isProcessing=true + currentOperation="再次制作" + processingProgress=实际完成进度，不调用 onImagesChanged()、不自动触发制作。用户通过更多菜单选择 OCR/LLM/TTS 环节手动触发。进度计算：有音频1.0/仅OCR+LLM0.7/仅OCR0.5/无OCR0.0。

## 模式九：默认会话只读保护

内置默认会话（Constants.DefaultSession.id）除播放外禁止所有操作，三层协防：

1. Model 层：SessionRecordMetadata.isDefault 计算属性（id == Constants.DefaultSession.id），UI 层统一判断入口
2. UI 层：SessionRecordListView 构建 SessionRecordRow 时，isDefault 为 true 则除 onLoad（播放）外所有闭包传 nil（onView/onEdit/onExport/onDelete/onLoadToMake），更多菜单自动隐藏
3. Manager 层：SessionRecordManager.updateSession/exportSession 开头拦截默认会话（isBundledDefaultSession），返回失败 + 警告日志；loadAllSessionHistories 跳过默认会话，使其不出现在播放历史和制作历史中；「最近制作」筛选（isRecentlyMade）显式排除默认会话（见模式十四）

新增默认会话限制应在这三层同步添加防护。

## 模式十：iPad 自适应尺寸（DeviceScale）

Constants.DeviceScale 提供 iPadScale 和 adaptiveSize 函数，iPad 上将 iPhone 基准值乘以比例系数。

每个 UI struct（View/组件）添加私有快捷方法：
```swift
private func scaled(_ value: CGFloat) -> CGFloat {
    Constants.DeviceScale.adaptiveSize(iPhone: value)
}
```

嵌套 struct（如 MakeView.LayoutMetrics）无法访问外层方法时，直接调用 `Constants.DeviceScale.adaptiveSize(iPhone: value)`。

使用场景：
- 数值型尺寸：padding/frame/spacing/cornerRadius 等，scaled(iPhone基准值)
- 字体：统一通过 `Constants.Fonts` 引用（详见 ./03-conventions.md 字体章节）。自适应字体内部调 `DeviceScale.adaptiveSize`，固定字体不随设备缩放
- 全项目无 isPad 三元表达式控制尺寸，统一走 adaptiveSize

覆盖范围：主要 UI 视图和组件（PlayView/MakeView/SettingsView/HomePageView/SessionRecordListView/MakeHistoryView/PlayHistoryView/DebugLogView/CustomNavigationBar/MeTabView/SessionRecordDetailView/DeviceTransferView/TransferReceiverModifier/PaginationControl/LandscapeTipOverlay/EndPictManagementView/PlayPlanView/RecordAnalysisView/RealTimeMonitorView/CoverEditView/SessionSearchBar 等），新增 UI 文件应沿用同一模式。

## 模式十一：错误分层（Error Layering）

三层错误架构，确保用户消息友好、开发日志含技术细节：

服务层：OCRError/TTSError 实现 LocalizedError，提供 errorDescription（用户友好中文，无技术细节）+ technicalDescription（含错误码和内部信息，供 os.Logger）。新增服务级错误枚举必须遵循此双属性模式。

协调层：ImageToSpeechProcessingError 包装服务错误（.ocrFailed(Error)/.ttsFailed(Error)），errorDescription 委托给内层服务错误的 errorDescription。

NSError 创建：统一使用 Constants.ErrorInfo.domain / Constants.ErrorInfo.defaultCode，禁止硬编码 domain 字符串。

涉及文件：OCRService.swift（OCRError）、TTSService.swift（TTSError）、ImageToSpeechCoordinator.swift（ImageToSpeechProcessingError）、Constants.swift（ErrorInfo）。

## 模式十二：防息屏（Idle Timer）

App 打开期间始终防止屏幕自动熄灭：全局策略 + 场景级补偿。

全局策略：PhotoTTSApp init() 设置 `UIApplication.shared.isIdleTimerDisabled = true`，scenePhase 变为 .active 时再次设置（应对系统重置）。局部播放、暂停、播完、退出播放器、传输取消或重置等流程不得把该值改为 false，否则会破坏"只要打开 App 就不息屏"的产品预期。

场景级补偿：关键页面在各自启动入口重新设置 isIdleTimerDisabled = true：
- PlayView：startPlayback()、resumePlayback()
- MakeView：processImages()
- PeerTransferManager：startBrowsing()（传输开始）、session didReceiveStream（传输恢复）

陷阱：系统会在特定时机重置 isIdleTimerDisabled（如 App 回前台），不能只依赖全局 init() 设置。每个需要防息屏的场景必须在自己的启动入口独立设置。

新增防息屏页面应在对应的启动/恢复入口设置 `UIApplication.shared.isIdleTimerDisabled = true`，不要在页面退出或任务结束时恢复为 false。

## 模式十二：日志双写（os.Logger + DebugLogManager）

os.Logger 在非调试环境（设备独立运行、不连接 Xcode）下，`.info` 和 `.debug` 级别日志不输出到 stderr，导致 DebugLogManager 的 stderr 管道捕获机制无法采集这些日志。

双写机制：关键服务通过 `logInfo`/`logError`/`logWarning`/`logDebug` 辅助方法，同时写入 os.Logger（供 Xcode 控制台）和 `DebugLogManager.shared.directLog()`（直写日志文件，绕过管道）。

去重：directLog 写入时将消息存入环形缓冲区（容量 50），processLogData 在管道捕获到相同消息时检查缓冲区并跳过，防止调试环境下重复。

覆盖范围：TTSService（两个实现类 + Factory）、NetworkService、OCRService（+ Factory）、LLMService（DoubaoLLMService + OpenAILLMService + Factory）、ImageToSpeechCoordinator。

## 模式十三：播放记录传输（复用传输基础设施）

设备间传输复用现有 PeerTransferManager 的 MultipeerConnectivity 基础设施，通过 TransferMode 枚举区分 full / fullWithStats / playOnly 三种模式，避免新增独立的传输通道。

传输链路为 WiFi-Only（不支持蓝牙）：MPC 无 transport 控制 API、无法强制 WiFi-Only，且 sendResource 仅 Wi-Fi 可用（仅蓝牙时能发现/建连但数据传输失败）。故 PeerTransferManager 用 NWPathMonitor 常驻缓存 Wi-Fi 可用性（检测 Wi-Fi 接口已关联，局域网即可、不要求互联网），在 startBrowsing/startAdvertising 前置门禁：无 Wi-Fi 时发送方置 wifiUnavailable=true（DeviceTransferView 弹"无法传输"提示、点"返回"回上一页，不走 failedView 重试）、接收方静默不广播（不可被发现）。两端都门禁 => 蓝牙-only 设备被排除在发现阶段之外，失败清晰。

调用链：SessionRecordListView "更多" 菜单 -> 选择"传输播放记录" -> 设置 showPlayOnlyTransfer=true -> DeviceTransferView(transferMode: .playOnly) -> PeerTransferManager.invitePeerPlayOnly() -> 发送端打包 history.json（SessionRecordManager.packageHistoryFilesOnly） -> 接收端收到后识别 playOnly 模式 -> 解包覆盖本地 history.json（SessionRecordManager.applyHistoryPackage） -> 完成提示文本按模式区分（TransferReceiverModifier 根据 receivedTransferMode 切换文案）。

关键设计：
- TransferInvitationContext 携带 mode、totalSize 和 sessionIDs，随邀请信令传递给接收端；totalSize 由发送方邀请前按 TransferMode 预估，接收端在 didReceiveInvitationFromPeer 中设置 receivedTransferMode 并生成 StorageCheckResult
- full/fullWithStats 模式发送端自动去重：接收方通过 TransferConflictDecision 回传 existingIDs，发送方在 didReceive data 回调中过滤后仅打包不存在的记录；全部重复时直接完成不传输；决策超时（Constants.PeerTransfer.decisionTimeout）回退全量传输
- 接收方空间预检失败时不走正常接收：UI 只显示“确定”，PeerTransferManager.confirmInsufficientStorageInvitation 会短暂接受 MCSession，发送 TransferControlMessage.storageInsufficient 后 teardown，发送方收到后展示接收方剩余空间 X/需要 Y 并阻断打包
- 接收方无法读取剩余空间时 availableBytes=nil，StorageCheckResult.isEnough=true，UI 提示“已跳过可用空间检查”并保留正常接收/拒绝按钮
- 发送方处理 storageInsufficient 控制消息必须校验当前处于发送等待状态，且消息来源等于 pendingSendPeer，避免非当前 peer 终止传输
- full 模式传输完整记录但不保留播放统计；fullWithStats 传输完整记录并保留播放统计；playOnly 仅传输播放历史
- playOnly 模式发送端始终传输所有记录（不跳过重复），由接收端覆盖本地历史
- 发送端 playOnly 模式下仅打包 .json 文件（不传输图片/音频，体积显著减小）
- 接收端 didFinishReceivingResourceWithName 中按模式分流：full/fullWithStats 走完整解包流程（重复 session 仅覆盖 history.json），playOnly 走 applyHistoryPackage 覆盖本地历史
- full/fullWithStats 模式的完整记录判断优先依赖导出包或传输快照中的 `integrity.json`：该文件的职责就是供导入、接收时做完整性校验，校验清单覆盖目录内全部文件 MD5（不含自身）；接收到本地后会删除该文件，本地 `Documents/Sessions/{id}/` 仍以结构检查和业务文件为准
- 接收方通过 receiverExistingSessionIDs 在接受邀请时保存本地已有 sessionID，供传输完成后 applyHistoryPackage 使用（pendingInvitation 在接受后即被清除）
- cancelTransfer() / reset() 时清空 currentTransferMode 和 receiverExistingSessionIDs，先 reject 未处理的 pendingInvitation 再置 nil（避免发送方等待超时），但不关闭全局防息屏
- 接收方 didReceiveInvitationFromPeer 中检测 transferState 为 .completed/.failed 时，自动清理 stale 状态（teardownSession + createSession + 状态重置），确保同一 MCPeerID 可重新连接
- playOnly 播放历史应用成功后经 PeerTransferManager.notifyPlayHistoryApplied(importedCount:) 统一通知收口（received>0 才发布）：发布 playHistoryDidUpdate（计划页/我的页刷新）+ sessionsDidImport（首页刷新 + PlayPlanAutoRegenerateCoordinator 自动重生成），并调度 PlayHistoryManager.schedulePlayPlanCompletionCheck（第 1 组未播全部变已播时完成升序），口径对齐正常播放 recordPlay；接收中断恢复的 playOnly 分支同样走该收口，full 模式分支仍直发 sessionsDidImport
- DeviceTransferView.onDisappear 中 reset() 后延迟重启 startAdvertising()，确保设备可被附近设备发现

涉及文件：PeerTransferManager.swift（TransferMode / mode 字段 / invitePeerWithStats / invitePeerPlayOnly / sendPlayHistory / 模式分支）、SessionRecordManager.swift（packageHistoryFilesOnly / applyHistoryPackage）、SessionRecordListView.swift（菜单入口）、DeviceTransferView.swift（transferMode 参数）、TransferReceiverModifier.swift（按模式切换 UI 文案）。

新增设备间数据同步场景应优先复用 PeerTransferManager 传输通道，通过扩展 TransferMode 或新增上下文字段区分，避免另起独立的 MCP 连接。

## 模式十四：记录筛选统一查询（含最近制作时间窗口）

首页与管理页共用 SessionSearchBar 的筛选（系列/状态/关键词），全部收敛到 SessionRecordManager 统一查询链路：

- SessionReadStatusFilter 枚举承载状态下拉（已读/未读/最近制作 recentMade），单选互斥；下拉标题与占位维持「状态」
- 查询链路：getFilteredSessionMetadata / getSessionMetadataPage（分页透传同一 now）-> 内部静态 helper（readSessionMetadataList -> filterSessionMetadata -> sortSessionMetadata / paginateSessionMetadata），helper 通过参数注入目录、默认 metadata provider、播放统计 provider、now，供测试用临时目录隔离验证，生产路径实际复用同一实现
- recentMade 过滤：isRecentlyMade 谓词 `id != Constants.DefaultSession.id && createdAt ∈ [now - Constants.SessionFilter.recentMakeWindow(12h), now]`，闭区间、排除未来时间戳；按 createdAt（首次创建）判定，编辑/重制/导入不改变判定
- recentMade 分支不读取播放统计（playedSessionIdsProvider 仅 read/unread 分支求值）；默认会话显式排除（模式九 Manager 层防护的扩展）
- 时间基准为查询时快照：每次重载重新取 now，静置不自动刷新、跨 12h 边界不自动消失

涉及文件：SessionRecord.swift（SessionReadStatusFilter）、SessionRecordManager.swift（查询与 helper）、SessionSearchBar.swift（状态标签宽度 Constants.SearchBar.statusFilterWidth）、Constants.swift（SessionFilter.recentMakeWindow）、HomePageView.swift / SessionRecordListView.swift（调用方）。

新增记录筛选维度应扩展 SessionReadStatusFilter 或查询参数并走统一链路，禁止在页面层自行过滤。

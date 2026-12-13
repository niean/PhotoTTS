<!-- SUMMARY: 分层架构：表现层/协调层/能力层/系统集成/数据层，模块边界、全屏控制规则与播放计划快照架构 -->
# 架构与模块边界

## 分层

- 表现层（PhotoTTS/Sources/UI）：SwiftUI+UIKit 封装。主要视图：PhotoTTSApp（根）、MainTabView（底导）、HomePageView、MakeView（含 PhotoProcessingView）、MeTabView、PlayView（全屏播放）、SessionRecordListView、SessionRecordUnifiedView（保存/编辑/查看，位于 SessionRecordDetailView.swift）、AppLoadingView/AppIntroView（位于 AppPagesView.swift）、PaginationControl（分页控件）、ChangeLogsView（更新记录）、RealTimeMonitorView/RealTimeMonitorChartView（实时监控）、ReadingReportView（阅读报告）、DeviceTransferView/TransferReceiverModifier（设备传输）、EndPictManagementView（要点图片管理）、PlayPlanView（播放计划）
- 协调层（PhotoTTS/Sources/Core/Coordinators）：ImageToSpeechCoordinator 串联 OCR+LLM+TTS 三阶段流程，上报进度与结果
- 能力层（PhotoTTS/Sources/Core/Handlers+Managers）：OCRService、OCRTextProcessor、TTSService、LLMService、NetworkService、SettingsManager、SessionRecordManager、PlayHistoryManager、MakeHistoryManager、DebugLogManager、BackgroundMakeManager、OCRGlobalSerialGate、PerformanceMonitorManager、PeerTransferManager、ReadingReportManager。PlayHistoryManager/MakeHistoryManager 将数据存储委托 SessionRecordManager（会话级 history.json）。PlayHistoryManager.recordPlay 在追加播放历史之后触发播放计划完成判定（主开关门控，详见 05-key-patterns.md 播放计划快照）。BackgroundMakeManager 管理多个并发 MakeTask（上限 Constants.BackgroundMake.maxConcurrentTasks=10，每任务持有独立 Coordinator），以 tasks: [String: MakeTask] 字典按 sessionId 索引；同时 OCR 阶段跨任务整体互斥，由独立的 actor OCRGlobalSerialGate 提供 FIFO 闸门（acquire/release）。PerformanceMonitorManager 负责实时监控 CPU、内存、磁盘、网络指标。PeerTransferManager 封装 MultipeerConnectivity 实现设备间直传（WiFi-Only：NWPathMonitor 检测 Wi-Fi 可用性作前置门禁，无 Wi-Fi 时不发现/不广播，不再支持蓝牙），支持三种传输模式（TransferMode）：full 模式传输完整会话记录但不保留播放统计，fullWithStats 模式传输完整会话记录并保留播放统计，playOnly 模式仅传输播放历史（history.json），接收端按模式决定提示文案和落盘行为。AutoExitCountdownController（Sources/Core/ 根目录）：计划播完自动退出倒计时控制器（@MainActor，时钟/调度可注入，PlayView 持有并经由 PlanAutoExitGate 门控触发 exit(0)）
- 数据层（PhotoTTS/Sources/Models）：SessionRecord、APIResponse、VoiceSettings；PhotoTTS/Sources/Constants.swift、config_local.json

## 模块边界

- UI 不直接调 OCR/TTS API，通过 Coordinator
- Coordinator 依赖 NetworkService（协议）、SettingsManager、OCRService；密钥来自 SettingsManager
- SessionRecord 由 SessionRecordManager 读写；各历史/日志由各自 Manager 管理
- 跨界面状态集中 AppState，根视图与各 Tab 共享
- 跨 Tab 协调：SessionRecordListView 的记录制作/前台操作写 AppState.sessionIdToLoadIntoMake / makeTaskIdToReconnect -> selectedTab=1 -> MakeView onAppear+onChange 消费；新建拍照/选图在制作页右上角菜单直接发起
- Tab 重置：离开 tab0/2/3 时 resetId 自增重建；tab1 不参与

## 关键约束

- 全屏类型：启动页/全屏大图/全屏相机（via fullScreenKind）；PlayView 通过 fullScreenCover（不经 fullScreenKind）
- 播放器布局：设备始终竖屏，图片保持拍摄原始方向（aspectRatio .fit）。控制层（PlayerControlLayer）按横屏布局，通过 .rotationEffect(.degrees(90)) 旋转后覆盖在竖屏图片之上（适配手机左侧为底的横屏观看）。横屏 bottom-left 映射到用户横屏 bottom-left（播放+进度条），横屏 top-right 映射到用户横屏 top-right（退出+定时关闭）
- 底导四 Tab：首页/制作/管理/我的
- 播放计划：持久化分组快照 PlayPlanSnapshot（UserDefaults 单键）驱动首页排序/隐藏与计划页展示；完成判定收口在 PlayHistoryManager.recordPlay（主开关门控），仅"生成计划"按钮可重建快照；数据结构见 04-data-boundaries.md，跨文件模式见 05-key-patterns.md
- 数据边界：SessionRecord 为会话权威结构；UI 层不解析 API 原始格式

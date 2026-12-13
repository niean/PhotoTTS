import SwiftUI
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import os.log

// MARK: - 控制条类型

/// 控制条类型
private enum ControlBarType {
    case volume
    case brightness
}

/// 手势拖拽模式
private enum DragMode {
    case undecided
    case adjustControl
    case swipePage
}

struct PlaybackTimelineLocation: Equatable {
    let segmentIndex: Int
    let localTime: TimeInterval
}

struct PlaybackTimeline: Equatable {
    let segmentStartTimes: [TimeInterval]
    let totalDuration: TimeInterval

    init(segmentDurations: [TimeInterval]) {
        var starts: [TimeInterval] = []
        var cursor: TimeInterval = 0
        for duration in segmentDurations {
            starts.append(cursor)
            cursor += duration
        }
        self.segmentStartTimes = starts
        self.totalDuration = cursor
    }

    func locate(globalTime: TimeInterval, segmentDurations: [TimeInterval]) -> PlaybackTimelineLocation {
        guard !segmentDurations.isEmpty else {
            return PlaybackTimelineLocation(segmentIndex: 0, localTime: 0)
        }
        let clamped = max(0, min(globalTime, totalDuration))
        for (index, start) in segmentStartTimes.enumerated().reversed() {
            if clamped >= start {
                let local = min(clamped - start, segmentDurations[index])
                return PlaybackTimelineLocation(segmentIndex: index, localTime: local)
            }
        }
        return PlaybackTimelineLocation(segmentIndex: 0, localTime: clamped)
    }

    func globalTime(forSegmentIndex index: Int, localTime: TimeInterval) -> TimeInterval {
        guard index >= 0, index < segmentStartTimes.count else { return localTime }
        return segmentStartTimes[index] + localTime
    }
}

struct PlaybackSessionTracker {
    private(set) var currentToken = UUID()

    @discardableResult
    mutating func beginNewSession() -> UUID {
        let token = UUID()
        currentToken = token
        return token
    }

    mutating func invalidate() {
        currentToken = UUID()
    }

    func isCurrent(_ token: UUID) -> Bool {
        currentToken == token
    }
}

/// 播放计划自动退出门控：持有单次呈现内的完成去重、队列资格与末段成功标记。
/// 队列资格单向失效，本呈现内不会恢复；退出判定为纯函数，环境条件由调用方传入，便于单元测试。
struct PlanAutoExitGate {
    /// 已消费完成回调的播放器集合（按对象身份去重）
    private(set) var consumedFinishPlayerIds: Set<ObjectIdentifier> = []
    /// 队列资格：单向失效，本呈现内不会恢复
    private(set) var planQueueEligible: Bool
    /// 当前末段音频是否成功完成
    private(set) var lastAudioSegmentSucceeded = false

    init(isPlanQueue: Bool) {
        planQueueEligible = isPlanQueue
    }

    /// 单向撤销队列资格；后续播放继续或成功均不恢复
    mutating func revokeQueueEligibility() {
        planQueueEligible = false
    }

    /// 记录末段完成结果，不改变队列资格
    mutating func recordLastSegmentResult(success: Bool) {
        lastAudioSegmentSucceeded = success
    }

    /// 校验播放器身份与会话后标记该完成已消费；身份或会话不匹配、重复回调返回 false
    mutating func consumeFinish(player: ObjectIdentifier, isCurrentPlayer: Bool, isCurrentSession: Bool) -> Bool {
        guard isCurrentPlayer, isCurrentSession else { return false }
        guard !consumedFinishPlayerIds.contains(player) else { return false }
        consumedFinishPlayerIds.insert(player)
        return true
    }

    /// 清空已完成播放器的去重集合，切记录时调用。
    /// 旧播放器实例释放后内存地址可能被新记录的新播放器复用（同一 ObjectIdentifier 值），
    /// 跨记录不清空会导致新记录的合法完成回调被误判为重复而拒绝。
    mutating func resetConsumedPlayers() {
        consumedFinishPlayerIds = []
    }

    /// 自动退出判定：以下全部条件满足才允许进入倒计时
    static func shouldAutoExit(
        isPlanQueue: Bool,
        continuousPlayEnabled: Bool,
        planQueueEligible: Bool,
        lastAudioSegmentSucceeded: Bool,
        finishConsumed: Bool,
        isLastQueueIndex: Bool,
        currentRecordIsLast: Bool,
        settingEnabled: Bool,
        isClosing: Bool,
        isSceneActive: Bool,
        hasActiveMakeTask: Bool,
        isTransferActive: Bool
    ) -> Bool {
        isPlanQueue
            && continuousPlayEnabled
            && planQueueEligible
            && lastAudioSegmentSucceeded
            && finishConsumed
            && isLastQueueIndex
            && currentRecordIsLast
            && settingEnabled
            && !isClosing
            && isSceneActive
            && !hasActiveMakeTask
            && !isTransferActive
    }
}

private struct PendingHighlightsAudioStart {
    let recordId: String
    let sessionToken: UUID
    let segmentIndex: Int
    let localTime: TimeInterval
    let userWantsPlay: Bool
}

// MARK: - 播放器

/// 竖屏播放器：图片保持拍摄原始方向，全屏展示。
/// 操作控件（播控、进度条、控制栏）悬浮在图片之上。
/// 图片切换由音频进度自动驱动（播放中），或由用户拖动进度条手动控制（暂停时）。
struct PlayView: View {
    var recordId: String? = nil
    var preloadedRecord: SessionRecord? = nil
    var queueRecordIds: [String] = []  // 连播队列（含自身）
    let onDismiss: () -> Void
    /// 本次呈现是否来自播放计划队列（每次呈现固定来源与队列快照；默认 false 保持既有行为）
    var isPlanQueue: Bool = false
    /// 计划播完自动退出的退出动作（生产默认退出进程，测试可注入替身）
    var exitAction: () -> Void = { exit(0) }

    @State private var record: SessionRecord?
    // 连播状态
    @State private var currentQueueIndex: Int = 0
    @State private var isTransitioning: Bool = false
    @State private var nextRecordName: String = ""
    /// 仅当从制作页传入的 preloadedRecord 时为 true
    @State private var recordIsFromPreload = false
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var currentImageIndex = 0
    @State private var isPlaying = false
    @State private var playbackProgress: Double = 0.0
    @State private var playbackTimer: Timer?
    @State private var audioPlayer: AVAudioPlayer?
    @State private var audioPlayerDelegate: AudioPlayerDelegate?
    @State private var playbackSessionTracker = PlaybackSessionTracker()
    @State private var currentAudioSegmentIndex: Int = 0
    @State private var playbackTimeline: PlaybackTimeline?
    @State private var playbackAudioSegments: [TTSAudioSegment] = []
    @State private var textSegmentRanges: [(start: Int, end: Int)] = []
    /// 制作页传入的预加载图片（已废弃，改用 preloadedImageDataList 按需解码）
    @State private var preloadedImages: [UIImage]? = nil
    /// 制作页传入的 Base64 图片数据列表，用于按需解码
    @State private var preloadedImageDataList: [String]? = nil
    @State private var isOverlayVisible = false
    @State private var overlayAutoHideTimer: Timer?
    /// "同日连播"开关，默认开启（队列有下一条时自动连播）
    @State private var continuousPlayEnabled = true
    /// 护眼模式：开启时使用护眼绿背景，关闭时使用黑色背景
    @State private var eyeProtectionEnabled = false
    /// 撑满全屏：开启时图片 .fit 拉伸填满可用空间（现有行为），关闭时以原尺寸展示（不放大，仅缩小以适屏）
    @State private var fillScreenEnabled = true
    /// 翻页动画样式：从右到左（默认）或从上到下（相对横屏控制层）
    @State private var animationStyle: AnimationStyle = .rightToLeft
    /// 翻页方向：true=正向(index增大)，false=反向(index减小)，用于动态控制 transition 方向
    @State private var isForwardTransition: Bool = true
    /// 控制条类型
    @State private var controlBarType: ControlBarType?
    /// 控制条当前值（0.0~1.0）
    @State private var controlBarValue: CGFloat = 0.0
    /// 控制条自动隐藏定时器
    @State private var controlBarAutoHideTimer: Timer?
    /// 手势拖拽模式
    @State private var dragMode: DragMode = .undecided
    /// 当前调节的控制类型
    @State private var activeControlType: ControlBarType? = nil
    /// 手势开始时的控制值
    @State private var controlStartValue: CGFloat = 0
    /// 手势开始时的拖拽位移（消除初始跳变）
    @State private var controlStartTranslation: CGFloat = 0
    /// 系统音量滑块（隐藏，用于编程控制系统音量）
    @State private var systemVolumeSlider: UISlider? = nil
    /// 播放倍速
    @State private var playbackSpeed: Constants.PlaybackSpeed = .x1
    @State private var highlightsMedia: SessionRecordManager.EndPictQueueItem? = nil
    @State private var highlightsImage: UIImage? = nil
    @State private var highlightsPlayer: AVPlayer? = nil
    @State private var highlightsVideoReady = false
    @State private var highlightsVideoObserver: NSKeyValueObservation? = nil
    @State private var highlightsLoopObserver: NSObjectProtocol? = nil
    @State private var highlightsVideoReadyTimeoutTimer: Timer? = nil
    @State private var pendingHighlightsAudioStart: PendingHighlightsAudioStart? = nil
    @State private var isWaitingForHighlightsVideo = false
    @State private var isHighlightsMediaPreloading = false
    @State private var didFinishHighlightsMediaPreload = false
    /// 计划自动退出门控：完成去重、队列资格（单向失效）与末段成功标记
    @State private var planGate = PlanAutoExitGate(isPlanQueue: false)
    /// 播放器关闭中：所有关闭入口先置位，保证 onDismiss 回调只触发一次
    @State private var isClosing = false
    /// 计划播完倒计时是否进行中（倒计时遮罩 UI 由后续任务接入）
    @State private var showAutoExitCountdown = false
    /// 倒计时剩余秒数
    @State private var countdownRemaining = 0
    /// 倒计时控制器，首次使用时创建，使用生产时钟与调度
    @State private var autoExitController: AutoExitCountdownController?
    /// 场景活跃状态，用于进入倒计时与到期校验
    @Environment(\.scenePhase) private var scenePhase

    private func scaled(_ value: CGFloat) -> CGFloat {
        Constants.DeviceScale.adaptiveSize(iPhone: value)
    }
    private let overlayAutoHideInterval: TimeInterval = Constants.Playback.overlayAutoHideInterval
    private var playButtonSize: CGFloat { scaled(25) }
    private var controlButtonSize: CGFloat { scaled(40) }

    /// 进度条分割点比例（0.0~1.0），每页音频段的起始位置
    private var segmentRatios: [Double] {
        guard let record = record, !textSegmentRanges.isEmpty else { return [] }
        let total = record.ocrText.count
        guard total > 0 else { return [] }
        return textSegmentRanges.map { Double($0.start) / Double(total) }
    }

    private var currentAudioTime: TimeInterval {
        guard let timeline = playbackTimeline else { return audioPlayer?.currentTime ?? 0 }
        return timeline.globalTime(forSegmentIndex: currentAudioSegmentIndex, localTime: audioPlayer?.currentTime ?? 0)
    }
    private var totalAudioDuration: TimeInterval { playbackTimeline?.totalDuration ?? audioPlayer?.duration ?? 0 }

    /// 图片索引上限：有要点图片时为 totalImageCount（要点图片索引），否则为 totalImageCount - 1
    private var maxImageIndex: Int {
        guard let r = record else { return 0 }
        // 兼容存量记录：hasVirtualPage 或 storyHighlights 存在即为有要点图片
        let hasHighlightsPage = r.hasVirtualPage || r.storyHighlights != nil
        if hasHighlightsPage && r.id != Constants.DefaultSession.id {
            return r.totalImageCount
        }
        return max(0, r.totalImageCount - 1)
    }

    var body: some View {
        ZStack {
            Group {
                if isLoading {
                    CustomZStack {
                        Color(UIColor.systemBackground).ignoresSafeArea()
                        ProgressView("加载中...")
                    }
                } else if let record = record, record.totalImageCount > 0 {
                    playerView(record: record)
                } else if loadError != nil {
                    CustomZStack {
                        Color(UIColor.systemBackground).ignoresSafeArea()
                        VStack(spacing: 16) {
                            Text(loadError ?? "加载失败")
                                .foregroundColor(.secondary)
                            Button("关闭", action: { stopAndDismiss() })
                        }
                    }
                } else {
                    CustomZStack {
                        Color(UIColor.systemBackground).ignoresSafeArea()
                        Button("关闭", action: { stopAndDismiss() })
                    }
                }
            }
            // 倒计时遮罩显示期间：底层内容禁用命中并整体隐藏辅助功能元素（触摸与 VoiceOver 均被遮罩阻断）；隐藏时不改变原有表现
            .allowsHitTesting(!showAutoExitCountdown)
            .accessibilityHidden(showAutoExitCountdown)
            // 计划播完倒计时遮罩：旋转布局的同级视图，正常方向呈现
            if showAutoExitCountdown {
                autoExitCountdownOverlay
            }
        }
        .onAppear {
            // 每次呈现固定门控初始状态（来源快照），并复位关闭标志
            planGate = PlanAutoExitGate(isPlanQueue: isPlanQueue)
            isClosing = false
            loadPlaybackSpeed()  // 加载持久化的倍速设置
            if let pre = preloadedRecord {
                record = pre
                recordIsFromPreload = true
                // 使用 imageDataList 按需解码，避免 getImages() 全量解码
                preloadedImages = nil
                preloadedImageDataList = pre.imageDataList.isEmpty ? nil : pre.imageDataList
                textSegmentRanges = computeTextSegmentRanges(pre.ocrTextSegments)
                configurePlaybackSegments(for: pre)
                animationStyle = pre.animationStyle
                preloadHighlightsMediaIfNeeded(for: pre)
                isLoading = false
                if pre.getAudioData() != nil { startPlayback() }
            } else {
                recordIsFromPreload = false
                loadRecord()
            }
        }
        .onDisappear {
            // 撤销倒计时并走原清理；已发起关闭时不递归重复发起关闭
            autoExitController?.cancel()
            showAutoExitCountdown = false
            stopAudio()
            clearHighlightsMediaPreload()
            overlayAutoHideTimer?.invalidate()
            overlayAutoHideTimer = nil
            controlBarAutoHideTimer?.invalidate()
            controlBarAutoHideTimer = nil
            if !isClosing {
                isClosing = true
                onDismiss()
            }
        }
        // 禁用后台播放：锁屏/切APP时主动暂停
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            pauseIfPlaying()
            // 计划播完倒计时：失活立即取消并正常关闭；重新活跃不重建倒计时
            if showAutoExitCountdown {
                cancelAutoExitCountdown(reason: "应用失活")
            }
        }
        // 计划播完倒计时：场景失活时取消并正常关闭（与 willResignActive 互补）；重新活跃不重建倒计时
        .onChange(of: scenePhase) { _, phase in
            if phase != .active && showAutoExitCountdown {
                cancelAutoExitCountdown(reason: "应用失活")
            }
        }
        // 计划播完倒计时：传输邀请 alert 接管时取消（呈现条件与 TransferReceiverModifier 一致：pendingInvitation != nil 且 isActive）
        .onReceive(PeerTransferManager.shared.$pendingInvitation) { invitation in
            guard showAutoExitCountdown, invitation != nil else { return }
            cancelAutoExitCountdown(reason: "传输邀请接管")
        }
        // 计划播完倒计时：接收方完成/失败 alert 接管时取消（呈现条件与 TransferReceiverModifier 一致：completed/failed 且 !isSender）
        .onReceive(PeerTransferManager.shared.$transferState) { state in
            guard showAutoExitCountdown, !PeerTransferManager.shared.isSender else { return }
            switch state {
            case .completed:
                cancelAutoExitCountdown(reason: "接收完成提示接管")
            case .failed:
                cancelAutoExitCountdown(reason: "接收失败提示接管")
            default:
                break
            }
        }
        // E2E传输：接收方公共 UI + 暂停播放回调
        .transferReceiver(isActive: true, onInvitationReceived: { pauseIfPlaying() })
    }

    // MARK: - 播放器主视图

    @ViewBuilder
    private func playerView(record: SessionRecord) -> some View {
        GeometryReader { geometry in
            ZStack {
                // 底层：护眼底色 + 手势区域
                GeometryReader { gestureGeometry in
                    (eyeProtectionEnabled ? Constants.Playback.eyeProtectionBackgroundColor : Color.black)
                        .ignoresSafeArea(.all)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            guard audioPlayer != nil else { return }
                            togglePlayback()
                            if isOverlayVisible { startOverlayAutoHideTimer() }
                        }
                        .onTapGesture {
                            isOverlayVisible.toggle()
                            if isOverlayVisible { startOverlayAutoHideTimer() }
                        }
                        // 手势识别：音量亮度调节 + 翻页切换（合并为单一手势，按方向区分）
                        // 竖屏 width 方向 = 横屏上下滑 = 音量/亮度调节（连续比例）
                        // 竖屏 height 方向 = 横屏左右滑 = 翻页切换（仅暂停时）
                        .simultaneousGesture(
                            DragGesture(minimumDistance: Constants.Gesture.gestureMinDragDistance)
                                .onChanged { value in
                                    // 控制层可见时禁止底层拖拽，避免与进度条手势冲突
                                    guard !isOverlayVisible else { return }
                                    // 首次超过阈值时确定手势模式
                                    if dragMode == .undecided {
                                        let absW = abs(value.translation.width)
                                        let absH = abs(value.translation.height)
                                        // 判断主方向
                                        if absW >= absH {
                                            // 竖屏水平方向 = 横屏上下滑 = 音量/亮度
                                            // 特例：暂停时 topToBottom 翻页也使用此方向，翻页优先
                                            if !isPlaying && animationStyle == .topToBottom {
                                                dragMode = .swipePage
                                            } else {
                                                dragMode = .adjustControl
                                                let centerY = gestureGeometry.size.height / 2
                                                let isLeftSide = value.startLocation.y < centerY
                                                activeControlType = isLeftSide ? .brightness : .volume
                                                controlStartValue = isLeftSide
                                                    ? UIScreen.main.brightness
                                                    : CGFloat(AVAudioSession.sharedInstance().outputVolume)
                                                controlStartTranslation = value.translation.width
                                            }
                                        } else {
                                            // 竖屏垂直方向 = 横屏左右滑 = 翻页
                                            dragMode = .swipePage
                                        }
                                    }
                                    // 音量/亮度：连续比例调节（半屏拖拽 = 0~100%）
                                    if dragMode == .adjustControl, let control = activeControlType {
                                        let halfScreen = gestureGeometry.size.width * 0.5
                                        let dragDistance = value.translation.width - controlStartTranslation
                                        // width 正值 = 横屏上滑 = 增大
                                        let normalizedDelta = dragDistance / halfScreen
                                        let newValue = max(0, min(1, controlStartValue + normalizedDelta))
                                        switch control {
                                        case .brightness:
                                            UIScreen.main.brightness = newValue
                                            controlBarType = .brightness
                                            controlBarValue = newValue
                                        case .volume:
                                            setSystemVolume(Float(newValue))
                                            controlBarType = .volume
                                            controlBarValue = newValue
                                        }
                                        startControlBarAutoHideTimer()
                                    }
                                }
                                .onEnded { value in
                                    // 控制层可见时禁止底层拖拽，避免与进度条手势冲突
                                    guard !isOverlayVisible else {
                                        dragMode = .undecided
                                        activeControlType = nil
                                        return
                                    }
                                    let prevMode = dragMode
                                    dragMode = .undecided
                                    activeControlType = nil
                                    if prevMode == .adjustControl {
                                        startControlBarAutoHideTimer()
                                        return
                                    }
                                    // 翻页：仅暂停时生效
                                    guard !isPlaying, audioPlayer != nil else { return }
                                    let newIndex: Int
                                    switch animationStyle {
                                    case .rightToLeft:
                                        // 竖屏 height- = 用户横屏左滑 -> 下一张
                                        let t = value.translation.height
                                        if t < -Constants.Gesture.swipeMinDistance {
                                            newIndex = min(currentImageIndex + 1, maxImageIndex)
                                        } else if t > Constants.Gesture.swipeMinDistance {
                                            newIndex = max(0, currentImageIndex - 1)
                                        } else {
                                            return
                                        }
                                    case .topToBottom:
                                        // 竖屏 width+ = 用户横屏上滑 -> 上一张
                                        let t = value.translation.width
                                        if t > Constants.Gesture.swipeMinDistance {
                                            newIndex = max(0, currentImageIndex - 1)
                                        } else if t < -Constants.Gesture.swipeMinDistance {
                                            newIndex = min(currentImageIndex + 1, maxImageIndex)
                                        } else {
                                            return
                                        }
                                    }
                                    guard newIndex != currentImageIndex else { return }
                                    isForwardTransition = newIndex > currentImageIndex
                                    withAnimation(.easeInOut(duration: 0.3)) {
                                        currentImageIndex = newIndex
                                    }
                                    if newIndex < segmentRatios.count {
                                        seekToRatio(segmentRatios[newIndex])
                                    }
                                }
                        )
                }

                // 图片层（不响应手势，传递给底层）
                PlayerImageView(
                    sessionId: recordIsFromPreload ? nil : record.id,
                    preloadedImages: nil, // 已废弃，改用 imageDataList 按需解码
                    imageDataList: recordIsFromPreload ? preloadedImageDataList : nil,
                    index: currentImageIndex,
                    size: geometry.size,
                    fillScreen: fillScreenEnabled,
                    totalImageCount: record.totalImageCount,
                    hasVirtualPage: record.hasVirtualPage,
                    storyHighlights: record.storyHighlights,
                    isDefaultSession: record.id == Constants.DefaultSession.id,
                    highlightsMedia: highlightsMedia,
                    highlightsImage: highlightsImage,
                    highlightsPlayer: highlightsPlayer
                )
                .id("\(record.id)_\(currentImageIndex)")
                .transition(.asymmetric(
                    insertion: .move(edge: {
                        switch (animationStyle, isForwardTransition) {
                        case (.rightToLeft, true): return .bottom
                        case (.rightToLeft, false): return .top
                        case (.topToBottom, true): return .trailing
                        case (.topToBottom, false): return .leading
                        }
                    }()),
                    removal: .move(edge: {
                        switch (animationStyle, isForwardTransition) {
                        case (.rightToLeft, true): return .top
                        case (.rightToLeft, false): return .bottom
                        case (.topToBottom, true): return .leading
                        case (.topToBottom, false): return .trailing
                        }
                    }())
                ))
                .allowsHitTesting(false)

                // 控制层：横屏布局，旋转 +90° 覆盖在竖屏图片之上（适配手机左侧为底的横屏观看）
                if isOverlayVisible {
                    PlayerControlLayer(
                        isPlaying: isPlaying,
                        continuousPlayEnabled: continuousPlayEnabled,
                        showProgressBar: audioPlayer != nil,
                        isPlayEnabled: record.getAudioData() != nil,
                        playbackProgress: playbackProgress,
                        currentAudioTime: currentAudioTime,
                        totalAudioDuration: totalAudioDuration,
                        segmentRatios: segmentRatios,
                        isDraggable: true,
                        eyeProtectionEnabled: eyeProtectionEnabled,
                        fillScreenEnabled: fillScreenEnabled,
                        animationStyle: $animationStyle,
                        playbackSpeed: playbackSpeed,
                        onTogglePlayback: { togglePlayback() },
                        onToggleContinuousPlay: { continuousPlayEnabled.toggle() },
                        onToggleEyeProtection: { eyeProtectionEnabled.toggle() },
                        onToggleFillScreen: { fillScreenEnabled.toggle() },
                        onToggleAnimationStyle: {
                            animationStyle = animationStyle == .rightToLeft ? .topToBottom : .rightToLeft
                        },
                        onToggleSpeed: { togglePlaybackSpeed($0) },
                        onDismiss: { stopAndDismiss() },
                        onHideOverlay: { isOverlayVisible = false },
                        onSeek: { seekToRatio($0) },
                        onInteraction: { startOverlayAutoHideTimer() },
                        showNextButton: currentQueueIndex + 1 < queueRecordIds.count,
                        currentQueueIndex: currentQueueIndex,
                        totalQueueCount: queueRecordIds.count,
                        onNextRecord: {
                            // 停止当前播放，切换到下一条
                            audioPlayer?.stop()
                            playbackTimer?.invalidate()
                            playbackTimer = nil
                            isPlaying = false
                            // [Diag] 播放完成诊断：手动下一条路径
                            DebugLogManager.shared.directLog("手动下一条: recordId=\(record.id), 队列位置=\(currentQueueIndex + 1)/\(queueRecordIds.count)")
                            // 手动下一条：单向撤销本次呈现的队列资格
                            planGate.revokeQueueEligibility()
                            PlayHistoryManager.shared.recordPlay(sessionId: record.id, name: record.name, playedAt: Date())
                            advanceToNextRecord()
                        }
                    )
                    .frame(width: geometry.size.height, height: geometry.size.width)
                    .rotationEffect(.degrees(90))
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    // 手势隔离：整个控制层区域拦截触摸，防止穿透到底层触发翻页/单击
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        guard audioPlayer != nil else { return }
                        togglePlayback()
                        if isOverlayVisible { startOverlayAutoHideTimer() }
                    }
                    .onTapGesture {
                        isOverlayVisible.toggle()
                        if isOverlayVisible { startOverlayAutoHideTimer() }
                    }
                }

                // 控制条（横屏顶部，+90°旋转到横屏坐标系）
                if let barType = controlBarType {
                    volumeBrightnessControlBar(
                        type: barType,
                        value: controlBarValue,
                        landscapeWidth: geometry.size.height
                    )
                    .frame(width: geometry.size.height, height: geometry.size.width)
                    .rotationEffect(.degrees(90))
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // 连播过渡页面（横屏布局，旋转 +90° 适配横屏观看）
                if isTransitioning {
                    ZStack {
                        Color(.systemBackground).opacity(0.95)
                        VStack(spacing: 16) {
                            Text("\(currentQueueIndex + 2)/\(queueRecordIds.count)：\(nextRecordName)")
                                .font(Constants.Fonts.body)
                                .foregroundColor(.primary)
                            ProgressView()
                        }
                    }
                    .frame(width: geometry.size.height, height: geometry.size.width)
                    .rotationEffect(.degrees(90))
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .transition(.opacity)
                }
            }
        }
        .ignoresSafeArea(.all)
        .statusBarHidden(true)
        .animation(.easeInOut(duration: 0.3), value: currentImageIndex)
        .animation(.easeInOut(duration: 0.3), value: isTransitioning)
        .onAppear {
            if isOverlayVisible { startOverlayAutoHideTimer() }
            if !recordIsFromPreload {
                preloadAdjacentImages(sessionId: record.id, current: currentImageIndex, total: record.totalImageCount)
            }
        }
        .onChange(of: isOverlayVisible) { _, visible in
            if !visible { overlayAutoHideTimer?.invalidate(); overlayAutoHideTimer = nil }
            else { startOverlayAutoHideTimer() }
        }
        .onChange(of: currentImageIndex) { _, newIndex in
            if !recordIsFromPreload {
                preloadAdjacentImages(sessionId: record.id, current: newIndex, total: record.totalImageCount)
            }
        }
    }

    // MARK: - 数据加载

    private func loadRecord() {
        guard let id = recordId else { isLoading = false; return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let loaded = SessionRecordManager.shared.loadSession(id: id) else {
                DispatchQueue.main.async {
                    loadError = "无法加载会话"
                    isLoading = false
                }
                return
            }
            DispatchQueue.main.async {
                record = loaded
                textSegmentRanges = computeTextSegmentRanges(loaded.ocrTextSegments)
                configurePlaybackSegments(for: loaded)
                animationStyle = loaded.animationStyle
                preloadHighlightsMediaIfNeeded(for: loaded)
                isLoading = false
                if loaded.getAudioData() != nil {
                    startPlayback()
                }
            }
        }
    }

    private func computeTextSegmentRanges(_ segments: [String]) -> [(start: Int, end: Int)] {
        var ranges: [(start: Int, end: Int)] = []
        var pos = 0
        let separatorCount = Constants.ocrTextSeparator.count
        for (index, segment) in segments.enumerated() {
            let start = pos
            pos += segment.count
            if index < segments.count - 1 {
                pos += separatorCount
            }
            ranges.append((start, pos))
        }
        return ranges
    }

    // MARK: - 倍速管理

    /// 从 UserDefaults 读取持久化的倍速设置
    private func loadPlaybackSpeed() {
        if let savedRaw = UserDefaults.standard.string(forKey: Constants.UserDefaultsKeys.playbackSpeed),
           let speed = Constants.PlaybackSpeed(rawValue: savedRaw) {
            playbackSpeed = speed
        } else {
            playbackSpeed = .default
        }
    }

    /// 保存倍速设置到 UserDefaults
    private func savePlaybackSpeed(_ speed: Constants.PlaybackSpeed) {
        UserDefaults.standard.set(speed.rawValue, forKey: Constants.UserDefaultsKeys.playbackSpeed)
    }

    /// 切换播放倍速
    private func togglePlaybackSpeed(_ speed: Constants.PlaybackSpeed) {
        playbackSpeed = speed
        savePlaybackSpeed(speed)
        audioPlayer?.rate = speed.rate
    }

    // MARK: - 播放控制

    private func configurePlaybackSegments(for record: SessionRecord) {
        playbackAudioSegments = record.getAudioSegments()
        let durations = playbackAudioSegments.map(\.duration)
        playbackTimeline = durations.isEmpty ? nil : PlaybackTimeline(segmentDurations: durations)
        currentAudioSegmentIndex = 0
    }

    private func hasHighlightsPage(record: SessionRecord) -> Bool {
        (record.hasVirtualPage || record.storyHighlights != nil) && record.id != Constants.DefaultSession.id
    }

    private func preloadHighlightsMediaIfNeeded(for record: SessionRecord) {
        guard hasHighlightsPage(record: record), highlightsMedia == nil, !isHighlightsMediaPreloading else { return }
        let expectedRecordId = record.id
        let style = record.animationStyle
        isHighlightsMediaPreloading = true
        didFinishHighlightsMediaPreload = false
        DispatchQueue.global(qos: .userInitiated).async {
            let mediaItem = SessionRecordManager.shared.loadEndPictMedia(animationStyle: style)
            let image = mediaItem.flatMap { item -> UIImage? in
                guard item.kind == .image else { return nil }
                return SessionRecordManager.shared.loadEndPictMediaThumbnail(
                    item: item,
                    maxDimension: Constants.ImageDisplay.playbackFullScreenMaxDimension
                )
            }
            DispatchQueue.main.async {
                guard self.record?.id == expectedRecordId else { return }
                self.isHighlightsMediaPreloading = false
                self.didFinishHighlightsMediaPreload = true
                self.highlightsMedia = mediaItem
                self.highlightsImage = image
                guard let mediaItem, mediaItem.kind == .video, let url = mediaItem.url else {
                    self.resumePendingHighlightsAudioAfterNonVideoPreload()
                    return
                }
                self.prepareHighlightsVideo(url: url)
            }
        }
    }

    private func prepareHighlightsVideo(url: URL) {
        clearHighlightsVideoOnly()
        let playerItem = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: playerItem)
        player.isMuted = true
        highlightsPlayer = player
        highlightsVideoReady = playerItem.status == .readyToPlay

        highlightsLoopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak player] _ in
            player?.seek(to: .zero)
            player?.play()
        }

        highlightsVideoObserver = playerItem.observe(\.status, options: [.initial, .new]) { item, _ in
            DispatchQueue.main.async {
                switch item.status {
                case .readyToPlay:
                    self.highlightsVideoReady = true
                    self.highlightsVideoReadyTimeoutTimer?.invalidate()
                    self.highlightsVideoReadyTimeoutTimer = nil
                    self.resumePendingHighlightsAudioIfPossible()
                case .failed:
                    os.Logger.audioPlayer.warning("要点视频准备失败: \(item.error?.localizedDescription ?? "unknown")")
                    self.failHighlightsVideoPreload()
                case .unknown:
                    break
                @unknown default:
                    self.failHighlightsVideoPreload()
                }
            }
        }

        highlightsVideoReadyTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { _ in
            DispatchQueue.main.async {
                os.Logger.audioPlayer.warning("要点视频准备超时，继续播放TTS")
                self.failHighlightsVideoPreload()
            }
        }
    }

    private func failHighlightsVideoPreload() {
        let pending = pendingHighlightsAudioStart
        pendingHighlightsAudioStart = nil
        isWaitingForHighlightsVideo = false
        clearHighlightsVideoOnly()
        guard let pending,
              pending.userWantsPlay,
              record?.id == pending.recordId,
              playbackSessionTracker.isCurrent(pending.sessionToken) else { return }
        startAudioSegment(
            index: pending.segmentIndex,
            localTime: pending.localTime,
            autoPlay: true,
            existingSessionToken: pending.sessionToken,
            bypassHighlightsVideoWait: true
        )
    }

    private func clearHighlightsVideoOnly() {
        highlightsVideoReadyTimeoutTimer?.invalidate()
        highlightsVideoReadyTimeoutTimer = nil
        highlightsVideoObserver?.invalidate()
        highlightsVideoObserver = nil
        if let highlightsLoopObserver {
            NotificationCenter.default.removeObserver(highlightsLoopObserver)
            self.highlightsLoopObserver = nil
        }
        highlightsPlayer?.pause()
        highlightsPlayer = nil
        highlightsVideoReady = false
    }

    private func clearHighlightsMediaPreload() {
        pendingHighlightsAudioStart = nil
        isWaitingForHighlightsVideo = false
        highlightsMedia = nil
        highlightsImage = nil
        isHighlightsMediaPreloading = false
        didFinishHighlightsMediaPreload = false
        clearHighlightsVideoOnly()
    }

    private func isHighlightsAudioSegment(index: Int) -> Bool {
        guard let record, index >= 0, index < playbackAudioSegments.count else { return false }
        guard hasHighlightsPage(record: record) else { return false }
        let virtualPageIndex = record.totalImageCount
        let segment = playbackAudioSegments[index]
        return segment.imageStartIndex <= virtualPageIndex && virtualPageIndex <= segment.imageEndIndex
    }

    private func shouldWaitForHighlightsMedia(segmentIndex: Int) -> Bool {
        guard isHighlightsAudioSegment(index: segmentIndex) else { return false }
        if isHighlightsMediaPreloading || !didFinishHighlightsMediaPreload { return true }
        guard highlightsMedia?.kind == .video, highlightsPlayer != nil else { return false }
        return !highlightsVideoReady
    }

    private func resumePendingHighlightsAudioAfterNonVideoPreload() {
        guard let pending = pendingHighlightsAudioStart,
              pending.userWantsPlay,
              didFinishHighlightsMediaPreload,
              highlightsMedia?.kind != .video,
              record?.id == pending.recordId,
              playbackSessionTracker.isCurrent(pending.sessionToken) else { return }
        pendingHighlightsAudioStart = nil
        isWaitingForHighlightsVideo = false
        startAudioSegment(
            index: pending.segmentIndex,
            localTime: pending.localTime,
            autoPlay: true,
            existingSessionToken: pending.sessionToken,
            bypassHighlightsVideoWait: true
        )
    }

    private func resumePendingHighlightsAudioIfPossible() {
        guard let pending = pendingHighlightsAudioStart,
              pending.userWantsPlay,
              highlightsVideoReady,
              record?.id == pending.recordId,
              playbackSessionTracker.isCurrent(pending.sessionToken) else { return }
        pendingHighlightsAudioStart = nil
        isWaitingForHighlightsVideo = false
        startAudioSegment(
            index: pending.segmentIndex,
            localTime: pending.localTime,
            autoPlay: true,
            existingSessionToken: pending.sessionToken,
            bypassHighlightsVideoWait: true
        )
    }

    private func syncHighlightsVideo(to localTime: TimeInterval, shouldPlay: Bool) {
        guard let player = highlightsPlayer else { return }
        if isHighlightsAudioSegment(index: currentAudioSegmentIndex) {
            let duration = player.currentItem?.duration.seconds ?? 0
            let target = duration.isFinite && duration > 0 ? localTime.truncatingRemainder(dividingBy: duration) : 0
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            if shouldPlay {
                player.play()
            } else {
                player.pause()
            }
        } else {
            player.pause()
        }
    }

    private func startPlayback() {
        if playbackAudioSegments.isEmpty, let record {
            configurePlaybackSegments(for: record)
        }
        playbackProgress = 0
        startAudioSegment(index: 0, localTime: 0, autoPlay: true)
    }

    private func startPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            guard let player = audioPlayer else { return }
            let progress: Double
            if let timeline = playbackTimeline, timeline.totalDuration > 0 {
                let globalTime = timeline.globalTime(forSegmentIndex: currentAudioSegmentIndex, localTime: player.currentTime)
                progress = globalTime / timeline.totalDuration
            } else {
                guard player.duration > 0 else { return }
                progress = player.currentTime / player.duration
            }
            playbackProgress = progress
            updateCurrentImageIndex(progress)
        }
    }

    private func switchToAudioSegment(index: Int, localTime: TimeInterval, autoPlay: Bool) {
        startAudioSegment(index: index, localTime: localTime, autoPlay: autoPlay)
    }

    private func startAudioSegment(
        index: Int,
        localTime: TimeInterval,
        autoPlay: Bool,
        existingSessionToken: UUID? = nil,
        bypassHighlightsVideoWait: Bool = false
    ) {
        guard index >= 0, index < playbackAudioSegments.count,
              let audioData = playbackAudioSegments[index].audioData else { return }
        guard bypassHighlightsVideoWait || !shouldWaitForHighlightsMedia(segmentIndex: index) || !autoPlay else {
            let sessionToken = playbackSessionTracker.beginNewSession()
            stopCurrentAudioPlayer()
            pendingHighlightsAudioStart = record.map {
                PendingHighlightsAudioStart(recordId: $0.id, sessionToken: sessionToken, segmentIndex: index, localTime: localTime, userWantsPlay: true)
            }
            isWaitingForHighlightsVideo = true
            isPlaying = false
            playbackTimer?.invalidate()
            playbackTimer = nil
            highlightsPlayer?.pause()
            UIApplication.shared.isIdleTimerDisabled = true
            return
        }
        configureAudioSession()
        do {
            let player = try AVAudioPlayer(data: audioData)
            let sessionToken = existingSessionToken ?? playbackSessionTracker.beginNewSession()
            let delegate = AudioPlayerDelegate(
                onPlaybackFinishedWithResult: { player, success in
                    DispatchQueue.main.async {
                        handleSegmentPlaybackFinished(for: sessionToken, from: player, successfully: success)
                    }
                },
                onDecodeError: { player in
                    DispatchQueue.main.async {
                        handleSegmentDecodeError(from: player, for: sessionToken)
                    }
                }
            )
            player.delegate = delegate
            player.enableRate = true
            guard player.prepareToPlay() else { return }
            player.rate = playbackSpeed.rate
            player.currentTime = min(max(0, localTime), player.duration)
            stopCurrentAudioPlayer()
            audioPlayer = player
            // 新播放器实例上任时清空完成去重集合（按播放器生命周期去重）：
            // 旧播放器释放后地址可能被复用（要点媒体等待续播等场景不换记录），
            // 真正的重复回调只会来自同一存活播放器，陈旧回调已由会话令牌校验拦截
            planGate.resetConsumedPlayers()
            audioPlayerDelegate = delegate
            currentAudioSegmentIndex = index
            syncHighlightsVideo(to: player.currentTime, shouldPlay: autoPlay && isHighlightsAudioSegment(index: index))
            if autoPlay {
                let didStart = player.play()
                isPlaying = didStart
                UIApplication.shared.isIdleTimerDisabled = true
                if didStart {
                    startPlaybackTimer()
                    syncHighlightsVideo(to: player.currentTime, shouldPlay: isHighlightsAudioSegment(index: index))
                } else {
                    playbackTimer?.invalidate()
                    playbackTimer = nil
                }
            } else {
                isPlaying = false
                UIApplication.shared.isIdleTimerDisabled = true
                playbackTimer?.invalidate()
                playbackTimer = nil
                syncHighlightsVideo(to: player.currentTime, shouldPlay: false)
            }
        } catch {
            os.Logger.audioPlayer.error("PlayView 切换分段播放器失败: \(error.localizedDescription)")
        }
    }

    private func handleSegmentPlaybackFinished(for sessionToken: UUID, from player: AVAudioPlayer, successfully success: Bool) {
        // 双重校验（播放器对象身份 + 会话令牌）后同步标记完成已消费；
        // 身份或会话不匹配、重复或陈旧回调（含停止/切换过程已派发的回调）直接拒绝
        guard planGate.consumeFinish(
            player: ObjectIdentifier(player),
            isCurrentPlayer: player === audioPlayer,
            isCurrentSession: playbackSessionTracker.isCurrent(sessionToken)
        ) else { return }
        // 音频失败后继续播放：单向撤销队列资格，后续成功不恢复
        if !success {
            planGate.revokeQueueEligibility()
        }
        if currentAudioSegmentIndex + 1 < playbackAudioSegments.count {
            switchToAudioSegment(index: currentAudioSegmentIndex + 1, localTime: 0, autoPlay: true)
            if let timeline = playbackTimeline, timeline.totalDuration > 0 {
                let globalTime = timeline.globalTime(forSegmentIndex: currentAudioSegmentIndex, localTime: 0)
                playbackProgress = globalTime / timeline.totalDuration
                updateCurrentImageIndex(playbackProgress)
            }
            return
        }
        // 末段：以本次回调的成功值作为完成判定依据
        planGate.recordLastSegmentResult(success: success)
        // finishConsumed 恒为 true：消费已由上方 consumeFinish 守卫保证（调用方契约）
        onPlaybackFinished(finishConsumed: true)
    }

    /// 解码失败通知：仅撤销队列资格；不消费后续真实结束事件，不新增历史
    private func handleSegmentDecodeError(from player: AVAudioPlayer, for sessionToken: UUID) {
        guard player === audioPlayer, playbackSessionTracker.isCurrent(sessionToken) else { return }
        planGate.revokeQueueEligibility()
    }

    private func updateCurrentImageIndex(_ progress: Double) {
        guard let record = record, !textSegmentRanges.isEmpty else { return }
        let totalChars = record.ocrText.count
        guard totalChars > 0 else { return }
        let pos = Int(Double(totalChars) * progress)
        for (index, range) in textSegmentRanges.enumerated() {
            if pos >= range.start && pos < range.end {
                if index != currentImageIndex && index <= maxImageIndex {
                    isForwardTransition = index > currentImageIndex
                    withAnimation(.easeInOut(duration: 0.3)) {
                        currentImageIndex = index
                    }
                }
                return
            }
        }
        if progress >= 1.0, !textSegmentRanges.isEmpty {
            currentImageIndex = min(textSegmentRanges.count - 1, maxImageIndex)
        }
    }

    private func togglePlayback() {
        guard audioPlayer != nil || pendingHighlightsAudioStart != nil else { return }
        if audioPlayer?.isPlaying == true || isWaitingForHighlightsVideo {
            pauseIfPlaying()
        } else {
            resumeIfPaused()
        }
    }

    private func resumeIfPaused() {
        if pendingHighlightsAudioStart != nil {
            isWaitingForHighlightsVideo = true
            resumePendingHighlightsAudioIfPossible()
            resumePendingHighlightsAudioAfterNonVideoPreload()
            return
        }
        guard let player = audioPlayer, !player.isPlaying else { return }
        if shouldWaitForHighlightsMedia(segmentIndex: currentAudioSegmentIndex) {
            startAudioSegment(index: currentAudioSegmentIndex, localTime: player.currentTime, autoPlay: true)
            return
        }
        player.play()
        isPlaying = true
        startPlaybackTimer()
        syncHighlightsVideo(to: player.currentTime, shouldPlay: isHighlightsAudioSegment(index: currentAudioSegmentIndex))
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func pauseIfPlaying() {
        pendingHighlightsAudioStart = nil
        isWaitingForHighlightsVideo = false
        highlightsPlayer?.pause()
        guard let player = audioPlayer, player.isPlaying else { return }
        player.pause()
        isPlaying = false
        playbackTimer?.invalidate()
        playbackTimer = nil
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func onPlaybackFinished(finishConsumed: Bool) {
        isPlaying = false
        playbackProgress = 1.0
        playbackTimer?.invalidate()
        playbackTimer = nil
        // [Diag] 播放完成诊断：定位计划内播完后状态未更新问题
        DebugLogManager.shared.directLog("播放完成回调: recordId=\(record?.id ?? "nil"), 队列位置=\(currentQueueIndex + 1)/\(queueRecordIds.count)")
        if let r = record {
            PlayHistoryManager.shared.recordPlay(sessionId: r.id, name: r.name, playedAt: Date())
        }
        if !continuousPlayEnabled {
            // 关闭"同日连播"：当前记录播完即退出，不继续连播
            stopAndDismiss()
        } else if currentQueueIndex + 1 < queueRecordIds.count {
            // 开启"同日连播"且队列有下一条：自动连播
            advanceToNextRecord()
        } else if shouldStartAutoExitCountdown(finishConsumed: finishConsumed) {
            // 开启"同日连播"且计划队列已播完：进入自动退出倒计时
            startAutoExitCountdown()
        } else {
            // 开启"同日连播"但队列已播完（非计划来源或退出条件不满足）：自动退出播放器
            stopAndDismiss()
        }
    }

    // MARK: - 计划播完自动退出

    /// 是否允许进入自动退出倒计时（仅开启同日连播且计划队列队尾自然结束时评估）
    private func shouldStartAutoExitCountdown(finishConsumed: Bool) -> Bool {
        guard PlanAutoExitGate.shouldAutoExit(
            isPlanQueue: isPlanQueue,
            continuousPlayEnabled: continuousPlayEnabled,
            planQueueEligible: planGate.planQueueEligible,
            lastAudioSegmentSucceeded: planGate.lastAudioSegmentSucceeded,
            finishConsumed: finishConsumed,
            isLastQueueIndex: currentQueueIndex + 1 == queueRecordIds.count,
            currentRecordIsLast: record?.id == queueRecordIds.last,
            settingEnabled: SettingsManager.playPlanAutoExitEnabled(),
            isClosing: isClosing,
            isSceneActive: scenePhase == .active,
            hasActiveMakeTask: BackgroundMakeManager.shared.hasAnyActiveTask,
            isTransferActive: hasActiveTransfer()
        ) else { return false }
        // 已有传输模态接管（邀请确认或接收方提示正在呈现）时不进入倒计时
        return !hasTransferAlertTakeover()
    }

    /// 传输状态是否处于活跃接发过程
    private func hasActiveTransfer() -> Bool {
        switch PeerTransferManager.shared.transferState {
        case .connecting, .preparing, .transferring, .importing:
            return true
        default:
            return false
        }
    }

    /// 是否已有传输模态接管（邀请确认或接收方完成/失败提示正在呈现）
    /// 呈现条件与 TransferReceiverModifier 一致（PlayView 挂载时 isActive 固定为 true）
    private func hasTransferAlertTakeover() -> Bool {
        // 邀请确认 alert：pendingInvitation != nil 且 isActive（邀请仅接收方产生，无需 isSender 判断）
        if PeerTransferManager.shared.pendingInvitation != nil {
            return true
        }
        // 接收方完成/失败 alert：transferState 为 completed/failed 且非发送方
        if !PeerTransferManager.shared.isSender {
            switch PeerTransferManager.shared.transferState {
            case .completed, .failed:
                return true
            default:
                break
            }
        }
        return false
    }

    /// 启动计划播完自动退出倒计时
    private func startAutoExitCountdown() {
        // 保留播放器外壳，停止音频与要点媒体：旧会话、待续播与要点媒体回调一并失效
        stopAudio()
        clearHighlightsMediaPreload()
        // 撤销两个控制层自动隐藏定时器
        overlayAutoHideTimer?.invalidate()
        overlayAutoHideTimer = nil
        controlBarAutoHideTimer?.invalidate()
        controlBarAutoHideTimer = nil
        // 清除过渡状态：已排队的主队列结果与延迟切换因过渡标识不满足而被拒绝
        isTransitioning = false

        showAutoExitCountdown = true
        // 冗余赋值为有意防御：controller.start() 的契约已含初始 tick 回报，此处同步初始化仅兜底
        countdownRemaining = Constants.PlayPlanAutoExit.countdownSeconds

        let controller = autoExitController ?? AutoExitCountdownController()
        autoExitController = controller
        let started = controller.start(
            seconds: Constants.PlayPlanAutoExit.countdownSeconds,
            onTick: { countdownRemaining = $0 },
            onExpire: { performAutoExit() }
        )
        guard started else {
            // 重复启动被拒绝：走正常关闭
            stopAndDismiss()
            return
        }
        DebugLogManager.shared.directLog("计划播完倒计时开始: recordId=\(record?.id ?? "nil"), 剩余=\(countdownRemaining)秒")
    }

    /// 取消倒计时并正常关闭播放器
    private func cancelAutoExitCountdown(reason: String) {
        if autoExitController?.cancel() == true {
            DebugLogManager.shared.directLog("计划播完倒计时取消: reason=\(reason)")
        }
        showAutoExitCountdown = false
        stopAndDismiss()
    }

    /// 倒计时到期：同步校验通过后执行退出动作，不依赖异步操作或 onDisappear
    private func performAutoExit() {
        // 到期同步校验，任一失效走取消关闭路径
        let failureReason: String?
        if isClosing {
            failureReason = "播放器已关闭"
        } else if scenePhase != .active || UIApplication.shared.applicationState != .active {
            failureReason = "应用不在前台"
        } else if BackgroundMakeManager.shared.hasAnyActiveTask {
            failureReason = "存在活动制作任务"
        } else if hasActiveTransfer() {
            failureReason = "传输进行中"
        } else if hasTransferAlertTakeover() {
            failureReason = "传输提示接管"
        } else {
            failureReason = nil
        }
        if let reason = failureReason {
            cancelAutoExitCountdown(reason: reason)
            return
        }

        os.Logger.audioPlayer.info("计划播完自动退出: 进程即将退出")
        DebugLogManager.shared.directLog("计划播完自动退出: 进程即将退出")
        // 同步资源清理（音频已在倒计时开始时停止，此处幂等兜底）
        stopAudio()
        clearHighlightsMediaPreload()
        playbackTimer?.invalidate()
        playbackTimer = nil
        overlayAutoHideTimer?.invalidate()
        overlayAutoHideTimer = nil
        controlBarAutoHideTimer?.invalidate()
        controlBarAutoHideTimer = nil
        isClosing = true
        exitAction()
    }

    // MARK: - 计划播完倒计时遮罩

    /// 倒计时遮罩：正常方向呈现（旋转布局的同级视图）。全屏遮罩层吸收触摸，居中卡片仅保留取消按钮可交互。
    private var autoExitCountdownOverlay: some View {
        ZStack {
            // 全屏遮罩：吸收底层所有触摸，防止穿透到播放控件/手势/进度条
            Color.black.opacity(0.4)
                .ignoresSafeArea()
                .contentShape(Rectangle())
            VStack(spacing: scaled(16)) {
                Text("播放计划已完成，\(countdownRemaining) 秒后自动退出")
                    .font(Constants.Fonts.body.monospacedDigit())
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.center)
                Button("取消") {
                    cancelAutoExitCountdown(reason: "用户取消")
                }
                .font(Constants.Fonts.navAction)
                .foregroundColor(.blue)
            }
            .padding(scaled(20))
            .background(
                RoundedRectangle(cornerRadius: scaled(12))
                    .fill(Color(.secondarySystemGroupedBackground))
            )
            .padding(.horizontal, scaled(32))
        }
        .transition(.opacity)
    }

    // MARK: - 连播切换

    /// 切换到队列中的下一条记录
    private func advanceToNextRecord() {
        let nextIndex = currentQueueIndex + 1
        guard nextIndex < queueRecordIds.count else {
            stopAndDismiss()
            return
        }

        let nextId = queueRecordIds[nextIndex]

        // 获取下一条记录名称用于过渡页面
        let allMetadata = SessionRecordManager.shared.getAllSessionMetadata(caller: "PlayView.连播过渡")
        nextRecordName = allMetadata.first(where: { $0.id == nextId })?.name ?? ""

        isTransitioning = true
        stopAudio()
        clearHighlightsMediaPreload()

        // 预加载下一条记录
        let transitionStart = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            let nextRecord = SessionRecordManager.shared.loadSession(id: nextId)

            DispatchQueue.main.async {
                guard isTransitioning, !isClosing else { return }

                guard let nextRecord = nextRecord else {
                    // 加载失败，跳过尝试下一条
                    os.Logger.audioPlayer.warning("连播: 跳过加载失败的记录 id=\(nextId)")
                    // 加载失败跳过：单向撤销本次呈现的队列资格
                    planGate.revokeQueueEligibility()
                    currentQueueIndex = nextIndex
                    isTransitioning = false
                    advanceToNextRecord()
                    return
                }

                // 确保过渡页面至少显示 5 秒
                let elapsed = Date().timeIntervalSince(transitionStart)
                let remainingDelay = max(0, Constants.Playback.transitionMinDisplayDuration - elapsed)

                DispatchQueue.main.asyncAfter(deadline: .now() + remainingDelay) {
                    guard isTransitioning, !isClosing else { return }

                    // 切换到新记录
                    currentQueueIndex = nextIndex
                    record = nextRecord
                    // 新记录开始播放前清空完成去重集合（另一处清空点在 startAudioSegment 的新播放器上任处），避免旧播放器释放后地址复用误拒新记录回调
                    planGate.resetConsumedPlayers()
                    recordIsFromPreload = false
                    preloadedImages = nil
                    preloadedImageDataList = nil
                    textSegmentRanges = computeTextSegmentRanges(nextRecord.ocrTextSegments)
                    configurePlaybackSegments(for: nextRecord)
                    animationStyle = nextRecord.animationStyle
                    preloadHighlightsMediaIfNeeded(for: nextRecord)
                    currentImageIndex = 0
                    playbackProgress = 0.0
                    isTransitioning = false

                    if nextRecord.getAudioData() != nil {
                        startPlayback()
                    }
                }
            }
        }
    }

    private func stopAudio() {
        playbackSessionTracker.invalidate()
        pendingHighlightsAudioStart = nil
        isWaitingForHighlightsVideo = false
        playbackTimer?.invalidate()
        playbackTimer = nil
        highlightsPlayer?.pause()
        stopCurrentAudioPlayer()
        isPlaying = false
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func stopCurrentAudioPlayer() {
        audioPlayer?.delegate = nil
        audioPlayer?.stop()
        audioPlayer = nil
        audioPlayerDelegate = nil
    }

    private func stopAndDismiss() {
        // 所有关闭入口先置关闭中，确保首页互斥释放回调只处理一次
        guard !isClosing else { return }
        isClosing = true
        isTransitioning = false
        stopAudio()
        clearHighlightsMediaPreload()
        // 撤销倒计时（普通关闭路径不递归发起关闭）
        autoExitController?.cancel()
        showAutoExitCountdown = false
        onDismiss()
    }

    // MARK: - 进度条跳转

    /// 跳转到指定进度比例，更新音频位置和图片
    private func seekToRatio(_ ratio: Double) {
        let clampedRatio = max(0, min(1, ratio))
        playbackProgress = clampedRatio
        if let timeline = playbackTimeline, !playbackAudioSegments.isEmpty {
            let targetTime = clampedRatio * timeline.totalDuration
            let durations = playbackAudioSegments.map(\.duration)
            let location = timeline.locate(globalTime: targetTime, segmentDurations: durations)
            let shouldAutoPlay = isPlaying
            switchToAudioSegment(index: location.segmentIndex, localTime: location.localTime, autoPlay: shouldAutoPlay)
            if !isHighlightsAudioSegment(index: location.segmentIndex) {
                pendingHighlightsAudioStart = nil
                isWaitingForHighlightsVideo = false
                highlightsPlayer?.pause()
            } else if !shouldAutoPlay {
                syncHighlightsVideo(to: location.localTime, shouldPlay: false)
            }
        } else if let player = audioPlayer, player.duration > 0 {
            player.currentTime = clampedRatio * player.duration
        }
        updateCurrentImageIndex(clampedRatio)
    }

    // MARK: - 音频会话

    private func configureAudioSession() {
        // 使用 .playback：忽略静音开关，扬声器始终可出声；后台暂停由 willResignActiveNotification 控制
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    // MARK: - 控制层自动隐藏

    private func startOverlayAutoHideTimer() {
        overlayAutoHideTimer?.invalidate()
        overlayAutoHideTimer = Timer.scheduledTimer(withTimeInterval: overlayAutoHideInterval, repeats: false) { _ in
            DispatchQueue.main.async {
                isOverlayVisible = false
            }
        }
    }

    // MARK: - 控制条自动隐藏

    private func startControlBarAutoHideTimer() {
        controlBarAutoHideTimer?.invalidate()
        controlBarAutoHideTimer = Timer.scheduledTimer(withTimeInterval: Constants.Playback.controlBarAutoHideInterval, repeats: false) { _ in
            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.3)) {
                    controlBarType = nil
                }
            }
        }
    }

    // MARK: - 系统音量控制

    /// 通过隐藏的 MPVolumeView 设置系统音量并抑制系统 HUD
    /// MPVolumeView 必须在视图层级中且 isHidden=false 才能抑制系统音量提示
    private func setSystemVolume(_ value: Float) {
        if systemVolumeSlider == nil {
            let volumeView = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
            volumeView.alpha = 0.001 // 不使用 isHidden，确保能抑制系统 HUD
            // 添加到 window 使其生效并抑制系统音量 HUD
            if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
               let window = windowScene.windows.first {
                window.addSubview(volumeView)
            }
            // 提取内部 UISlider
            for subview in volumeView.subviews {
                if let slider = subview as? UISlider {
                    systemVolumeSlider = slider
                    break
                }
            }
        }
        systemVolumeSlider?.value = max(0, min(1, value))
    }

    // MARK: - 图片预加载

    private func preloadAdjacentImages(sessionId: String, current: Int, total: Int) {
        let maxDim = Constants.ImageDisplay.playbackFullScreenMaxDimension
        if current + 1 < total {
            SessionRecordManager.shared.preloadImage(sessionId: sessionId, index: current + 1, maxDimension: maxDim)
        }
        if current - 1 >= 0 {
            SessionRecordManager.shared.preloadImage(sessionId: sessionId, index: current - 1, maxDimension: maxDim)
        }
    }

    // MARK: - 音量亮度控制条

    /// 音量亮度控制条组件（横屏坐标系布局，旋转由调用方处理）
    @ViewBuilder
    private func volumeBrightnessControlBar(type: ControlBarType, value: CGFloat, landscapeWidth: CGFloat) -> some View {
        let icon: String = switch type {
        case .volume:
            value > 0.5 ? "speaker.wave.2.fill" : (value > 0 ? "speaker.wave.1.fill" : "speaker.slash.fill")
        case .brightness:
            "sun.max.fill"
        }

        let barHeight: CGFloat = scaled(4)
        let barMaxWidth: CGFloat = landscapeWidth * 0.325
        let currentBarWidth: CGFloat = max(0, barMaxWidth * value)

        // 横屏坐标系：顶部居中控制条
        VStack {
            HStack(spacing: scaled(10)) {
                Image(systemName: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: scaled(16), height: scaled(16))
                    .foregroundColor(.white)

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: barHeight / 2)
                        .fill(Color.white.opacity(0.3))
                        .frame(width: barMaxWidth, height: barHeight)
                    RoundedRectangle(cornerRadius: barHeight / 2)
                        .fill(Color.white)
                        .frame(width: currentBarWidth, height: barHeight)
                }
            }
            .padding(.horizontal, scaled(40))
            .padding(.top, scaled(12))

            Spacer()
        }
    }
}

// MARK: - 播放器控制层（横屏布局，旋转 +90° 覆盖在竖屏图片之上）

/// 横屏播放器控制层：内部按横屏布局（宽>高），由 PlayView 旋转 +90° 后叠加在竖屏图片之上。
/// 旋转映射（+90° CW，适配手机左侧为底的横屏观看）：横屏 bottom-left -> 竖屏 top-left -> 用户横屏 bottom-left，
/// 横屏 top-right -> 竖屏 bottom-right -> 用户横屏 top-right。HStack 内左→右顺序在用户横屏视角下保持不变。
private struct PlayerControlLayer: View {
    let isPlaying: Bool
    let continuousPlayEnabled: Bool
    let showProgressBar: Bool
    let isPlayEnabled: Bool
    let playbackProgress: Double
    let currentAudioTime: TimeInterval
    let totalAudioDuration: TimeInterval
    let segmentRatios: [Double]
    let isDraggable: Bool
    let eyeProtectionEnabled: Bool
    let fillScreenEnabled: Bool
    @Binding var animationStyle: AnimationStyle
    let playbackSpeed: Constants.PlaybackSpeed
    let onTogglePlayback: () -> Void
    let onToggleContinuousPlay: () -> Void
    let onToggleEyeProtection: () -> Void
    let onToggleFillScreen: () -> Void
    let onToggleAnimationStyle: () -> Void
    let onToggleSpeed: (Constants.PlaybackSpeed) -> Void
    let onDismiss: () -> Void
    let onHideOverlay: () -> Void
    let onSeek: (Double) -> Void
    let onInteraction: () -> Void
    var showNextButton: Bool = false
    var currentQueueIndex: Int = 0
    var totalQueueCount: Int = 1
    var onNextRecord: () -> Void = {}

    @State private var isSettingsPanelVisible = false
    private var playButtonSize: CGFloat { scaled(25) }
    private var controlButtonSize: CGFloat { scaled(40) }

    /// 设备自适应缩放快捷方法（iPhone 返回原值，iPad 按比例放大）
    private func scaled(_ value: CGFloat) -> CGFloat {
        Constants.DeviceScale.adaptiveSize(iPhone: value)
    }

    var body: some View {
        ZStack {
            // 横屏 bottom-left（旋转后 -> 用户横屏 bottom-left）：时间 + 进度条 + 操作按钮 + 设置按钮
            VStack(alignment: .leading, spacing: 10) {
                // 时间显示
                if showProgressBar {
                    HStack(spacing: 4) {
                        Text(formatTime(currentAudioTime))
                            .foregroundColor(Constants.Playback.progressBarFillColor)
                        Text("/")
                            .foregroundColor(.white.opacity(0.6))
                        Text(formatTime(totalAudioDuration))
                            .foregroundColor(.white.opacity(0.6))
                    }
                    .font(Constants.Fonts.playTimerText)
                }

                // 进度条
                if showProgressBar {
                    PlayerProgressBar(
                        progress: playbackProgress,
                        segmentRatios: segmentRatios,
                        isDraggable: isDraggable,
                        onSeek: { ratio in
                            onSeek(ratio)
                            onInteraction()
                        }
                    )
                }

                // 操作按钮（含设置按钮）
                HStack(spacing: Constants.PlayerControl.buttonSpacing) {
                    Button(action: {
                        onInteraction()
                        onTogglePlayback()
                    }) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(Constants.Fonts.playMainIcon)
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
                    }
                    .disabled(!isPlayEnabled)

                    // 下一个按钮（连播队列中有下一条时显示）
                    if showNextButton {
                        Button(action: {
                            onInteraction()
                            onNextRecord()
                        }) {
                            Image(systemName: "forward.end.fill")
                                .font(Constants.Fonts.playMainIcon)
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
                        }

                        // 连播进度
                        Text(" (\(currentQueueIndex + 1)/\(totalQueueCount))")
                            .font(Constants.Fonts.playQueueProgress)
                            .foregroundColor(.white.opacity(0.5))
                            .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
                    }

                    Spacer()

                    // 设置按钮（与播放按钮同一水平线）
                    Button(action: {
                        isSettingsPanelVisible.toggle()
                        onInteraction()
                    }) {
                        Image(systemName: "gearshape.fill")
                            .font(Constants.Fonts.playSetIcon)
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
                    }

                    // 关闭按钮（与设置按钮同一水平线）
                    Button(action: {
                        onDismiss()
                    }) {
                        Image(systemName: "xmark.circle")
                            .font(Constants.Fonts.playMoreIcon)
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
                            //.frame(width: scaled(36), height: scaled(36))
                    }
                }
            }
            .padding(.bottom, 30)
            .padding(.leading, 60)
            .padding(.trailing, 60)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

            // 右侧：播放设置面板（从右边缘弹出，top/right 贴紧屏幕边缘）
            if isSettingsPanelVisible {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        // 标题行
                        HStack {
                            Text("播放设置")
                                .font(Constants.Fonts.playSettingsTitle)
                                .foregroundColor(.white)
                            Spacer()
                            Button(action: { isSettingsPanelVisible = false; onInteraction() }) {
                                Image(systemName: "xmark")
                                    .font(Constants.Fonts.playCloseIcon)
                                    .foregroundColor(.white.opacity(0.6))
                                    .frame(width: scaled(24), height: scaled(24))
                                    .background(Circle().fill(Color.white.opacity(0.15)))
                            }
                        }
                        .padding(.horizontal, scaled(14))
                        .padding(.top, scaled(12))
                        .padding(.bottom, scaled(10))

                        // 分割线
                        Rectangle()
                            .fill(Color.white.opacity(0.15))
                            .frame(height: 0.5)
                            .padding(.horizontal, scaled(14))

                        // 图标按钮区
                        HStack(spacing: scaled(16)) {
                            settingsIconButton(
                                icon: eyeProtectionEnabled ? "eye.fill" : "eye",
                                label: "护眼模式",
                                isActive: eyeProtectionEnabled
                            ) { onToggleEyeProtection(); onInteraction() }

                            settingsIconButton(
                                icon: "arrow.up.left.and.arrow.down.right",
                                label: "撑满全屏",
                                isActive: fillScreenEnabled
                            ) { onToggleFillScreen(); onInteraction() }

                            settingsIconButton(
                                icon: animationStyle == .rightToLeft ? "arrow.left" : "arrow.down",
                                label: animationStyle == .rightToLeft ? "左右翻页" : "上下翻页",
                                isActive: true
                            ) { onToggleAnimationStyle(); onInteraction() }

                        }
                        .padding(.horizontal, scaled(14))
                        .padding(.vertical, scaled(14))

                        // 分割线
                        Rectangle()
                            .fill(Color.white.opacity(0.15))
                            .frame(height: 0.5)
                            .padding(.horizontal, scaled(14))

                        // 倍速选择区域
                        VStack(alignment: .leading, spacing: scaled(Constants.PlayerControl.settingsPanelSpacing)) {
                            Text("倍速")
                                .font(Constants.Fonts.playNextLabel)
                                .foregroundColor(.white)

                            // 倍速选项网格布局：每行3个按钮
                            let columns = Array(repeating: GridItem(.fixed(scaled(44)), spacing: scaled(8)), count: 3)

                            LazyVGrid(columns: columns, spacing: scaled(8)) {
                                ForEach(Constants.PlaybackSpeed.allCases, id: \.self) { speed in
                                    Button(action: {
                                        onToggleSpeed(speed)
                                        onInteraction()
                                    }) {
                                        Text(speed.displayName)
                                            .font(Constants.Fonts.playSettingsLabel)
                                            .foregroundColor(playbackSpeed == speed ? .white : .white.opacity(0.5))
                                            .frame(width: scaled(44), height: scaled(28))
                                            .background(
                                                RoundedRectangle(cornerRadius: scaled(6))
                                                    .fill(playbackSpeed == speed ? Color.white.opacity(0.25) : Color.clear)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: scaled(6))
                                                    .stroke(Color.white.opacity(playbackSpeed == speed ? 0.5 : 0.2), lineWidth: 1)
                                            )
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, scaled(14))
                        .padding(.vertical, scaled(10))

                        // 分割线
                        Rectangle()
                            .fill(Color.white.opacity(0.15))
                            .frame(height: 0.5)
                            .padding(.horizontal, scaled(14))

                        // 计划内连播 Toggle 行
                        HStack {
                            Text("计划内连播")
                                .font(Constants.Fonts.playNextLabel)
                                .foregroundColor(.white)
                            Spacer()
                            Button(action: { onToggleContinuousPlay(); onInteraction() }) {
                                RoundedRectangle(cornerRadius: scaled(12))
                                    .fill(continuousPlayEnabled ? Color.green : Color.gray.opacity(0.4))
                                    .frame(width: scaled(40), height: scaled(24))
                                    .overlay(
                                        Circle()
                                            .fill(Color.white)
                                            .frame(width: scaled(20), height: scaled(20))
                                            .offset(x: continuousPlayEnabled ? scaled(8) : -scaled(8))
                                            .animation(.easeInOut(duration: 0.15), value: continuousPlayEnabled)
                                    )
                            }
                        }
                        .padding(.horizontal, scaled(14))
                        .padding(.vertical, scaled(10))
                    }
                    .background(
                        RoundedRectangle(cornerRadius: scaled(12))
                            .fill(Color.black.opacity(0.5))
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: scaled(350))
                .padding(.trailing, 0)
                .padding(.top, 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isSettingsPanelVisible)
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let t = max(0, time)
        let minutes = Int(t) / 60
        let seconds = Int(t) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private var settingsIconSize: CGFloat { scaled(42) }
    private var settingsIconFontSize: Font { Constants.Fonts.recordActionIcon }
    private var settingsLabelFontSize: Font { Constants.Fonts.playSettingsLabel }

    @ViewBuilder
    private func settingsIconButton(icon: String, label: String, isActive: Bool, activeColor: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: scaled(6)) {
                Image(systemName: icon)
                    .font(settingsIconFontSize)
                    .foregroundColor(isActive ? activeColor : .white.opacity(0.4))
                    .frame(width: settingsIconSize, height: settingsIconSize)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(isActive ? 0.15 : 0.08))
                    )
                Text(label)
                    .font(settingsLabelFontSize)
                    .foregroundColor(isActive ? .white : .white.opacity(0.5))
                    .multilineTextAlignment(.center)
            }
            .frame(width: settingsIconSize)
        }
    }
}

// MARK: - 播放器图片渲染（无手势，手势由外层统一处理）

private struct PlayerImageView: View {
    let sessionId: String?
    let preloadedImages: [UIImage]?
    /// Base64 编码的图片数据列表，用于按需解码（替代 preloadedImages 全量解码）
    let imageDataList: [String]?
    let index: Int
    let size: CGSize
    var fillScreen: Bool = false
    var totalImageCount: Int? = nil
    var hasVirtualPage: Bool = false
    var storyHighlights: String? = nil
    var isDefaultSession: Bool = false
    let highlightsMedia: SessionRecordManager.EndPictQueueItem?
    let highlightsImage: UIImage?
    let highlightsPlayer: AVPlayer?

    @State private var loadedImage: UIImage? = nil
    private static let maxDim = Constants.ImageDisplay.playbackFullScreenMaxDimension

    /// 当前索引是否为要点图片页（兼容存量记录：hasVirtualPage 或 storyHighlights 存在即为 true）
    private var isHighlightsPage: Bool {
        guard let total = totalImageCount, !isDefaultSession else { return false }
        let hasHighlightsContent = hasVirtualPage || storyHighlights != nil
        guard hasHighlightsContent else { return false }
        return index >= total
    }

    private var displayImage: UIImage? {
        // 要点图片页：使用 EndPicts 图片
        if isHighlightsPage {
            return highlightsImage
        }
        // 真实图片：当索引超出预加载图片数量时，复用最后一张图片
        let effectiveIndex: Int
        if let total = totalImageCount {
            effectiveIndex = min(index, max(0, total - 1))
        } else {
            effectiveIndex = min(index, (preloadedImages?.count ?? imageDataList?.count ?? Int.max) - 1)
        }
        if let images = preloadedImages, effectiveIndex >= 0, effectiveIndex < images.count {
            return images[effectiveIndex]
        }
        return loadedImage
    }

    var body: some View {
        ZStack {
            if isHighlightsPage, let player = highlightsPlayer {
                VideoPlayer(player: player)
                    .disabled(true)
                    .frame(width: size.width, height: size.height)
            } else if let img = displayImage {
                // 模糊背景
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .scaleEffect(Constants.ImageDisplay.blurBackgroundScaleEffect)
                    .frame(width: size.width, height: size.height)
                    .blur(radius: Constants.ImageDisplay.blurBackgroundRadius)
                    .opacity(Constants.ImageDisplay.blurBackgroundOpacity)
                    .clipped()
                // 主图：撑满全屏时 .fit 拉伸填满，否则以原尺寸展示（不放大，仅缩小以适屏）
                if fillScreen {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .cornerRadius(8)
                } else {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            maxWidth: min(size.width, img.size.width),
                            maxHeight: min(size.height, img.size.height)
                        )
                        .cornerRadius(8)
                }
            } else {
                Color.clear
                    .overlay { ProgressView() }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .onAppear { loadIfNeeded() }
    }

    private func loadIfNeeded() {
        if isHighlightsPage {
            return
        }

        // 已有预加载图片，无需再加载
        guard preloadedImages == nil, loadedImage == nil else { return }

        // 优先从 imageDataList 按需解码（制作页未保存会话）
        if let dataList = imageDataList, index >= 0, index < dataList.count {
            let idx = index
            DispatchQueue.global(qos: .userInitiated).async {
                // 直接从 Base64 解码，使用 Image I/O 降采样
                guard let data = Data(base64Encoded: dataList[idx]),
                      let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    DispatchQueue.main.async { loadedImage = nil }
                    return
                }
                let maxPixel = Int(Self.maxDim * max(1, UIScreen.main.scale))
                let options: [CFString: Any] = [
                    kCGImageSourceShouldCache: false,
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixel
                ]
                let loaded: UIImage?
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    loaded = UIImage(cgImage: cgImage)
                } else if let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    loaded = UIImage(cgImage: cgImage)
                } else {
                    loaded = nil
                }
                DispatchQueue.main.async {
                    guard index == idx else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        loadedImage = loaded
                    }
                }
            }
            return
        }

        // 从文件系统按需加载
        guard let sid = sessionId else { return }
        // 使用播放专用方法，自动处理要点图片页（索引超出时复用最后一张图片）
        if let cached = SessionRecordManager.shared.loadImageIfCached(sessionId: sid, index: index, maxDimension: Self.maxDim) {
            loadedImage = cached
            return
        }
        let idx = index
        DispatchQueue.global(qos: .userInitiated).async {
            // 播放时使用支持要点图片页的方法
            let loaded = SessionRecordManager.shared.loadImageForPlayback(
                sessionId: sid,
                index: idx,
                maxDimension: Self.maxDim,
                totalImageCount: self.totalImageCount ?? 0
            )
            DispatchQueue.main.async {
                guard index == idx else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    loadedImage = loaded
                }
            }
        }
    }

}

// MARK: - 播放器进度条（纯轨道，时间标签由 PlayerControlLayer 外置）

private struct PlayerProgressBar: View {
    let progress: Double
    let segmentRatios: [Double]
    let isDraggable: Bool
    let onSeek: (Double) -> Void

    @State private var isDragging = false
    @State private var dragProgress: Double = 0.0

    private var displayProgress: Double {
        isDragging ? dragProgress : progress
    }

    var body: some View {
        GeometryReader { geometry in
            let barWidth = geometry.size.width
            let barH = Constants.Playback.progressBarHeight
            let thumbSz = Constants.Playback.progressBarThumbSize

            ZStack(alignment: .leading) {
                // 轨道背景
                Capsule()
                    .fill(Color.white.opacity(0.3))
                    .frame(height: barH)
                    .frame(maxWidth: .infinity)

                // 已播放填充
                Capsule()
                    .fill(Constants.Playback.progressBarFillColor)
                    .frame(width: max(0, barWidth * displayProgress), height: barH)

                // 分割点标记
                ForEach(Array(segmentRatios.enumerated()), id: \.offset) { _, ratio in
                    if ratio > 0.02 && ratio < 0.98 {
                        Circle()
                            .fill(Color.white.opacity(0.8))
                            .frame(width: Constants.Playback.segmentDotSize, height: Constants.Playback.segmentDotSize)
                            .position(x: barWidth * ratio, y: thumbSz / 2)
                    }
                }

                // 当前位置滑块
                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSz, height: thumbSz)
                    .shadow(color: .black.opacity(0.3), radius: 2, x: 0, y: 1)
                    .position(
                        x: max(thumbSz / 2, min(barWidth - thumbSz / 2, barWidth * displayProgress)),
                        y: thumbSz / 2
                    )
            }
            .frame(height: thumbSz)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isDraggable else { return }
                        isDragging = true
                        dragProgress = max(0, min(1, value.location.x / max(1, barWidth)))
                    }
                    .onEnded { value in
                        guard isDraggable else { isDragging = false; return }
                        isDragging = false
                        let rawRatio = max(0, min(1, value.location.x / max(1, barWidth)))
                        let snapped = snapToNearestSegment(rawRatio)
                        onSeek(snapped)
                    }
            )
            .allowsHitTesting(isDraggable)
        }
        .frame(height: Constants.Playback.progressBarThumbSize)
    }

    private func snapToNearestSegment(_ ratio: Double) -> Double {
        guard !segmentRatios.isEmpty else { return ratio }
        return segmentRatios.min(by: { abs($0 - ratio) < abs($1 - ratio) }) ?? ratio
    }
}

// MARK: - 全屏大图内容（其他页面使用，PlayView 不再使用）
struct FullScreenImageContent<Overlay: View>: View {
    /// 会话 ID，非空时按 index 从 SessionRecordManager 按需加载
    var sessionId: String? = nil
    var totalImageCount: Int = 0
    /// 预加载图（如制作中未保存的会话），非空时优先使用
    var preloadedImages: [UIImage]? = nil
    @Binding var currentIndex: Int
    var onTapBackground: (() -> Void)? = nil
    var onDoubleTapBackground: (() -> Void)? = nil
    var isSwipeDisabled: Bool = false
    @ViewBuilder let overlayContent: () -> Overlay

    /// 兼容旧用法：直接传入图片数组（如 App 内全屏看图）
    init(images: [UIImage], currentIndex: Binding<Int>, isSwipeDisabled: Bool = false, onTapBackground: (() -> Void)? = nil, onDoubleTapBackground: (() -> Void)? = nil, @ViewBuilder overlayContent: @escaping () -> Overlay) {
        self.sessionId = nil
        self.totalImageCount = images.count
        self.preloadedImages = images
        self._currentIndex = currentIndex
        self.isSwipeDisabled = isSwipeDisabled
        self.onTapBackground = onTapBackground
        self.onDoubleTapBackground = onDoubleTapBackground
        self.overlayContent = overlayContent
    }

    init(sessionId: String? = nil, totalImageCount: Int = 0, preloadedImages: [UIImage]? = nil, currentIndex: Binding<Int>, isSwipeDisabled: Bool = false, onTapBackground: (() -> Void)? = nil, onDoubleTapBackground: (() -> Void)? = nil, @ViewBuilder overlayContent: @escaping () -> Overlay) {
        self.sessionId = sessionId
        self.totalImageCount = totalImageCount
        self.preloadedImages = preloadedImages
        self._currentIndex = currentIndex
        self.isSwipeDisabled = isSwipeDisabled
        self.onTapBackground = onTapBackground
        self.onDoubleTapBackground = onDoubleTapBackground
        self.overlayContent = overlayContent
    }

    private var useOnDemand: Bool { sessionId != nil && totalImageCount > 0 }
    private var imageCount: Int {
        if useOnDemand { return totalImageCount }
        return preloadedImages?.count ?? 0
    }

    var body: some View {
        Group {
            if imageCount > 0 {
                CustomZStack(backgroundColor: Color.clear) {
                    Constants.Playback.eyeProtectionBackgroundColor
                        .ignoresSafeArea(.all)
                        .optionalDoubleTapGesture(onDoubleTapBackground)
                        .onTapGesture { onTapBackground?() }

                    if useOnDemand, let sid = sessionId {
                        GeometryReader { geometry in
                            OnDemandImagePage(sessionId: sid, index: currentIndex, size: geometry.size, onTap: onTapBackground, onDoubleTap: onDoubleTapBackground)
                                .id(currentIndex)
                                .transition(.opacity)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: Constants.Gesture.swipeMinDistance)
                                        .onEnded { value in
                                            guard !isSwipeDisabled else { return }
                                            let t = value.translation.width
                                            if t < -Constants.Gesture.swipeMinDistance {
                                                withAnimation(.easeInOut(duration: 0.3)) {
                                                    currentIndex = min(currentIndex + 1, imageCount - 1)
                                                }
                                            } else if t > Constants.Gesture.swipeMinDistance {
                                                withAnimation(.easeInOut(duration: 0.3)) {
                                                    currentIndex = max(0, currentIndex - 1)
                                                }
                                            }
                                        }
                                )
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .animation(.easeInOut(duration: 0.3), value: currentIndex)
                        .onAppear {
                            preloadAdjacentImages(sessionId: sid, current: currentIndex, total: imageCount)
                        }
                        .onChange(of: currentIndex) { _, newIndex in
                            preloadAdjacentImages(sessionId: sid, current: newIndex, total: imageCount)
                        }
                    } else {
                        TabView(selection: $currentIndex) {
                            ForEach(0..<imageCount, id: \.self) { index in
                                GeometryReader { geometry in
                                    if let imgs = preloadedImages, index < imgs.count {
                                        singleImagePage(imgs[index], size: geometry.size)
                                    }
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .tag(index)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        .overlay {
                            if isSwipeDisabled {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .highPriorityGesture(DragGesture())
                            }
                        }
                    }
                    overlayContent()
                }
                .ignoresSafeArea(.all)
            }
        }
        .optionalDoubleTapGesture(onDoubleTapBackground)
        .onTapGesture { onTapBackground?() }
    }

    private func preloadAdjacentImages(sessionId: String, current: Int, total: Int) {
        let maxDim = Constants.ImageDisplay.playbackFullScreenMaxDimension
        if current + 1 < total {
            SessionRecordManager.shared.preloadImage(sessionId: sessionId, index: current + 1, maxDimension: maxDim)
        }
        if current - 1 >= 0 {
            SessionRecordManager.shared.preloadImage(sessionId: sessionId, index: current - 1, maxDimension: maxDim)
        }
    }

    @ViewBuilder
    private func singleImagePage(_ image: UIImage, size: CGSize) -> some View {
        CustomZStack(backgroundColor: Color.clear) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .scaleEffect(Constants.ImageDisplay.blurBackgroundScaleEffect)
                .frame(width: size.width, height: size.height)
                .blur(radius: Constants.ImageDisplay.blurBackgroundRadius)
                .opacity(Constants.ImageDisplay.blurBackgroundOpacity)
                .clipped()
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .cornerRadius(8)
                .optionalDoubleTapGesture(onDoubleTapBackground)
                .onTapGesture { onTapBackground?() }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}

/// 加载单页图（FullScreenImageContent 使用）
private struct OnDemandImagePage: View {
    let sessionId: String
    let index: Int
    let size: CGSize
    var onTap: (() -> Void)? = nil
    var onDoubleTap: (() -> Void)? = nil
    @State private var image: UIImage? = nil

    private static let maxDim = Constants.ImageDisplay.playbackFullScreenMaxDimension

    var body: some View {
        CustomZStack(backgroundColor: Color.clear) {
            if let img = image {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .scaleEffect(Constants.ImageDisplay.blurBackgroundScaleEffect)
                    .frame(width: size.width, height: size.height)
                    .blur(radius: Constants.ImageDisplay.blurBackgroundRadius)
                    .opacity(Constants.ImageDisplay.blurBackgroundOpacity)
                    .clipped()
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .cornerRadius(8)
                    .optionalDoubleTapGesture(onDoubleTap)
                    .onTapGesture { onTap?() }
            } else {
                Color.clear
                    .overlay { ProgressView() }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .onAppear {
            if image == nil {
                if let cached = SessionRecordManager.shared.loadImageIfCached(sessionId: sessionId, index: index, maxDimension: Self.maxDim) {
                    image = cached
                    return
                }
                let sid = sessionId
                let idx = index
                DispatchQueue.global(qos: .userInitiated).async {
                    let loaded = SessionRecordManager.shared.loadImage(sessionId: sid, index: idx, maxDimension: Self.maxDim)
                    DispatchQueue.main.async {
                        guard index == idx else { return }
                        withAnimation(.easeOut(duration: 0.2)) {
                            image = loaded
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 仅在 handler 非空时添加双击手势，避免对单击手势引入识别延迟
private extension View {
    @ViewBuilder
    func optionalDoubleTapGesture(_ handler: (() -> Void)?) -> some View {
        if let handler = handler {
            self.onTapGesture(count: 2, perform: handler)
        } else {
            self
        }
    }
}

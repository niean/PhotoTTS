import SwiftUI

// MARK: - 我的 Tab 页
struct MeTabView: View {
    @ObservedObject var appState: AppState
    @State private var showNameEditor = false
    @State private var editingName = ""
    @State private var displayName = SettingsManager.shared.identityName
    /// 播放计划今日状态（第 1 组口径，与计划页页头共用 PlayPlanTodayStatus 单一派生）
    @State private var planStatus: PlayPlanTodayStatus? = nil
    /// 摘要派生代际：无快照时的默认分组为后台派生，迟到的旧回调不覆盖新请求
    @State private var refreshPlanSummaryEpoch = 0
    /// 上次派生时的总开关值；UserDefaults 变更通知仅在该值变化时才重新派生
    @State private var lastGatedPlanEnabled: Bool = false

    private let avatarSize: CGFloat = 64
    private let topPadding: CGFloat = 20
    private let horizontalPadding: CGFloat = 16

    private var playPlanEnabled: Bool {
        UserDefaults.standard.object(forKey: Constants.UserDefaultsKeys.playPlanEnabled) as? Bool
            ?? Constants.UserDefaultsKeys.playPlanEnabledDefault
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 16) {
                    if let image = IntroAvatarImage.load() {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: avatarSize, height: avatarSize)
                            .clipShape(Circle())
                    } else {
                        Image(systemName: "person.circle.fill")
                            .font(.system(size: avatarSize)) // 视图私有：头像占位图标，动态适配 avatarSize
                            .foregroundColor(Color(.systemGray4))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text(displayName)
                                .font(Constants.Fonts.headline)
                                .foregroundStyle(.primary)
                            Image(systemName: "pencil")
                                .font(.system(size: 12)) // 视图私有：编辑铅笔图标，固定 12pt 适配文字
                                .foregroundStyle(.secondary)
                        }
                        .onTapGesture {
                            editingName = displayName
                            showNameEditor = true
                        }
                        Text("拍照阅读，让绘本更精彩")
                            .font(Constants.Fonts.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(EdgeInsets(top: topPadding, leading: horizontalPadding, bottom: topPadding, trailing: horizontalPadding))
                .background(Color(.systemGroupedBackground))

                List {
                    // Section 1
                    Section {
                    NavigationLink {
                        ReadingReportViewWithBar()
                    } label: {
                        Label("阅读报告", systemImage: "chart.bar.fill")
                    }
                    NavigationLink {
                        PlayHistoryViewWithBar()
                    } label: {
                        Label("播放历史", systemImage: "clock.arrow.circlepath")
                    }
                    NavigationLink {
                        PlayPlanView(initialTodayStatus: planStatus)
                    } label: {
                        HStack(spacing: 12) {
                            Label("播放计划", systemImage: "calendar")
                            Spacer(minLength: 8)
                            if playPlanEnabled, let statusText = planStatus?.text {
                                Text(statusText)
                                    .font(Constants.Fonts.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                        }
                    }
                }

                // Section 2
                Section {
                    NavigationLink {
                        RecordAnalysisViewWithBar()
                    } label: {
                        Label("记录分析", systemImage: "chart.pie.fill")
                    }
                    NavigationLink {
                        EndPictManagementView()
                    } label: {
                        Label("要点图片", systemImage: "photo.on.rectangle.angled")
                    }
                    NavigationLink {
                        MakeHistoryViewWithBar()
                    } label: {
                        Label("制作历史", systemImage: "bookmark.circle")
                    }
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Label("制作设置", systemImage: "gearshape.fill")
                    }
                }

                // 调试工具
                Section {
                    NavigationLink {
                        DebugLogView()
                    } label: {
                        Label("调试日志", systemImage: "ladybug")
                    }
                    NavigationLink {
                        RealTimeMonitorView()
                    } label: {
                        Label("实时监控", systemImage: "gauge.medium")
                    }
                    NavigationLink {
                        ChangeLogsView()
                    } label: {
                        Label("更新记录", systemImage: "doc.text")
                    }
                    NavigationLink {
                        IntroPagePushView(appState: appState)
                    } label: {
                        Label("关于", systemImage: "info.circle.fill")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .onAppear {
                refreshPlanSummary()
            }
            .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playPlanSnapshotDidCommit)) { _ in
                // 快照提交（生成/重选/完成升序）后重新派生摘要
                refreshPlanSummary()
            }
            .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playPlanSnapshotDidClear)) { _ in
                // 快照被清除（总开关关闭）：回到未生成展示
                refreshPlanSummary()
            }
            .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.sessionMetadataDidUpdate)) { _ in
                // 元数据变化影响成员可用性
                refreshPlanSummary()
            }
            .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.playHistoryDidUpdate)) { _ in
                refreshPlanSummary()
            }
            .onReceive(NotificationCenter.default.publisher(for: Constants.NotificationNames.sessionsDidImport)) { _ in
                refreshPlanSummary()
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
                // 任意偏好写盘都会触发该通知且可能在后台线程发布：
                // 仅当总开关可见性变化时才重新派生，避免无关写入引发全库扫描
                Task { @MainActor in
                    let enabled = UserDefaults.standard.object(forKey: Constants.UserDefaultsKeys.playPlanEnabled) as? Bool
                        ?? Constants.UserDefaultsKeys.playPlanEnabledDefault
                    guard enabled != self.lastGatedPlanEnabled else { return }
                    self.refreshPlanSummary()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                // 本地日变化：重新派生
                refreshPlanSummary()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                // 恢复前台：重新派生
                refreshPlanSummary()
            }
            .alert("修改名称", isPresented: $showNameEditor) {
                TextField("输入名称", text: $editingName)
                Button("取消", role: .cancel) {}
                Button("确定") {
                    let trimmed = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
                    SettingsManager.shared.identityName = trimmed
                    displayName = SettingsManager.shared.identityName
                }
            } message: {
                Text("最多 \(AppConstants.Identity.nameMaxLength) 个字符，留空则恢复为设备名称")
            }
            }
        }
    }

    /// 今日状态派生：有快照时成员级小体量同步加载；无快照时按默认未播日期分组后台派生
    /// （第 1 组 = 最老未读日期，口径与快照派生一致）；迟到的旧回调不覆盖新请求的派生结果
    private func refreshPlanSummary() {
        let enabled = playPlanEnabled
        lastGatedPlanEnabled = enabled
        guard enabled else {
            planStatus = nil
            return
        }

        // 快照读取收口在 Manager，无效载荷按无效状态展示
        var snapshot: PlayPlanSnapshot? = nil
        var isSnapshotInvalid = false
        switch SessionRecordManager.loadPlayPlanSnapshot() {
        case .missing:
            break
        case .valid(let valid):
            snapshot = valid
        case .invalid:
            isSnapshotInvalid = true
        }

        if snapshot != nil {
            let memberIds = (snapshot?.groups ?? []).flatMap { $0.members.map(\.id) }
            let displayData = SessionRecordManager.shared.loadPlayPlanMemberDisplayData(memberIds: memberIds)
            planStatus = PlayPlanTodayStatus.derive(
                snapshot: snapshot,
                isSnapshotInvalid: isSnapshotInvalid,
                metadataMap: displayData.metadataMap,
                todayDayString: SessionRecordManager.playPlanDayString(for: Date(), calendar: .current)
            )
            return
        }

        // 无快照（或载荷无效）：默认分组口径需全库未读扫描，后台执行后发布
        refreshPlanSummaryEpoch += 1
        let epoch = refreshPlanSummaryEpoch
        DispatchQueue.global(qos: .userInitiated).async {
            let metadata = SessionRecordManager.shared.loadPlayPlanMetadata(caller: "MeTabView.播放计划摘要")
            let statsMap = SessionRecordManager.shared.loadPlayStats(sessionIds: metadata.map(\.id))
            let groups = SessionRecordManager.buildDefaultUnreadDateGroups(
                metadata: metadata, statsMap: statsMap, calendar: .current
            )
            let map = SessionRecordManager.playPlanMetadataMap(from: metadata)
            Task { @MainActor in
                // 过期派生结果不覆盖已发布的新版本
                guard epoch == self.refreshPlanSummaryEpoch else { return }
                self.planStatus = PlayPlanTodayStatus.deriveFromDefaultGroups(groups: groups, metadataMap: map)
            }
        }
    }
}

// MARK: - 介绍页
private struct IntroPagePushView: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private func scaled(_ value: CGFloat) -> CGFloat {
        Constants.DeviceScale.adaptiveSize(iPhone: value)
    }

    var body: some View {
        CustomZStack(alignment: .top) {
            AppIntroView(appState: appState, onDismiss: { dismiss() })

            TopAndLeftSideNavigationBar(title: "关于", onSwipeBack: { dismiss() }, leading: {
                Button(action: { dismiss() }) {
                    Image(systemName: "chevron.left")
                        .font(Constants.Fonts.navAction)
                        .frame(width: scaled(20), height: scaled(20))
                        .foregroundStyle(.primary)
                }
            })
        }
        .navigationBarHidden(true)
    }
}

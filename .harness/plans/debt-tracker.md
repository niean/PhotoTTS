# 技术债追踪

| ID | 描述 | 优先级 | 来源计划 | 发现时间 | 状态 |
|----|------|--------|---------|---------|------|
| 5 | 交互优化-缩略图删除按钮(x)尺寸较小，可操作性不足，考虑增大点击区域或长按删除 | low | plan-260317-interaction-analysis | 2026-03-17 | open |
| 9 | 交互优化-OCR结果不展示给用户，无法查看/编辑识别文本，考虑增加预览功能 | medium | plan-260317-interaction-analysis | 2026-03-17 | open |
| 11 | 交互优化-设置页JSON编辑器无语法高亮，缺少配置预设选项 | low | plan-260317-interaction-analysis | 2026-03-17 | open |
| 13 | 交互优化-所有模式下正常状态点击记录行无响应，缺少直觉反馈，建议embedded点击行播放、manage/standard点击行查看详情 | medium | plan-260317-interaction-analysis | 2026-03-17 | open |
| LLM003 | LLMConstants.maxInputTextLength定义在LLMService.swift内部，应迁移到Constants.swift集中管理；provider字符串字面量"doubao"/"openai"在多处硬编码 | low | plan-260319-fix-llm-invocation | 2026-03-19 | open |
| DEBT001 | 架构边界-getAllSessionMetadata/getSessionMetadataPage一次性加载全部metadata.json到内存，无条数上限，大数据量时有内存风险 | medium | plan-250319-playback-direction | 2026-03-19 | open |
| DEBT002 | 编码约定-compressionQuality: 1.0等图片压缩质量值硬编码，应集中到Constants.swift | low | plan-250319-playback-direction | 2026-03-19 | open |
| DEBT003 | 编码约定-文件路径字符串"metadata.json"/"record.json"/"Sessions"等散落在20+处硬编码，应集中定义为常量 | low | plan-250319-playback-direction | 2026-03-19 | open |
| DEBT005 | 图片处理-getImages()使用UIImage(data:)全尺寸解码，未经Image I/O降采样，应标记废弃或改用SessionRecordManager.loadImage | medium | plan-250319-playback-direction | 2026-03-19 | open |
| DEBT006 | 编码约定-PhotoTTSApp.swift第158行`2.0`（已移除启动延迟秒数）硬编码为魔法值，未收归Constants.swift | low | plan-260320-remove-message-tab | 2026-03-20 | resolved |
| DEBT007 | 图片处理-PlayerImageView第1194行CGImageSourceCreateImageAtIndex fallback全尺寸解码，未经降采样，违反Image I/O规范 | medium | plan-260324-continuous-playback | 2026-03-24 | open |
| DEBT008 | 编码约定-PlayView.swift第746行控制条自动隐藏间隔`1.5`秒硬编码；第937-939/1058-1059行padding数值硬编码，未归入Constants.swift | low | plan-260324-progress-drag-while-playing | 2026-03-24 | resolved |
| DEBT012 | 编码约定-CustomCameraView.swift约30+处UI布局魔法值（圆角/边框/字号/间距等）硬编码，未集中到Constants.swift | low | plan-260329-camera-thumbnail | 2026-03-29 | open |
| DEBT013 | 编码约定-ImageToSpeechProcessingError.errorDescription包含底层error.localizedDescription可能泄露技术细节给用户；缺少technicalDescription属性；ErrorView直接展示error.localizedDescription | medium | plan-260414-manage-load-only | 2026-04-14 | open |
| DEBT014 | 测试债-ReadingReportStats签名变更（continuousDays移除/新增listeningDays等4字段，formattedNear30DaysDuration重命名为formattedNearPeriodDuration）时未同步更新ReadingReportManagerTests；本次为让测试target编译通过已最小化修复（补齐参数、改用新方法名、继承等价断言），但部分测试仅验证格式串未验证语义一致性，需后续审视listeningDays vs 原continuousDays语义对齐 | low | plan-260417-parallel-make-ocr-serial | 2026-04-17 | resolved |
| DEBT015 | 编码约定-SessionRecordManager.swift 既有逻辑会在 Documents/session/export 目录创建 README.txt，与禁止主动创建 README 的项目约定冲突；需评估是否改名或移除说明文件 | low | plan-260606-transfer-storage-precheck | 2026-06-06 | open |
| DEBT016 | 安全规范-项目仍声明 NSMicrophoneUsageDescription，但代码未发现麦克风使用且公开隐私/适龄文档未披露麦克风权限；需确认是否移除权限声明或补充说明 | medium | plan-260607-remove-siri | 2026-06-07 | open |
| DEBT017 | 构建验证-Xcode 26.2 appintentsmetadataprocessor 输出 Metadata extraction skipped / No AppIntents.framework dependency found 警告，需确认是否可通过构建配置消除 | low | N/A | 2026-06-08 | open |
| DEBT018 | 后台制作-JPEG 转换失败路径只标记内存任务失败，已落盘草稿仍可能保持 making 状态且不通知列表刷新，需统一失败落盘状态处理 | medium | N/A | 2026-06-10 | open |
| DEBT019 | 制作页-loadRecordIntoMake 在 UI 调用路径同步执行 loadSession 文件读取，大记录可能阻塞主线程；既存逻辑，本次入口迁移未扩展其读取范围 | medium | plan-261018-move-make-entry | 2026-10-18 | open |
| DEBT020 | 管理列表-avatar.jpg 缺失时直接读取原图生成头像，偏离列表仅读 metadata/头像规则；应改为后台修复头像或展示占位 | low | plan-261018-move-make-entry | 2026-10-18 | open |
| DEBT021 | 日志规范-MakeView 保存/制作失败及 PhotoTTSApp 音频配置的既有错误日志缺少稳定错误码，部分仅记录 localizedDescription；应补 domain/code 与内部原因 | low | plan-261018-move-make-entry | 2026-10-18 | open |
| DEBT022 | 命名语义-SessionReadStatusFilter 枚举名与 selectedReadStatus binding 名保留「阅读状态」语义，实际已含时间类筛选 recentMade；本次按改动面控制不重命名，后续可考虑改为通用筛选命名 | low | plan-261018-recent-make-filter | 2026-10-18 | open |
| DEBT023 | 日志口径-getAllSessionMetadata 目录读取失败回退内置默认会话时，「加载了 X 条」日志现包含回退的 1 条默认会话且恒输出（重构前仅在成功枚举时输出且不含回退）；功能无影响，如需恢复原口径可移回原日志位置 | low | plan-261213-plan-rule-page | 2026-12-13 | open |
| DEBT024 | 性能-HomePageView reviewPlanSnapshot 内 latestMetadata.first(where:) 为 O(待办x全库) 线性查找、loadPlayStats 逐 ID 读盘；当前量级可接受，记录量大时可改字典索引与按需统计 | low | plan-261213-plan-rule-page | 2026-12-13 | resolved（reviewPlanSnapshot 及旧补入路径已在 plan-261213-plan-groups 中整体退役） |
| DEBT025 | 性能-播放计划页与我的摘要订阅快照提交/元数据/历史等 5+ 通知源，各自触发全库 metadata.json 直读盘重扫（绕过缓存），无合并防抖；当前库量级可接受，记录量增大时可加通知合并或缓存 | low | plan-261213-plan-groups | 2026-12-13 | resolved（2026-12-13 我的页摘要与计划页展示改为成员级按需同步加载 loadPlayPlanMemberDisplayData，通知触发的全库重扫已消除；生成/重选/首页派生的全库扫描保留在后台线程） |
| DEBT026 | 一致性-play_plan_enabled 读取口径不统一：PlayHistoryManager 用严格 NSNumber 布尔校验（非布尔按 false），HomePageView/MeTabView/PlayPlanView 用宽松 as? Bool；写入方均为 Swift Bool 暂无实际分叉，可统一为共享严格读取 | low | plan-261213-plan-groups | 2026-12-13 | open |
| DEBT027 | 编码约定-PlayPlanView.swift约397/399行存在完全重复的注释行"成员标记：不可用优先展示..."，属既存问题，可顺手删除 | low | plan-261214-plan-generated-time | 2026-12-15 | open |
| DEBT028 | 命名语义-SessionRecordManager.buildPlayPlanGroups 三参数重载（确定性未播分组）与五参数重载（完整生成含采样填充）同名但语义差异大，使用方增多时可考虑独立命名以降低误用风险；当前仅自动重生成与测试使用 | low | plan-261215-plan-launch-consistency | 2026-12-15 | open |

---

## 维护规则

1. **技术债来源**：功能迭代、代码扫描、设计评审等渠道发现的问题
2. **代码扫描问题处理**：代码扫描发现的问题，如非本次变更新引入，应记录到本文件而非要求立即修复
3. **优先级定义**：high-影响核心功能或用户体验，需尽快修复；medium-有替代方案，可排期修复；low-优化项，有空闲时处理
4. **状态流转**：open -> in_progress -> resolved，resolved 状态保留 1 个月后归档

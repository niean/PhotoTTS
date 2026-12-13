<!-- SUMMARY: 数据边界：SessionRecord结构、磁盘存储格式、config_local.json、导入导出格式、播放计划快照载荷与UserDefaults键 -->
# 数据与类型边界

## 会话记录

SessionRecord（PhotoTTS/Sources/Models/SessionRecord.swift）：Codable/Identifiable/Hashable。字段见 ./21-glossary.md。record.json 不存图片二进制；单段音频兼容字段 `audioDataBase64` 仍保留，多段 TTS 使用 `audioSegments` 元数据描述并由独立音频文件重组。

MakeStatus（同文件）：enum { making, completed, incomplete }，SessionRecord/Metadata 的 makeStatus 均 Optional，nil 表示 completed（向下兼容）。Metadata.isMaking/isIncomplete 计算属性供 UI 判断。incomplete 表示制作失败但草稿保留（可查看/编辑/重新制作，不可播放）。

AnimationStyle（同文件）：enum { rightToLeft, topToBottom }，SessionRecord/Metadata 的 animationStyle 默认 rightToLeft（横向翻页），向后兼容（旧数据解码时默认横向）。

## 语音与配置

- VoiceSettings（PhotoTTS/Sources/Models/VoiceSettings.swift）：speed/pitch/volume/voiceType/encoding，关联 TTS 请求和 SessionRecord
- config_local.json 结构见下方；SettingsManager 读取，设置页可覆盖

## 协调器输入输出

ImageToSpeechCoordinator：输入 [Data]（图片）；进度 ProcessingProgress（stage/currentStep/totalSteps/percentage/message）；完成 Result<AudioResponse, ImageToSpeechProcessingError>。

## 磁盘存储结构

```
Documents/Sessions/{id}/
  metadata.json   -- 轻量摘要（列表快速加载）
  record.json     -- 全量字段，imageDataList=[] audioDataBase64=""
  history.json    -- 制作/播放历史（SessionHistory），随导入导出
  images/image_0.jpg ... -- JPEG 最大 2048px
  audio.mp3       -- 旧记录独立音频（兼容）
  audio_1.mp3 ... -- 多段 TTS 音频文件（按 sequenceNumber 1-N 命名）
  avatar.jpg      -- 头像缩略图 最大 96pt
  README.txt

Documents/EndPicts/
  h/              -- 横向要点媒体（用户上传）
    h-{timestamp}.jpg / h-{timestamp}.mp4 ...
  z/              -- 纵向要点媒体（用户上传）
    z-{timestamp}.jpg / z-{timestamp}.mp4 ...
```

加载由 SessionRecordManager.loadSession 从文件重组。多段记录优先读取 `audio_{sequenceNumber}.{format}` 并恢复 `TTSAudioSegment.audioData`；旧记录无 `audioSegments` 时回退到 `audio.<format>` + `audioDataBase64`。

## TTS 分段音频模型

- TTSAudioSegment（PhotoTTS/Sources/Models/APIResponse.swift）：Codable/Identifiable，字段包含 `id`、`sequenceNumber`、`format`、`duration`、`text`、`imageRange`、`textRange`、`audioData`
- `sequenceNumber` 采用 1-N 稳定编号，持久化键名为 `sequence_number`，旧数据缺失时解码默认值为 1
- AudioResponse / SessionRecord 的 `duration` 为整条朗读总时长；分段时长存于各 `TTSAudioSegment.duration`
- AudioResponse / SessionRecord 的 `audioSegments` 为空时，调用方必须回退到旧单音频路径

用户上传要点媒体存储在 Documents/EndPicts/ 目录，与 Bundle 内系统内置图片合并后轮询选取；用户池支持图片与视频，系统内置池仍为图片。图片上传时降采样至 2048px，播放时按 1024pt 加载；视频不写入 SessionRecord，只作为要点页静音循环视觉层，音频仍由要点文字 TTS 驱动。

## 会话历史（history.json）

SessionHistoryEvent：timestamp(iso8601)/identity(SettingsManager.identityName)。SessionHistory：makeEvents/playEvents。每会话一个 history.json，由 SessionRecordManager 读写（iso8601 日期策略）。导出时随会话目录复制，导入时自动包含。

MakeHistoryManager/PlayHistoryManager 不维护独立文件，委托 SessionRecordManager.addMakeEvent/addPlayEvent 写入会话级 history.json；loadEntries 聚合所有会话生成 UI 条目。

完整性校验：`integrity.json` 不属于 App 本地磁盘记录结构，只存在于导出包和设备传输中的记录快照里。SessionRecordManager 在导出会话快照时按复制后的目录内容重建 `integrity.json`；它的用途是供导入、接收时做记录完整性校验，若存在该文件则优先据此判断记录是否完整。记录落回 `Documents/Sessions/{id}/` 后会删除该文件，不参与本地编辑、history 更新、封面/头像修改等日常写入。

## config_local.json

```json
{
  "sys": { "ocr_concurrent_count": 8, "tts_text_max_length": 10240 },
  "ocr": {
    "provider": "doubao",
    "doubao": { "base_url": "", "model_name": "", "api_key": "" },
    "openai": { "base_url": "", "model_name": "", "api_key": "" }
  },
  "tts": {
    "provider": "huoshan",
    "huoshan": { "base_url": "", "appid": "", "access_key": "" },
    "aliqwen": { "base_url": "", "secret_key": "", "model": "", "voice": "", "language_type": "", "instructions": "", "stream": false }
  },
  "llm": {
    "provider": "doubao",
    "doubao": { "base_url": "", "model_name": "", "api_key": "", "prompt_user": "", "timeout": 120, "max_retry_count": 3, "retry_delay": 1.0 },
    "openai": { "base_url": "", "model_name": "", "api_key": "", "prompt_user": "", "timeout": 120, "max_retry_count": 3, "retry_delay": 1.0 }
  }
}
```

ocr.provider 选择活跃供应商（"doubao"/"openai"），对应子配置独立维护。SettingsManager.getActiveOCRProvider() 读取活跃供应商，loadActiveOCRProviderConfig() 返回对应子配置。API Key 按供应商存储不同 Keychain key（doubao_api_key/openai_ocr_api_key），通过 getOCRAPIKeyForProvider(_:) 获取。

tts.provider 选择活跃供应商（"huoshan"/"aliqwen"），对应子配置独立维护。火山 TTS 音频格式 mp3，阿里千问 TTS 音频格式 wav，SessionRecord.audioFormat 记录实际格式。

llm.provider 选择活跃供应商（"doubao"/"openai"），对应子配置独立维护。SettingsManager.getActiveLLMProvider() 读取活跃供应商，loadActiveLLMProviderConfig() 返回 LLMProviderConfig。API Key 按供应商存储不同 Keychain key（doubao_llm_api_key/openai_llm_api_key），通过 getLLMAPIKeyForProvider(_:) 获取。

SettingsManager 优先读应用沙箱 Documents 目录中的 config_local.json，不存在时回退 Bundle 中的 `PhotoTTS/Resources/config_example.json`。

## 导出/导入

```
PhotoTTS_YYYYMMDD/
  export_manifest.json  -- ExportManifest
  Sessions/{id}/        -- 完整会话目录
    integrity.json      -- 导出/传输快照的完整性校验清单（不含自身）
  README.txt
```

导入时 ID 重复跳过。

## 设备传输信令

TransferInvitationContext（PeerTransferManager.swift）：Codable，字段为 sessionCount/totalSize/deviceName/sessionIDs/mode。mode 旧版本缺失时默认 full；totalSize 由发送方邀请前按 TransferMode 预估，用于接收方传输前存储空间预检。

TransferConflictDecision：接收方回传 full 模式去重决策，字段为 skipDuplicates/existingIDs。

TransferControlMessage：可靠 data 控制消息，当前用于 storageInsufficient(requiredBytes/availableBytes/isAvailableSpaceUnknown/message)。该消息只在接收方空间不足时短暂建连后发送；发送方处理时必须校验消息来源等于当前 pendingSendPeer。

## UserDefaults

SettingsManager 通过 UserDefaults 存非敏感配置，键名 Constants.UserDefaultsKeys：identityName（默认设备名，最长 20 字符）、voiceSettings/supportedLanguages/currentLanguage、ttsAppId/ttsCluster/ttsUid、isFirstLaunch/appLaunchCount/lastLaunchDate、maxCacheSize/autoCleanupEnabled。播放计划键：play_plan_enabled（计划总开关）、play_plan_queue_target_count（补入目标本数 N，缺省 2，合法 1~10，严格类型读取）、play_plan_auto_exit_enabled（播完自动退出开关，严格布尔读取，非桥接布尔按关闭处理）、play_plan_snapshot（播放计划分组快照，单值 JSON Data，固定 .secondsSince1970 日期编解码，不参与导入导出；关闭总开关时经 clearPlayPlanSnapshot 清除并发布 playPlanSnapshotDidClear，重新开启需重新生成）。旧版本用户残留的已废弃偏好载荷不读取、不清理。

### play_plan_snapshot 载荷结构

PlayPlanSnapshot（Codable，UserDefaults 单键 JSON Data）：

```
formatVersion: Int          -- 当前为 1
revision: String            -- UUID 修订标识，每次成功提交重新生成，用于过期写入防护
generatedAt: Date           -- 快照生成时间
completedDay: String?       -- 当日完成标记（本地 yyyy-MM-dd），nil=未完成
groups: [Group]             -- 按播放顺序排列的分组
  dayStart: Date?           -- 未播组的本地日期锚点（按 namePrefixDate），已播填充组可为 nil
  members: [Member]
    id: String              -- 会话 ID
    kind: unplayed | played -- 成员种类
```

生成时组数 = max(7, 未播日期数)（Constants.PlayPlanQueue.minGroupCount=7）；完成后前移可低于 7（合法）；零组快照读为无效（计划页提示重新生成）。

## 边界约定

- UI 层不直接构造/解析 OCR/TTS HTTP 请求响应
- 列表只读 metadata.json；分页 getSessionMetadataPage(page:pageSize:searchKeyword:caller:) 返回 items+totalCount，pageSize 见 Constants.Pagination；全量 getAllSessionMetadata() 仅供导出/清空等批量场景
- getImages() 仅兼容旧数据或 preloadedRecord，新代码用 loadImage 按需加载

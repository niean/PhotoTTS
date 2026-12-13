import Foundation
import UIKit
import ImageIO
import AVFoundation
import CryptoKit
import os.log

enum HomeSessionSortMode {
    case list
    case series
}

private struct SessionIntegrityManifest: Codable {
    let version: Int
    let generatedAt: Date
    let files: [SessionIntegrityEntry]
}

private struct SessionIntegrityEntry: Codable {
    let path: String
    let md5: String
    let size: Int64
}

private enum SessionIntegrityVerificationResult: Equatable {
    case valid
    case invalid(reason: String)
}

enum TransferredSessionValidationResult: Equatable {
    case valid(id: String, name: String)
    case invalid(reason: String)
}

enum ExportHistoryMode {
    case trimPlayEvents
    case keepAllEvents
}

enum SessionImportSkipReason: String, CaseIterable, Hashable {
    case duplicateID
    case integrityValidationFailed
    case manifestSessionDirectoryMissing
    case manifestRecordIDMismatch
    case sessionDirectoryInvalid
    case copyFailed

    var displayName: String {
        switch self {
        case .duplicateID:
            return "ID重复"
        case .integrityValidationFailed:
            return "完整性校验失败"
        case .manifestSessionDirectoryMissing:
            return "记录目录缺失"
        case .manifestRecordIDMismatch:
            return "导出清单ID不一致"
        case .sessionDirectoryInvalid:
            return "记录目录不完整"
        case .copyFailed:
            return "复制失败"
        }
    }
}

struct SessionImportResult {
    let success: Bool
    let importedCount: Int
    let skippedCount: Int
    let duplicateCount: Int
    let totalSize: Int64
    let errorMessage: String?
    let skipReasonCounts: [SessionImportSkipReason: Int]

    static func failure(_ message: String) -> SessionImportResult {
        SessionImportResult(
            success: false,
            importedCount: 0,
            skippedCount: 0,
            duplicateCount: 0,
            totalSize: 0,
            errorMessage: message,
            skipReasonCounts: [:]
        )
    }

    static func success(
        importedCount: Int,
        skippedCount: Int,
        duplicateCount: Int,
        totalSize: Int64,
        skipReasonCounts: [SessionImportSkipReason: Int] = [:]
    ) -> SessionImportResult {
        SessionImportResult(
            success: true,
            importedCount: importedCount,
            skippedCount: skippedCount,
            duplicateCount: duplicateCount,
            totalSize: totalSize,
            errorMessage: nil,
            skipReasonCounts: skipReasonCounts
        )
    }
}

struct SessionExportProgress {
    let message: String
    let completedCount: Int
    let totalCount: Int

    var fractionCompleted: Double {
        guard totalCount > 0 else { return 0 }
        return min(max(Double(completedCount) / Double(totalCount), 0), 1)
    }
}

// MARK: - 会话记录管理器
/// 会话记录管理器，负责会话记录的存储、读取、删除等操作
/// 使用文件系统存储，每个会话记录存储为一个独立的文件夹
class SessionRecordManager {
    
    // MARK: - 单例
    static let shared = SessionRecordManager()
    
    // MARK: - 属性
    private let fileManager = FileManager.default
    private let logger = os.Logger.sessionRecord
    private let shanghaiTimeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current

    // 元数据短时效缓存：避免短时间内多次磁盘扫描
    private var metadataCache: [SessionRecordMetadata]?
    private var metadataCacheTime: Date = .distantPast
    private static let metadataCacheTTL: TimeInterval = 2 // 缓存有效期 2 秒

    private static let legacyUnreadHistoryBackfillMakeEvent = SessionHistoryEvent(
        timestamp: ISO8601DateFormatter().date(from: "2026-03-01T20:00:00Z") ?? Date(timeIntervalSince1970: 1772395200),
        identity: "iPhone"
    )
    private static let legacyUnreadHistoryBackfillPlayEvent = SessionHistoryEvent(
        timestamp: ISO8601DateFormatter().date(from: "2026-03-02T20:30:00Z") ?? Date(timeIntervalSince1970: 1772483400),
        identity: "iPad"
    )

    private func incrementSkipReason(
        _ reason: SessionImportSkipReason,
        counts: inout [SessionImportSkipReason: Int]
    ) {
        counts[reason, default: 0] += 1
    }

    private func classifyValidationFailure(reason: String) -> SessionImportSkipReason {
        if reason.hasPrefix("完整性校验失败:") {
            return .integrityValidationFailed
        }
        if reason.contains("ID 不一致") || reason.contains("ID不一致") {
            return .manifestRecordIDMismatch
        }
        return .sessionDirectoryInvalid
    }

    private func shouldExcludeFromHome(_ metadata: SessionRecordMetadata) -> Bool {
        Self.isUnnamedSession(metadata)
    }

    /// 未命名记录不展示在首页（excludeUnnamed 过滤条件）
    private static func isUnnamedSession(_ metadata: SessionRecordMetadata) -> Bool {
        metadata.name.contains("未命名")
    }

    /// 未命名记录公开判定（播放计划资格单一来源）：首页复核与补入候选共用
    /// - Parameter metadata: 会话记录元数据
    /// - Returns: 名称含「未命名」时为 true
    static func isUnnamedRecord(_ metadata: SessionRecordMetadata) -> Bool {
        isUnnamedSession(metadata)
    }

    /// 制作完成状态公开判定（播放计划资格单一来源）：makeStatus == nil 视为旧数据已完成
    /// - Parameter metadata: 会话记录元数据
    /// - Returns: 已完成时为 true
    static func hasCompletedMakeStatus(_ metadata: SessionRecordMetadata) -> Bool {
        metadata.makeStatus == nil || metadata.makeStatus == .completed
    }
    
    /// 会话记录存储根目录（内部访问）
    var sessionsDirectory: URL {
        let documentsPath = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let sessionsPath = documentsPath.appendingPathComponent("Sessions", isDirectory: true)
        
        ensureDocumentsDirectoryVisible(documentsPath)
        
        // 确保目录存在
        if !fileManager.fileExists(atPath: sessionsPath.path) {
            do {
                try fileManager.createDirectory(at: sessionsPath, withIntermediateDirectories: true)
                
                // 设置目录属性，确保"文件"应用可以访问
                var mutablePath = sessionsPath
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = false  // 不排除备份，确保文件可见
                try? mutablePath.setResourceValues(resourceValues)
                
                logger.info("创建会话记录目录: \(sessionsPath.path)")
            } catch {
                logger.error("创建会话记录目录失败: \(error.localizedDescription)")
            }
        } else {
            // 即使目录已存在，也确保权限正确
            var mutablePath = sessionsPath
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = false
            try? mutablePath.setResourceValues(resourceValues)
        }
        
        return sessionsPath
    }
    
    /// 确保Documents目录在"文件"应用中可见
    /// 通过创建一个README文件来触发系统索引，并帮助用户了解目录结构
    private func ensureDocumentsDirectoryVisible(_ documentsPath: URL) {
        // 创建一个README文件，说明如何访问Sessions目录
        let readmeURL = documentsPath.appendingPathComponent("README.txt")
        
        if !fileManager.fileExists(atPath: readmeURL.path) {
            do {
                let readmeContent = """
                PhotoTTS 文件存储说明
                ====================
                
                此目录包含PhotoTTS应用的所有数据文件。
                
                重要目录：
                - Sessions/: 会话记录目录
                  每个会话记录存储为一个独立的文件夹，包含：
                  * metadata.json: 会话元数据
                  * record.json: 会话完整数据
                  * images/: 图片文件夹
                  * audio.*: 音频文件
                
                如何访问：
                1. 打开"文件"应用
                2. 在"浏览"标签页中，找到"我的iPhone"
                3. 点击"PhotoTTS"应用
                4. 即可查看和管理所有会话记录文件
                
                注意：您可以直接在"文件"应用中查看、复制或删除这些文件。
                """
                try readmeContent.write(to: readmeURL, atomically: true, encoding: .utf8)
                
                // 设置文件属性
                var mutableReadme = readmeURL
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = false
                try? mutableReadme.setResourceValues(resourceValues)
                
                logger.info("创建Documents目录README文件，确保在'文件'应用中可见")
            } catch {
                logger.warning("创建README文件失败: \(error.localizedDescription)")
            }
        }
    }
    
    // MARK: - 初始化
    private init() {
        logger.info("会话记录管理器初始化，存储目录: \(self.sessionsDirectory.path)")
    }

    // MARK: - 一次性清理任务

    /// 清理本地存量记录中的完整性校验文件；该文件仅用于导入、接收时校验导出包/传输快照的完整性。
    func purgeLocalSessionIntegrityIfNeeded() {
        let key = "PhotoTTS.LocalSessionIntegrityPurgeV1Completed"
        guard !UserDefaults.standard.bool(forKey: key) else {
            logger.info("本地完整性校验文件清理已执行过，跳过")
            return
        }

        let result = purgeLocalSessionIntegrityForAllSessions()
        UserDefaults.standard.set(true, forKey: key)
        logger.info("本地完整性校验文件清理完成: 清理=\(result.updated), 跳过=\(result.skipped)")
    }

    @discardableResult
    func purgeLocalSessionIntegrityForAllSessions() -> (updated: Int, skipped: Int) {
        var updated = 0
        var skipped = 0

        guard let contents = try? fileManager.contentsOfDirectory(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            logger.error("本地完整性校验文件清理失败: 无法读取 Sessions 目录")
            return (0, 0)
        }

        for sessionDir in contents {
            guard (try? sessionDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }

            let sessionId = sessionDir.lastPathComponent
            if isBundledDefaultSession(sessionId) {
                skipped += 1
                continue
            }

            if removeLocalIntegrityManifestIfExists(sessionDir: sessionDir) {
                updated += 1
                let size = calculateDirectorySize(sessionDir)
                updateStorageSizeInFiles(sessionDir: sessionDir, size: size)
            } else {
                skipped += 1
            }
        }

        return (updated, skipped)
    }

    /// 一次性补齐 2026-03-02 及更早未读绘本的 history.json
    /// 条件：仅处理未读会话（playEvents 为空），按需补齐 makeEvents / playEvents，避免覆盖已有事件
    func backfillLegacyUnreadHistoryIfNeeded() {
        let key = "PhotoTTS.LegacyUnreadHistoryBackfillV1Completed"
        guard !UserDefaults.standard.bool(forKey: key) else {
            logger.info("未读绘本 history 补数已执行过，跳过")
            return
        }

        let result = backfillLegacyUnreadHistory()
        UserDefaults.standard.set(true, forKey: key)
        logger.info("未读绘本 history 补数完成: 补齐=\(result.updated), 跳过=\(result.skipped)")
    }

    /// 为 2026-03-02 及更早的未读绘本补齐 history.json
    @discardableResult
    func backfillLegacyUnreadHistory() -> (updated: Int, skipped: Int) {
        let allMetadata = getAllSessionMetadata(caller: "未读绘本-history-补数")
        var updated = 0
        var skipped = 0

        for metadata in allMetadata {
            if isBundledDefaultSession(metadata.id) {
                skipped += 1
                continue
            }

            if metadata.makeStatus == .making || metadata.makeStatus == .incomplete {
                skipped += 1
                continue
            }

            guard isLegacyUnreadBackfillTarget(metadata) else {
                skipped += 1
                continue
            }

            var history = loadSessionHistory(sessionId: metadata.id)
            guard history.playEvents.isEmpty else {
                skipped += 1
                continue
            }

            var changed = false
            if history.makeEvents.isEmpty {
                history.makeEvents = [Self.legacyUnreadHistoryBackfillMakeEvent]
                changed = true
            }
            if history.playEvents.isEmpty {
                history.playEvents = [Self.legacyUnreadHistoryBackfillPlayEvent]
                changed = true
            }

            if changed {
                saveSessionHistory(sessionId: metadata.id, history: history)
                updated += 1
            } else {
                skipped += 1
            }
        }

        return (updated, skipped)
    }

    private func isLegacyUnreadBackfillTarget(_ metadata: SessionRecordMetadata) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = shanghaiTimeZone

        let sessionDay = calendar.startOfDay(for: metadata.namePrefixDate)
        guard let cutoffDay = calendar.date(from: DateComponents(year: 2026, month: 3, day: 2)) else {
            return false
        }
        return sessionDay <= cutoffDay
    }

    func verifySessionIntegrity(sessionId: String) -> Bool {
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        return verifySessionIntegrity(sessionDir: sessionDir)
    }

    private func verifySessionIntegrity(sessionDir: URL) -> Bool {
        if case .valid = verifySessionIntegrityDetailed(sessionDir: sessionDir) {
            return true
        }
        return false
    }

    private func verifySessionIntegrityDetailed(sessionDir: URL) -> SessionIntegrityVerificationResult {
        let manifestURL = sessionDir.appendingPathComponent(Self.integrityFileName)
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            return .invalid(reason: "缺少 \(Self.integrityFileName)")
        }
        guard let data = try? Data(contentsOf: manifestURL) else {
            return .invalid(reason: "读取 \(Self.integrityFileName) 失败")
        }
        guard let manifest = try? integrityDecoder.decode(SessionIntegrityManifest.self, from: data) else {
            return .invalid(reason: "解析 \(Self.integrityFileName) 失败")
        }

        let actualFiles = listFilesForIntegrity(in: sessionDir)
        let actualPaths = Set(actualFiles.map { relativePath(for: $0, under: sessionDir) })
        let manifestPaths = Set(manifest.files.map { normalizedIntegrityEntryPath($0.path, in: sessionDir) })
        guard actualPaths == manifestPaths else {
            let missingPaths = manifestPaths.subtracting(actualPaths).sorted()
            let unexpectedPaths = actualPaths.subtracting(manifestPaths).sorted()
            if let missingPath = missingPaths.first {
                return .invalid(reason: "完整性清单中的文件缺失: \(missingPath)")
            }
            if let unexpectedPath = unexpectedPaths.first {
                return .invalid(reason: "发现未记录到完整性清单的文件: \(unexpectedPath)")
            }
            return .invalid(reason: "完整性清单文件列表不一致")
        }

        for entry in manifest.files {
            let fileURL = resolvedIntegrityEntryURL(for: entry.path, in: sessionDir)
            guard fileManager.fileExists(atPath: fileURL.path) else {
                return .invalid(reason: "完整性清单中的文件缺失: \(entry.path)")
            }
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]) else {
                return .invalid(reason: "读取文件大小失败: \(entry.path)")
            }
            let actualSize = Int64(values.fileSize ?? -1)
            guard actualSize == entry.size else {
                return .invalid(reason: "文件大小不匹配: \(entry.path), expected=\(entry.size), actual=\(actualSize)")
            }
            guard let md5 = try? md5Hex(for: fileURL) else {
                return .invalid(reason: "计算文件 MD5 失败: \(entry.path)")
            }
            guard md5 == entry.md5 else {
                return .invalid(reason: "文件 MD5 不匹配: \(entry.path), expected=\(entry.md5), actual=\(md5)")
            }
        }

        return .valid
    }

    private func resolvedIntegrityEntryURL(for entryPath: String, in sessionDir: URL) -> URL {
        let normalizedPath = normalizedIntegrityEntryPath(entryPath, in: sessionDir)
        let directURL = sessionDir.appendingPathComponent(normalizedPath)
        guard !fileManager.fileExists(atPath: directURL.path) else {
            return directURL
        }
        return directURL
    }

    private func normalizedIntegrityEntryPath(_ entryPath: String, in sessionDir: URL) -> String {
        let directURL = sessionDir.appendingPathComponent(entryPath)
        if fileManager.fileExists(atPath: directURL.path) {
            return entryPath
        }

        // 兼容旧/错误的导出清单：图片条目可能遗漏了 images/ 前缀，
        // 实际文件仍然位于 images/image_*.jpg。
        if !entryPath.contains("/") {
            let imagesURL = sessionDir
                .appendingPathComponent("images", isDirectory: true)
                .appendingPathComponent(entryPath)
            if fileManager.fileExists(atPath: imagesURL.path) {
                return "images/\(entryPath)"
            }
        }

        return entryPath
    }

    private func writeSessionIntegrityManifest(sessionDir: URL, changedPaths: Set<String>? = nil) {
        guard fileManager.fileExists(atPath: sessionDir.path) else { return }

        let allFiles = listFilesForIntegrity(in: sessionDir)
        let allRelativePaths = Set(allFiles.map { relativePath(for: $0, under: sessionDir) })
        let manifestURL = sessionDir.appendingPathComponent(Self.integrityFileName)
        let existingManifest: SessionIntegrityManifest? = {
            guard fileManager.fileExists(atPath: manifestURL.path),
                  let data = try? Data(contentsOf: manifestURL) else {
                return nil
            }
            return try? integrityDecoder.decode(SessionIntegrityManifest.self, from: data)
        }()

        do {
            let existingEntries = Dictionary(uniqueKeysWithValues: (existingManifest?.files ?? []).map { ($0.path, $0) })
            let normalizedChangedPaths = changedPaths?.intersection(allRelativePaths)
            let shouldRebuildAll = normalizedChangedPaths == nil || existingManifest == nil

            let entries = try allFiles.map { fileURL -> SessionIntegrityEntry in
                let path = relativePath(for: fileURL, under: sessionDir)
                if !shouldRebuildAll,
                   let normalizedChangedPaths,
                   !normalizedChangedPaths.contains(path),
                   let existing = existingEntries[path] {
                    return existing
                }

                let size = Int64((try fileURL.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
                return SessionIntegrityEntry(
                    path: path,
                    md5: try md5Hex(for: fileURL),
                    size: size
                )
            }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

            let manifest = SessionIntegrityManifest(version: 1, generatedAt: Date(), files: entries)
            let data = try integrityEncoder.encode(manifest)
            try data.write(to: manifestURL, options: .atomic)

            var mutableManifestURL = manifestURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = false
            try? mutableManifestURL.setResourceValues(values)
        } catch {
            logger.error("写入完整性校验文件失败: session=\(sessionDir.lastPathComponent), error=\(error.localizedDescription)")
        }
    }

    @discardableResult
    private func writeSessionIntegrityManifest(sessionDir: URL, entries: [SessionIntegrityEntry]) throws -> Int64 {
        let manifestURL = sessionDir.appendingPathComponent(Self.integrityFileName)
        let manifest = SessionIntegrityManifest(version: 1, generatedAt: Date(), files: entries)
        let data = try integrityEncoder.encode(manifest)
        try data.write(to: manifestURL, options: .atomic)

        var mutableManifestURL = manifestURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try? mutableManifestURL.setResourceValues(values)

        let fileSize = try manifestURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? data.count
        return Int64(fileSize)
    }

    private func copySessionSnapshotForExport(
        from sourceSessionDir: URL,
        to targetSessionDir: URL,
        historyMode: ExportHistoryMode
    ) throws -> Int64 {
        try fileManager.createDirectory(at: targetSessionDir, withIntermediateDirectories: true)

        var manifestEntries: [SessionIntegrityEntry] = []
        var totalSize: Int64 = 0
        try copySessionSnapshotContentsForExport(
            from: sourceSessionDir,
            to: targetSessionDir,
            rootSourceDir: sourceSessionDir,
            rootTargetDir: targetSessionDir,
            historyMode: historyMode,
            manifestEntries: &manifestEntries,
            totalSize: &totalSize
        )

        manifestEntries.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        totalSize += try writeSessionIntegrityManifest(sessionDir: targetSessionDir, entries: manifestEntries)
        return totalSize
    }

    private func copySessionSnapshotContentsForExport(
        from currentSourceDir: URL,
        to currentTargetDir: URL,
        rootSourceDir: URL,
        rootTargetDir: URL,
        historyMode: ExportHistoryMode,
        manifestEntries: inout [SessionIntegrityEntry],
        totalSize: inout Int64
    ) throws {
        let childURLs = try fileManager.contentsOfDirectory(
            at: currentSourceDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        for childURL in childURLs.sorted(by: {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }) {
            let relativePath = relativePath(for: childURL, under: rootSourceDir)
            if relativePath == Self.integrityFileName {
                continue
            }

            let isDirectory = (try childURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let targetURL = currentTargetDir.appendingPathComponent(childURL.lastPathComponent, isDirectory: isDirectory)

            if isDirectory {
                try fileManager.createDirectory(at: targetURL, withIntermediateDirectories: true)
                try copySessionSnapshotContentsForExport(
                    from: childURL,
                    to: targetURL,
                    rootSourceDir: rootSourceDir,
                    rootTargetDir: rootTargetDir,
                    historyMode: historyMode,
                    manifestEntries: &manifestEntries,
                    totalSize: &totalSize
                )
                continue
            }

            try fileManager.copyItem(at: childURL, to: targetURL)

            if relativePath == Self.historyFileName {
                try sanitizeExportedHistory(in: rootTargetDir, mode: historyMode)
            }

            // 完整性清单必须以导出快照中的实际文件为准，而不是源目录文件。
            // 这样即使源目录稍后发生异步回写，导出包仍然能保持自洽。
            let fileSize = Int64((try targetURL.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
            manifestEntries.append(
                SessionIntegrityEntry(
                    path: relativePath,
                    md5: try md5Hex(for: targetURL),
                    size: fileSize
                )
            )
            totalSize += fileSize
        }
    }

    private func listFilesForIntegrity(in sessionDir: URL) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: sessionDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var files: [URL] = []
        for case let fileURL as URL in enumerator {
            guard (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false,
                  fileURL.lastPathComponent != Self.integrityFileName else {
                continue
            }
            files.append(fileURL)
        }

        return files.sorted {
            relativePath(for: $0, under: sessionDir)
                .localizedStandardCompare(relativePath(for: $1, under: sessionDir)) == .orderedAscending
        }
    }

    private func relativePath(for fileURL: URL, under rootURL: URL) -> String {
        // 标准化路径，消除 iOS 上 /var 与 /private/var 符号链接差异
        let filePath = fileURL.standardizedFileURL.path
        let rootPath = rootURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return fileURL.lastPathComponent
    }

    @discardableResult
    private func removeLocalIntegrityManifestIfExists(sessionDir: URL) -> Bool {
        let manifestURL = sessionDir.appendingPathComponent(Self.integrityFileName)
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            return false
        }

        do {
            try fileManager.removeItem(at: manifestURL)
            logger.info("已移除本地完整性校验文件: session=\(sessionDir.lastPathComponent)")
            return true
        } catch {
            logger.error("移除本地完整性校验文件失败: session=\(sessionDir.lastPathComponent), error=\(error.localizedDescription)")
            return false
        }
    }

    private func md5Hex(for fileURL: URL) throws -> String {
        let data = try Data(contentsOf: fileURL)
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
    
    // MARK: - 保存会话记录
    
    /// 保存会话记录
    /// - Parameters:
    ///   - record: 会话记录
    /// - Returns: 保存结果，包含是否成功和存储大小（字节）
    func saveSession(_ record: SessionRecord) -> (success: Bool, size: Int64?) {
        let sessionDir = sessionsDirectory.appendingPathComponent(record.id, isDirectory: true)
        
        do {
            // 创建会话目录
            if !fileManager.fileExists(atPath: sessionDir.path) {
                try fileManager.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            }
            
            // 保存元数据JSON文件
            let metadata = SessionRecordMetadata(from: record)
            let metadataData = try JSONEncoder().encode(metadata)
            let metadataURL = sessionDir.appendingPathComponent("metadata.json")
            try metadataData.write(to: metadataURL)
            
            // 保存完整记录JSON文件
            let recordData = try JSONEncoder().encode(record)
            let recordURL = sessionDir.appendingPathComponent("record.json")
            try recordData.write(to: recordURL)
            
            // 保存图片文件(先创建目录再保存每张图片)
            let imagesDir = sessionDir.appendingPathComponent("images", isDirectory: true)
            if !fileManager.fileExists(atPath: imagesDir.path) {
                try fileManager.createDirectory(at: imagesDir, withIntermediateDirectories: true)
            }
            
            var mutableImagesDir = imagesDir
            var imagesDirResourceValues = URLResourceValues()
            imagesDirResourceValues.isExcludedFromBackup = false
            try? mutableImagesDir.setResourceValues(imagesDirResourceValues)
            
            // 逐张图片写入
            let saveMaxPixel = Int(Constants.ImageDisplay.saveImageMaxPixel)
            for (index, base64String) in record.imageDataList.enumerated() {
                guard let imageData = Data(base64Encoded: base64String),
                      let image = UIImage(data: imageData) else { continue }
                let imageToSave = Self.downsampleImageToMaxPixel(image, maxPixelLength: saveMaxPixel) ?? image
                guard let jpegData = imageToSave.jpegData(compressionQuality: 1.0) else { continue }
                let imageURL = imagesDir.appendingPathComponent("image_\(index).jpg")
                try jpegData.write(to: imageURL)
                var mutableImageURL = imageURL
                var imageResourceValues = URLResourceValues()
                imageResourceValues.isExcludedFromBackup = false
                try? mutableImageURL.setResourceValues(imageResourceValues)
            }
            
            // 保存音频文件
            if !record.audioSegments.isEmpty {
                for (index, segment) in record.audioSegments.enumerated() {
                    guard let audioData = segment.audioData else { continue }
                    let fileIndex = segment.sequenceNumber > 0 ? segment.sequenceNumber : (index + 1)
                    let audioURL = sessionDir.appendingPathComponent("audio_\(fileIndex).\(segment.format)")
                    try audioData.write(to: audioURL)
                    var mutableAudioURL = audioURL
                    var audioResourceValues = URLResourceValues()
                    audioResourceValues.isExcludedFromBackup = false
                    try? mutableAudioURL.setResourceValues(audioResourceValues)
                }
            } else if let audioData = record.getAudioData() {
                let audioURL = sessionDir.appendingPathComponent("audio.\(record.audioFormat)")
                try audioData.write(to: audioURL)

                // 设置音频文件属性
                var mutableAudioURL = audioURL
                var audioResourceValues = URLResourceValues()
                audioResourceValues.isExcludedFromBackup = false
                try? mutableAudioURL.setResourceValues(audioResourceValues)
            }
            
            // 预生成头像：仅在 avatar.jpg 不存在时写入，避免覆盖用户自定义裁剪的头像
            let avatarURL = sessionDir.appendingPathComponent(Self.avatarFileName)
            if !fileManager.fileExists(atPath: avatarURL.path), record.totalImageCount > 0 {
                let avatarIndex = min(max(0, record.avatarImageIndex), record.totalImageCount - 1)
                writeAvatarImage(sessionDir: sessionDir, imagesDir: imagesDir, avatarImageIndex: avatarIndex)
            }
            
            // 设置JSON文件属性
            var mutableMetadataURL = metadataURL
            var metadataResourceValues = URLResourceValues()
            metadataResourceValues.isExcludedFromBackup = false
            try? mutableMetadataURL.setResourceValues(metadataResourceValues)
            
            var mutableRecordURL = recordURL
            var recordResourceValues = URLResourceValues()
            recordResourceValues.isExcludedFromBackup = false
            try? mutableRecordURL.setResourceValues(recordResourceValues)
            
            // 设置会话目录属性，确保"文件"应用可以访问
            var mutableSessionDir = sessionDir
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = false  // 不排除备份，确保文件可见
            try? mutableSessionDir.setResourceValues(resourceValues)
            
            // 创建README文件
            let readmeURL = sessionDir.appendingPathComponent("README.txt")
            let readmeContent = """
            会话记录目录说明
            ================
            
            此目录包含一个会话记录的完整数据：
            
            文件结构：
            - metadata.json: 会话记录的元数据（名称、时间、统计信息等）
            - record.json: 完整的会话记录数据（文本、音频信息等，图片数据已单独存储）
            - images/: 图片文件夹
              - image_0.jpg: 第一张图片
              - image_1.jpg: 第二张图片
              - ...
            - audio.<格式>: 生成的音频文件（mp3或wav，取决于TTS供应商）
            
            您可以通过"文件"应用查看和管理这些文件。
            """
            try? readmeContent.write(to: readmeURL, atomically: true, encoding: .utf8)
            
            // 设置README文件属性
            var mutableReadmeURL = readmeURL
            var readmeResourceValues = URLResourceValues()
            readmeResourceValues.isExcludedFromBackup = false
            try? mutableReadmeURL.setResourceValues(readmeResourceValues)
            
            // 计算存储大小
            let storageSize = calculateDirectorySize(sessionDir)
            let formattedSize = formatStorageSize(storageSize)
            let updatedMetadata = metadata.withStorageSize(storageSize)
            let updatedMetadataData = try JSONEncoder().encode(updatedMetadata)
            try updatedMetadataData.write(to: metadataURL)
            let updatedRecord = record.withStorageSize(storageSize)
            let updatedRecordData = try JSONEncoder().encode(updatedRecord)
            try updatedRecordData.write(to: recordURL)
            
            invalidateMetadataCache()
            logger.info("会话记录保存成功: \(record.name)")
            logger.info("会话记录路径: \(sessionDir.path)，可在'文件'应用中访问")
            logger.info("存储空间: \(formattedSize) (\(storageSize) 字节)")

            _ = removeLocalIntegrityManifestIfExists(sessionDir: sessionDir)
            
            return (true, storageSize)
            
        } catch {
            logger.error("保存会话记录失败: \(error.localizedDescription)")
            return (false, nil)
        }
    }
    
    /// 格式化存储大小（字节转换为可读格式）
    /// - Parameter bytes: 字节数
    /// - Returns: 格式化后的字符串
    private func formatStorageSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
    
    // MARK: - 读取会话记录
    
    /// 获取所有会话记录的元数据列表（按时间倒序）
    /// - Returns: 会话记录元数据数组
    /// 清除元数据缓存（会话增删改后调用）
    func invalidateMetadataCache() {
        metadataCache = nil
    }

    /// 共用磁盘元数据读取：枚举会话目录并解码 metadata.json，损坏文件跳过
    /// 不含缓存、过滤与排序，供 getAllSessionMetadata 与 loadPlayPlanMetadata 共用；
    /// 目录读取失败记录日志，列表为空时回退内置默认会话
    private func readDiskMetadataListWithFallback() -> [SessionRecordMetadata] {
        var metadataList: [SessionRecordMetadata] = []

        do {
            let contents = try fileManager.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [])

            for url in contents {
                guard let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey]),
                      resourceValues.isDirectory == true else {
                    continue
                }

                let metadataURL = url.appendingPathComponent("metadata.json")
                if fileManager.fileExists(atPath: metadataURL.path) {
                    if let data = try? Data(contentsOf: metadataURL),
                       let metadata = try? JSONDecoder().decode(SessionRecordMetadata.self, from: data) {
                        metadataList.append(metadata)
                    }
                }
            }
        } catch {
            logger.error("读取会话记录列表失败: \(error.localizedDescription)")
        }

        // 用户无记录时，展示内置默认会话
        if metadataList.isEmpty, let bundledMetadata = loadBundledDefaultSessionMetadata() {
            metadataList.append(bundledMetadata)
            logger.info("用户无记录，展示内置默认会话")
        }

        return metadataList
    }

    func getAllSessionMetadata(
        sortMode: HomeSessionSortMode = .list,
        excludeUnnamed: Bool = false,
        caller: String = "",
        forceRefresh: Bool = false
    ) -> [SessionRecordMetadata] {
        // 短时效缓存命中则直接返回，避免重复磁盘扫描
        if !forceRefresh,
           let cached = metadataCache,
           Date().timeIntervalSince(metadataCacheTime) < Self.metadataCacheTTL {
            return Self.sortSessionMetadata(cached, by: sortMode)
        }

        var metadataList = readDiskMetadataListWithFallback()

        let callerTag = caller.isEmpty ? "" : " (caller=\(caller))"
        logger.info("加载了 \(metadataList.count) 条会话记录元数据\(callerTag)")

        if excludeUnnamed {
            metadataList.removeAll(where: shouldExcludeFromHome)
        }

        // 写入短时效缓存
        metadataCache = metadataList
        metadataCacheTime = Date()

        return Self.sortSessionMetadata(metadataList, by: sortMode)
    }

    /// 读取设备上全部会话元数据的后台快照（播放计划专用入口）
    /// 直接读取磁盘 .list 元数据，不经过首页筛选，也不读写短时效 metadataCache；
    /// 保留内置默认记录回退与现有排序，资格过滤由消费方在拿到快照后明确执行
    /// - Parameter caller: 调用方标识，用于日志
    /// - Returns: 会话记录元数据数组（按 .list 排序）
    func loadPlayPlanMetadata(caller: String) -> [SessionRecordMetadata] {
        let metadataList = readDiskMetadataListWithFallback()

        let callerTag = caller.isEmpty ? "" : " (caller=\(caller))"
        logger.info("播放计划元数据快照: \(metadataList.count) 条\(callerTag)")

        return Self.sortSessionMetadata(metadataList, by: .list)
    }

    /// 播放计划展示数据按需加载：仅读取指定成员 ID 的会话元数据与播放统计（同步方法）
    /// 快照成员体量有限（组数与 N 均有上限），逐会话直读盘可在主线程同步完成，
    /// 供页面消除懒加载空白；全库扫描路径保留给生成/重选/首页派生（后台线程）
    /// - Parameter memberIds: 成员来源 ID（内部按 ID 去重）
    /// - Returns: 元数据映射与播放统计映射；元数据缺失或损坏的 ID 不在映射中（可用性按已删除处理）
    func loadPlayPlanMemberDisplayData(
        memberIds: [String]
    ) -> (metadataMap: [String: SessionRecordMetadata], statsMap: [String: PlayStatInfo]) {
        var metadataMap: [String: SessionRecordMetadata] = [:]
        var seenIds = Set<String>()
        for id in memberIds where !seenIds.contains(id) {
            seenIds.insert(id)
            let metadataURL = sessionsDirectory
                .appendingPathComponent(id, isDirectory: true)
                .appendingPathComponent("metadata.json")
            guard let data = try? Data(contentsOf: metadataURL),
                  let metadata = try? JSONDecoder().decode(SessionRecordMetadata.self, from: data) else {
                continue
            }
            metadataMap[id] = metadata
        }
        let statsMap = loadPlayStats(sessionIds: Array(metadataMap.keys))
        return (metadataMap, statsMap)
    }
    
    /// 查询会话记录元数据（支持搜索过滤）
    /// - Parameters:
    ///   - searchKeyword: 搜索关键词（按名称模糊匹配，空字符串表示不过滤）
    ///   - seriesFilter: 系列筛选（按系列名精确匹配，nil 表示不过滤）
    ///   - readStatusFilter: 阅读状态筛选（按播放历史判断，nil 表示不过滤）
    ///   - completedOnly: 是否仅保留已完成记录
    ///   - sortMode: 首页排序模式
    ///   - now: 当前时间基准（用于最近制作等时间筛选，测试可注入固定值）
    ///   - caller: 调用方标识，用于日志
    /// - Returns: 匹配的元数据列表
    func getFilteredSessionMetadata(
        searchKeyword: String = "",
        seriesFilter: String? = nil,
        readStatusFilter: SessionReadStatusFilter? = nil,
        completedOnly: Bool = false,
        excludeUnnamed: Bool = false,
        sortMode: HomeSessionSortMode = .list,
        now: Date = Date(),
        caller: String = ""
    ) -> [SessionRecordMetadata] {
        let metadataList = Self.readSessionMetadataList(
            from: sessionsDirectory,
            defaultMetadataProvider: loadBundledDefaultSessionMetadata
        )

        let filteredList = Self.filterSessionMetadata(
            metadataList,
            searchKeyword: searchKeyword,
            seriesFilter: seriesFilter,
            readStatusFilter: readStatusFilter,
            completedOnly: completedOnly,
            excludeUnnamed: excludeUnnamed,
            now: now,
            playedSessionIdsProvider: { sessionIds in
                Set(loadPlayStats(sessionIds: sessionIds).keys)
            }
        )

        let callerTag = caller.isEmpty ? "" : " (caller=\(caller))"
        logger.info("筛选了 \(filteredList.count) 条会话记录元数据\(callerTag)")

        return Self.sortSessionMetadata(filteredList, by: sortMode)
    }

    // MARK: - 可测试的内部拆分实现（供单元测试注入目录与依赖）

    /// 隔离读取：从指定目录枚举会话目录并解码 metadata.json，损坏文件跳过
    /// 目录读取失败时记录日志并返回空数组（不触发默认会话回退）；列表为空时追加 defaultMetadataProvider 的内置默认会话
    static func readSessionMetadataList(
        from sessionsDirectory: URL,
        defaultMetadataProvider: () -> SessionRecordMetadata?
    ) -> [SessionRecordMetadata] {
        let fileManager = FileManager.default
        var metadataList: [SessionRecordMetadata] = []

        do {
            let contents = try fileManager.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [])

            for url in contents {
                guard let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey]),
                      resourceValues.isDirectory == true else {
                    continue
                }

                let metadataURL = url.appendingPathComponent("metadata.json")
                if fileManager.fileExists(atPath: metadataURL.path) {
                    if let data = try? Data(contentsOf: metadataURL),
                       let metadata = try? JSONDecoder().decode(SessionRecordMetadata.self, from: data) {
                        metadataList.append(metadata)
                    }
                }
            }
        } catch {
            os.Logger.sessionRecord.error("读取会话记录列表失败: \(error.localizedDescription)")
            return []
        }

        // 用户无记录时，展示内置默认会话
        if metadataList.isEmpty, let bundledMetadata = defaultMetadataProvider() {
            metadataList.append(bundledMetadata)
        }

        return metadataList
    }

    /// 共享过滤：按 excludeUnnamed -> 搜索关键词 -> 系列 -> 阅读状态 -> 完成状态 顺序过滤
    /// readStatusFilter 为 nil 时不调用 playedSessionIdsProvider；hasPlayed = 已播放集合包含该 id
    static func filterSessionMetadata(
        _ metadataList: [SessionRecordMetadata],
        searchKeyword: String,
        seriesFilter: String?,
        readStatusFilter: SessionReadStatusFilter?,
        completedOnly: Bool,
        excludeUnnamed: Bool,
        now: Date,
        playedSessionIdsProvider: ([String]) -> Set<String>
    ) -> [SessionRecordMetadata] {
        var resultList = metadataList

        if excludeUnnamed {
            resultList.removeAll(where: isUnnamedSession)
        }

        // 按搜索关键词过滤
        let trimmed = searchKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            resultList = resultList.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
        }

        // 按系列筛选
        if let seriesFilter = seriesFilter, !seriesFilter.isEmpty {
            resultList = resultList.filter { $0.seriesName == seriesFilter }
        }

        if let readStatusFilter {
            switch readStatusFilter {
            case .read, .unread:
                let playedSessionIds = playedSessionIdsProvider(resultList.map(\.id))
                resultList = resultList.filter { metadata in
                    let hasPlayed = playedSessionIds.contains(metadata.id)
                    return readStatusFilter == .read ? hasPlayed : !hasPlayed
                }
            case .recentMade:
                // 最近制作按时间窗口过滤，不依赖播放历史
                resultList = resultList.filter { isRecentlyMade($0, now: now) }
            }
        }

        // 仅保留已完成记录（首页不展示制作中和未完成记录）
        if completedOnly {
            resultList = resultList.filter { $0.makeStatus == nil || $0.makeStatus == .completed }
        }

        return resultList
    }

    /// 最近制作判定：非内置默认会话，且制作时间在 [now - recentMakeWindow, now] 窗口内
    static func isRecentlyMade(_ metadata: SessionRecordMetadata, now: Date) -> Bool {
        metadata.id != Constants.DefaultSession.id
            && metadata.createdAt >= now.addingTimeInterval(-Constants.SessionFilter.recentMakeWindow)
            && metadata.createdAt <= now
    }

    /// 共享分页切片：页码从 1 开始，越界返回空页
    static func paginateSessionMetadata(
        _ metadataList: [SessionRecordMetadata],
        page: Int,
        pageSize: Int
    ) -> (items: [SessionRecordMetadata], totalCount: Int) {
        let totalCount = metadataList.count

        let safePage = max(1, page)
        let startIndex = (safePage - 1) * pageSize
        guard startIndex < totalCount else {
            return ([], totalCount)
        }
        let endIndex = min(startIndex + pageSize, totalCount)
        return (Array(metadataList[startIndex..<endIndex]), totalCount)
    }

    /// 分页查询会话记录元数据（支持搜索过滤）
    /// - Parameters:
    ///   - page: 页码（从 1 开始）
    ///   - pageSize: 每页条数
    ///   - searchKeyword: 搜索关键词（按名称模糊匹配，空字符串表示不过滤）
    ///   - seriesFilter: 系列筛选（按系列名精确匹配，nil 表示不过滤）
    ///   - readStatusFilter: 阅读状态筛选（按播放历史判断，nil 表示不过滤）
    ///   - sortMode: 首页排序模式
    ///   - now: 当前时间基准（透传给 getFilteredSessionMetadata，用于最近制作等时间筛选）
    ///   - caller: 调用方标识，用于日志
    /// - Returns: 当前页的元数据列表 + 匹配总数
    func getSessionMetadataPage(
        page: Int,
        pageSize: Int,
        searchKeyword: String = "",
        seriesFilter: String? = nil,
        readStatusFilter: SessionReadStatusFilter? = nil,
        completedOnly: Bool = false,
        excludeUnnamed: Bool = false,
        sortMode: HomeSessionSortMode = .list,
        now: Date = Date(),
        caller: String = ""
    ) -> (items: [SessionRecordMetadata], totalCount: Int) {
        let metadataList = getFilteredSessionMetadata(
            searchKeyword: searchKeyword,
            seriesFilter: seriesFilter,
            readStatusFilter: readStatusFilter,
            completedOnly: completedOnly,
            excludeUnnamed: excludeUnnamed,
            sortMode: sortMode,
            now: now,
            caller: caller
        )
        
        // 计算分页切片
        let paged = Self.paginateSessionMetadata(metadataList, page: page, pageSize: pageSize)

        return (paged.items, paged.totalCount)
    }

    static func sortSessionMetadata(_ items: [SessionRecordMetadata], by mode: HomeSessionSortMode) -> [SessionRecordMetadata] {
        items.sorted { lhs, rhs in
            switch mode {
            case .list:
                return compareMetadata(lhs, rhs, primary: \.namePrefixDate, secondary: \.seriesName)
            case .series:
                return compareMetadata(lhs, rhs, primary: \.seriesName, secondary: \.namePrefixDate)
            }
        }
    }

    /// .list 模式的基准比较（primary 倒序，secondary 与名称升序），快照组内成员排序复用
    private static func compareMetadata(
        _ lhs: SessionRecordMetadata,
        _ rhs: SessionRecordMetadata,
        primary: KeyPath<SessionRecordMetadata, Date>,
        secondary: KeyPath<SessionRecordMetadata, String>
    ) -> Bool {
        let lhsPrimary = lhs[keyPath: primary]
        let rhsPrimary = rhs[keyPath: primary]
        if lhsPrimary != rhsPrimary {
            return lhsPrimary > rhsPrimary
        }

        let lhsSecondary = lhs[keyPath: secondary]
        let rhsSecondary = rhs[keyPath: secondary]
        if lhsSecondary != rhsSecondary {
            return compareDisplayString(lhsSecondary, rhsSecondary)
        }

        return compareDisplayString(lhs.name, rhs.name)
    }

    private static func compareMetadata(
        _ lhs: SessionRecordMetadata,
        _ rhs: SessionRecordMetadata,
        primary: KeyPath<SessionRecordMetadata, String>,
        secondary: KeyPath<SessionRecordMetadata, Date>
    ) -> Bool {
        let lhsPrimary = lhs[keyPath: primary]
        let rhsPrimary = rhs[keyPath: primary]
        if lhsPrimary != rhsPrimary {
            if lhsPrimary == Constants.GroupDisplay.uncategorizedLabel { return false }
            if rhsPrimary == Constants.GroupDisplay.uncategorizedLabel { return true }
            return compareDisplayString(lhsPrimary, rhsPrimary)
        }

        let lhsSecondary = lhs[keyPath: secondary]
        let rhsSecondary = rhs[keyPath: secondary]
        if lhsSecondary != rhsSecondary {
            return lhsSecondary > rhsSecondary
        }

        return compareDisplayString(lhs.name, rhs.name)
    }

    private static func compareDisplayString(_ lhs: String, _ rhs: String) -> Bool {
        lhs.localizedStandardCompare(rhs) == .orderedAscending
    }
    
    /// 根据ID加载完整的会话记录
    /// - Parameter id: 会话记录ID
    /// - Returns: 会话记录，如果不存在则返回nil
    func loadSession(id: String) -> SessionRecord? {
        // 内置默认会话从 Bundle 加载
        if isBundledDefaultSession(id) {
            return loadBundledDefaultSession()
        }
        
        let sessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        let recordURL = sessionDir.appendingPathComponent("record.json")
        
        guard fileManager.fileExists(atPath: recordURL.path) else {
            logger.warning("会话记录不存在，ID: \(id)")
            return nil
        }
        
        do {
            let data = try Data(contentsOf: recordURL)
            let record = try JSONDecoder().decode(SessionRecord.self, from: data)
            
            // 加载音频
            let loadedSegments = loadAudioSegments(sessionDir: sessionDir, record: record)
            let audioURL = sessionDir.appendingPathComponent("audio.\(record.audioFormat)")
            let audioData: Data = (try? Data(contentsOf: audioURL)) ?? loadedSegments.first?.audioData ?? record.getAudioData() ?? Data()

            // 不预加载图片，避免大会话占用内存被系统杀进程；播放/查看时按需通过 loadImage(sessionId:index:) 加载
            let resultRecord = SessionRecord(
                id: record.id,
                name: record.name,
                createdAt: record.createdAt,
                updatedAt: record.updatedAt,
                imageDataList: record.imageDataList,
                ocrText: record.ocrText,
                ocrTextSegments: record.ocrTextSegments,
                audioDataBase64: audioData.base64EncodedString(),
                audioFormat: record.audioFormat,
                audioSegments: loadedSegments,
                audioDuration: record.audioDuration,
                ocrDuration: record.ocrDuration,
                llmDuration: record.llmDuration,
                ttsDuration: record.ttsDuration,
                validImageCount: record.validImageCount,
                totalImageCount: record.totalImageCount,
                textLength: record.textLength,
                audioSize: audioData.count,
                voiceSettings: record.voiceSettings,
                avatarImageIndex: record.avatarImageIndex,
                storageSize: record.storageSize,
                makeStatus: record.makeStatus,
                storyHighlights: record.storyHighlights,
                hasVirtualPage: record.hasVirtualPage,
                animationStyle: record.animationStyle,
                coverImagePath: record.coverImagePath
            )
            
            logger.info("加载会话记录成功: \(record.name)")
            return resultRecord
            
        } catch {
            logger.error("加载会话记录失败: \(error.localizedDescription)")
            return nil
        }
    }
    
    /// 仅从缓存读取图片，用于切换页时同步显示、避免闪动；未命中返回 nil。
    func loadImageIfCached(sessionId: String, index: Int, maxDimension: CGFloat? = nil) -> UIImage? {
        let cacheKey = "\(sessionId):\(index):\(maxDimension ?? -1)"
        return Self.imageLoadCache.object(forKey: cacheKey as NSString)
    }

    /// 后台预加载相邻图到缓存，切换时即可同步显示、避免闪动。已命中缓存则跳过。
    func preloadImage(sessionId: String, index: Int, maxDimension: CGFloat? = Constants.ImageDisplay.playbackFullScreenMaxDimension) {
        let effectiveMaxD = (maxDimension ?? 0) > 0 ? maxDimension! : Constants.ImageDisplay.playbackFullScreenMaxDimension
        let cacheKey = "\(sessionId):\(index):\(effectiveMaxD)"
        if Self.imageLoadCache.object(forKey: cacheKey as NSString) != nil { return }
        let sid = sessionId
        let idx = index
        DispatchQueue.global(qos: .utility).async {
            _ = SessionRecordManager.shared.loadImage(sessionId: sid, index: idx, maxDimension: effectiveMaxD)
        }
    }

    private func loadAudioSegments(sessionDir: URL, record: SessionRecord) -> [TTSAudioSegment] {
        guard !record.audioSegments.isEmpty else { return [] }
        return record.audioSegments.enumerated().map { index, segment in
            let primaryFileIndex = segment.sequenceNumber > 0 ? segment.sequenceNumber : (index + 1)
            let primaryAudioURL = sessionDir.appendingPathComponent("audio_\(primaryFileIndex).\(segment.format)")
            let legacyAudioURL = sessionDir.appendingPathComponent("audio_\(index).\(segment.format)")
            let audioData = (try? Data(contentsOf: primaryAudioURL))
                ?? (try? Data(contentsOf: legacyAudioURL))
                ?? segment.audioData
            return TTSAudioSegment(
                id: segment.id,
                sequenceNumber: segment.sequenceNumber,
                text: segment.text,
                format: segment.format,
                duration: segment.duration,
                imageStartIndex: segment.imageStartIndex,
                imageEndIndex: segment.imageEndIndex,
                textStartOffset: segment.textStartOffset,
                textEndOffset: segment.textEndOffset,
                audioData: audioData
            )
        }
    }
    
    /// 按需加载单张图片，用于播放/查看时降低内存占用。可选缩小最大边长以进一步省内存。
    /// 使用 Image I/O 从文件直接生成缩略图，避免先解码全尺寸再缩小导致的内存突增。
    /// - Parameters:
    ///   - sessionId: 会话 ID
    ///   - index: 图片索引
    ///   - maxDimension: 最大边长（点），超过则等比缩小；默认 1024pt 保护内存
    /// - Returns: 图片，不存在或失败返回 nil
    func loadImage(sessionId: String, index: Int, maxDimension: CGFloat? = Constants.ImageDisplay.playbackFullScreenMaxDimension) -> UIImage? {
        return loadImageImpl(sessionId: sessionId, index: index, maxDimension: maxDimension)
    }

    /// 播放专用：按需加载单张图片，支持要点图片页处理。
    /// 当索引超出真实图片数量时，自动复用最后一张图片（要点图片页机制）。
    /// - Parameters:
    ///   - sessionId: 会话 ID
    ///   - index: 图片索引（要点图片页时会自动映射到最后一张真实图片）
    ///   - maxDimension: 最大边长（点），超过则等比缩小；默认 1024pt 保护内存
    ///   - totalImageCount: 真实图片总数，用于判断要点图片页
    /// - Returns: 图片，不存在或失败返回 nil
    func loadImageForPlayback(sessionId: String, index: Int, maxDimension: CGFloat? = Constants.ImageDisplay.playbackFullScreenMaxDimension, totalImageCount: Int) -> UIImage? {
        // 要点图片页处理：当索引超出范围时，复用最后一张图片
        let effectiveIndex = index < totalImageCount ? index : max(0, totalImageCount - 1)
        return loadImageImpl(sessionId: sessionId, index: effectiveIndex, maxDimension: maxDimension)
    }

    // MARK: - 系统内置要点图片缓存

    /// 横向系统要点图片资源名列表（懒加载，不含扩展名，自然排序）
    private lazy var cachedHorizontalResourceNames: [String] = {
        scanBundleEndPictResources(prefix: Constants.EndPicts.horizontalDirectoryName + "-")
    }()

    /// 纵向系统要点图片资源名列表（懒加载，不含扩展名，自然排序）
    private lazy var cachedVerticalResourceNames: [String] = {
        scanBundleEndPictResources(prefix: Constants.EndPicts.verticalDirectoryName + "-")
    }()

    /// 获取指定方向的系统要点图片资源名列表
    func systemEndPictResourceNames(direction: String) -> [String] {
        direction == Constants.EndPicts.horizontalDirectoryName
            ? cachedHorizontalResourceNames
            : cachedVerticalResourceNames
    }

    /// 获取指定方向的系统要点图片数量
    func systemEndPictCount(direction: String) -> Int {
        systemEndPictResourceNames(direction: direction).count
    }

    /// 扫描 Bundle 中指定前缀的要点图片资源名
    private func scanBundleEndPictResources(prefix: String) -> [String] {
        var resourceNames: Set<String> = []
        for ext in ["jpg", "png"] {
            if let urls = Bundle.main.urls(forResourcesWithExtension: ext, subdirectory: nil) {
                for url in urls {
                    let name = url.deletingPathExtension().lastPathComponent
                    if name.hasPrefix(prefix) {
                        resourceNames.insert(name)
                    }
                }
            }
        }
        let sorted = resourceNames.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        logger.info("扫描系统要点图片: prefix=\(prefix), count=\(sorted.count)")
        return sorted
    }

    /// 从 Bundle 加载要点图片（EndPicts），根据动画方向从对应目录随机选取
    /// - Parameters:
    ///   - animationStyle: 动画方向（横向/纵向）
    ///   - maxDimension: 最大边长（点），超过则等比缩小
    /// - Returns: 图片，加载失败返回 nil
    func loadEndPictFromBundle(animationStyle: AnimationStyle, maxDimension: CGFloat) -> UIImage? {
        let directionName: String
        switch animationStyle {
        case .rightToLeft:
            directionName = Constants.EndPicts.horizontalDirectoryName
        case .topToBottom:
            directionName = Constants.EndPicts.verticalDirectoryName
        }

        let resourceNames = systemEndPictResourceNames(direction: directionName)
        guard let resourceName = resourceNames.randomElement() else {
            logger.warning("系统要点图片池为空: direction=\(directionName)")
            return nil
        }

        let imageURL = Bundle.main.url(forResource: resourceName, withExtension: "jpg")
            ?? Bundle.main.url(forResource: resourceName, withExtension: "png")
        guard let imageURL else {
            logger.warning("要点图片不存在: \(resourceName).jpg/.png")
            return nil
        }

        return Self.downsampleImageFromFile(url: imageURL, maxDimension: maxDimension)
    }

    // MARK: - 用户上传要点图片

    /// 获取用户上传要点图片的根目录
    private var userEndPictsDirectory: URL {
        let documentsPath = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documentsPath.appendingPathComponent(Constants.EndPicts.userUploadDirectoryName, isDirectory: true)
    }

    /// 获取指定方向的要点图片目录
    private func userEndPictsDirectionDirectory(direction: String) -> URL {
        return userEndPictsDirectory.appendingPathComponent(direction, isDirectory: true)
    }

    /// 确保用户上传要点图片目录存在
    private func ensureUserEndPictsDirectoryExists(direction: String) -> URL {
        let dir = userEndPictsDirectionDirectory(direction: direction)
        if !fileManager.fileExists(atPath: dir.path) {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    // MARK: - 要点图片队列公开信息

/// 要点图片媒体类型
public enum EndPictMediaKind: String, Codable, Equatable {
    case image
    case video

    public init?(fileExtension: String) {
        let ext = fileExtension.lowercased()
        if Constants.EndPicts.imageExtensions.contains(ext) {
            self = .image
        } else if Constants.EndPicts.videoExtensions.contains(ext) {
            self = .video
        } else {
            return nil
        }
    }
}

/// 要点图片媒体项信息
public struct EndPictMediaItem: Identifiable, Equatable {
    public let id: String
    public let kind: EndPictMediaKind
    public let isSystem: Bool
    public let resourceName: String?
    public let url: URL?
}

/// 要点图片队列项信息
public struct EndPictQueueItem {
    public let id: String
    public let kind: EndPictMediaKind
    public let isSystem: Bool
    public let resourceName: String?
    public let url: URL?
}

/// 要点图片队列完整信息
public struct EndPictQueueInfo {
    /// 合并后的图片列表（系统在前，用户在后）
    public let items: [EndPictQueueItem]
    /// 当前待播队列（索引是 items 的下标）
    public let queue: [Int]
    /// 已播队列（索引是 items 的下标）
    public let playedIndices: [Int]
    /// 下一张将播放的位置（queue 的下标，0 表示下一张是 queue[0]）
    public let nextQueueIndex: Int
}

// MARK: - 要点图片轮询状态管理

    /// 轮询队列状态（存储到 UserDefaults）
    private struct EndPictRoundRobinState: Codable {
        /// 当前轮次的待播索引队列（按顺序取出）
        var queue: [Int]
        /// 已播索引队列
        var playedIndices: [Int]
        /// 生成队列时的图片总数（用于检测池变化）
        var totalCount: Int
        /// 版本号（用于兼容性）
        var version: Int
    }

    /// 获取指定方向的轮询状态 UserDefaults key
    private func roundRobinKey(direction: String) -> String {
        direction == Constants.EndPicts.horizontalDirectoryName
            ? Constants.UserDefaultsKeys.endPictRoundRobinH
            : Constants.UserDefaultsKeys.endPictRoundRobinZ
    }

    /// 加载轮询状态
    private func loadRoundRobinState(direction: String) -> EndPictRoundRobinState? {
        let key = roundRobinKey(direction: direction)
        guard let data = UserDefaults.standard.data(forKey: key),
              let state = try? JSONDecoder().decode(EndPictRoundRobinState.self, from: data) else {
            return nil
        }
        return state
    }

    /// 保存轮询状态
    private func saveRoundRobinState(direction: String, state: EndPictRoundRobinState) {
        let key = roundRobinKey(direction: direction)
        guard let data = try? JSONEncoder().encode(state) else { return }
        if Thread.isMainThread {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            DispatchQueue.main.async {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    /// 重置轮询队列（图片池变化时调用）
    private func resetRoundRobinQueue(direction: String, totalCount: Int) {
        let queue = makeEndPictQueue(items: endPictQueueItems(direction: direction), totalCount: totalCount)
        let state = EndPictRoundRobinState(
            queue: queue,
            playedIndices: [],
            totalCount: totalCount,
            version: Constants.EndPicts.roundRobinVersion
        )
        saveRoundRobinState(direction: direction, state: state)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: Constants.NotificationNames.endPictQueueDidReset,
                object: nil,
                userInfo: ["direction": direction]
            )
        }
        logger.info("要点图片轮询队列重置: direction=\(direction), count=\(totalCount)")
    }

    private func makeEndPictQueue(items: [EndPictQueueItem], totalCount: Int) -> [Int] {
        var queue = Array(0..<totalCount)
        for i in stride(from: queue.count - 1, through: 1, by: -1) {
            let j = Int.random(in: 0...i)
            queue.swapAt(i, j)
        }
        guard SettingsManager.shared.getEndPictsVideoFirst(), items.count == totalCount else { return queue }
        return queue.filter { items[$0].kind == .video } + queue.filter { items[$0].kind != .video }
    }

    /// 图片池变化后重置轮询队列（计算新总数并重置）
    private func resetRoundRobinQueueAfterChange(direction: String) {
        let systemCount = systemEndPictCount(direction: direction)
        let userCount = getUserEndPictMediaURLs(direction: direction).count
        resetRoundRobinQueue(direction: direction, totalCount: systemCount + userCount)
    }

    /// 从轮询队列中取出下一个索引，队列为空或无效时重新生成
    private func getNextRoundRobinIndex(direction: String, totalCount: Int) -> Int {
        // 池为空，返回无效索引
        guard totalCount > 0 else { return -1 }

        // 加载现有状态
        var state = loadRoundRobinState(direction: direction)

        // 需要重新生成的情况：无状态、总数变化、版本变化
        if state == nil || state!.totalCount != totalCount || state!.version != Constants.EndPicts.roundRobinVersion {
            resetRoundRobinQueue(direction: direction, totalCount: totalCount)
            state = loadRoundRobinState(direction: direction)
        }

        guard var validState = state else {
            // 兜底：纯随机
            return Int.random(in: 0..<totalCount)
        }

        // 检查：如果 queue 为空且已播一轮，则重新洗牌重置
        if validState.queue.isEmpty && Set(validState.playedIndices).count == totalCount {
            resetRoundRobinQueue(direction: direction, totalCount: totalCount)
            state = loadRoundRobinState(direction: direction)
            validState = state ?? validState
        }

        // 如果 queue 还是空，兜底返回随机
        guard !validState.queue.isEmpty else {
            return Int.random(in: 0..<totalCount)
        }

        // 取出队首，追加到已播队列
        let index = validState.queue.removeFirst()
        validState.playedIndices.append(index)
        saveRoundRobinState(direction: direction, state: validState)
        logger.debug("要点图片轮询: direction=\(direction), index=\(index), remaining=\(validState.queue.count), played=\(validState.playedIndices.count)")
        return index
    }

    private func endPictQueueItems(direction: String) -> [EndPictQueueItem] {
        let systemNames = systemEndPictResourceNames(direction: direction)
        let userURLs = getUserEndPictMediaURLs(direction: direction)
        var items: [EndPictQueueItem] = []
        for name in systemNames {
            items.append(EndPictQueueItem(
                id: "system-\(name)",
                kind: .image,
                isSystem: true,
                resourceName: name,
                url: nil
            ))
        }
        for url in userURLs {
            guard let kind = EndPictMediaKind(fileExtension: url.pathExtension) else { continue }
            items.append(EndPictQueueItem(
                id: url.path,
                kind: kind,
                isSystem: false,
                resourceName: nil,
                url: url
            ))
        }
        return items
    }

    /// 从合并池（系统内置 + 用户上传）按轮询机制加载要点媒体
    func loadEndPictMedia(animationStyle: AnimationStyle) -> EndPictQueueItem? {
        let directionName = animationStyle == .rightToLeft
            ? Constants.EndPicts.horizontalDirectoryName
            : Constants.EndPicts.verticalDirectoryName
        let items = endPictQueueItems(direction: directionName)
        let totalCount = items.count

        guard totalCount > 0 else {
            logger.warning("要点图片池为空")
            return nil
        }

        let selectedIndex = getNextRoundRobinIndex(direction: directionName, totalCount: totalCount)
        guard selectedIndex >= 0 && selectedIndex < totalCount else {
            logger.warning("要点图片索引无效: \(selectedIndex)")
            return nil
        }

        let item = items[selectedIndex]
        if item.isSystem, let resourceName = item.resourceName {
            logger.info("播放要点图片: \(resourceName) (系统内置)")
        } else if let url = item.url {
            logger.info("播放要点图片: \(url.lastPathComponent) (用户上传)")
        }
        return item
    }

    /// 从合并池（系统内置 + 用户上传）按轮询机制加载要点图片
    func loadEndPict(animationStyle: AnimationStyle, maxDimension: CGFloat) -> UIImage? {
        guard let item = loadEndPictMedia(animationStyle: animationStyle) else { return nil }
        return loadEndPictMediaThumbnail(item: item, maxDimension: maxDimension)
    }

    /// 获取用户上传的要点媒体 URL 列表
    func getUserEndPictMediaURLs(direction: String) -> [URL] {
        let dir = userEndPictsDirectionDirectory(direction: direction)
        guard fileManager.fileExists(atPath: dir.path),
              let contents = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        let mediaURLs = contents
            .filter { EndPictMediaKind(fileExtension: $0.pathExtension) != nil }
        if SettingsManager.shared.getEndPictsVideoFirst() {
            return mediaURLs.sorted { lhs, rhs in
                let lhsKind = EndPictMediaKind(fileExtension: lhs.pathExtension)
                let rhsKind = EndPictMediaKind(fileExtension: rhs.pathExtension)
                if lhsKind != rhsKind {
                    return lhsKind == .video
                }
                return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
            }
        }
        return mediaURLs.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 获取用户上传的要点图片 URL 列表
    func getUserEndPictURLs(direction: String) -> [URL] {
        getUserEndPictMediaURLs(direction: direction)
            .filter { EndPictMediaKind(fileExtension: $0.pathExtension) == .image }
    }

    /// 保存用户上传的要点图片
    /// - Parameters:
    ///   - image: 原始图片
    ///   - direction: 方向标识（h/z）
    /// - Returns: 保存成功返回 true
    func saveUserEndPict(image: UIImage, direction: String) -> Bool {
        let dir = ensureUserEndPictsDirectoryExists(direction: direction)

        // 降采样到 2048px
        let maxPixel = Int(Constants.EndPicts.uploadImageMaxPixel)
        let downsampled = Self.downsampleImageToMaxPixel(image, maxPixelLength: maxPixel) ?? image

        // 生成文件名：方向-时间戳（毫秒）.jpg，避免批量保存时文件名冲突
        let timestamp = Int(Date().timeIntervalSince1970 * 1000)
        let fileName = "\(direction)-\(timestamp).jpg"
        let fileURL = dir.appendingPathComponent(fileName)

        guard let jpegData = downsampled.jpegData(compressionQuality: 0.9) else {
            logger.error("要点图片编码失败")
            return false
        }

        do {
            try jpegData.write(to: fileURL)
            logger.info("保存用户要点图片成功: \(fileName)")
            // 图片池变化，重置轮询队列
            resetRoundRobinQueueAfterChange(direction: direction)
            return true
        } catch {
            logger.error("保存用户要点图片失败: \(error.localizedDescription)")
            return false
        }
    }

    /// 保存用户上传的要点视频
    func saveUserEndPictVideo(from sourceURL: URL, direction: String) -> Bool {
        let dir = ensureUserEndPictsDirectoryExists(direction: direction)
        let ext = sourceURL.pathExtension.lowercased()
        guard EndPictMediaKind(fileExtension: ext) == .video else { return false }

        guard hasAvailableSpace(for: sourceURL) else {
            logger.warning("保存用户要点视频失败: 空间不足 file=\(sourceURL.lastPathComponent)")
            return false
        }

        let timestamp = Int(Date().timeIntervalSince1970 * 1000)
        let fileURL = dir.appendingPathComponent("\(direction)-\(timestamp).\(ext)")
        do {
            if fileManager.fileExists(atPath: fileURL.path) {
                try fileManager.removeItem(at: fileURL)
            }
            try fileManager.copyItem(at: sourceURL, to: fileURL)
            resetRoundRobinQueueAfterChange(direction: direction)
            logger.info("保存用户要点视频成功: \(fileURL.lastPathComponent)")
            return true
        } catch {
            logger.warning("保存用户要点视频失败: \(error.localizedDescription)")
            return false
        }
    }

    private func hasAvailableSpace(for sourceURL: URL) -> Bool {
        guard let values = try? sourceURL.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize else {
            return true
        }
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let resourceValues = try? documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = resourceValues.volumeAvailableCapacityForImportantUsage else {
            return true
        }
        return Int64(fileSize) < available
    }

    /// 删除用户上传的要点图片
    /// - Parameter url: 图片 URL
    /// - Returns: 删除成功返回 true
    func deleteUserEndPict(url: URL) -> Bool {
        do {
            // 从 URL 提取方向（父目录名）
            let direction = url.deletingLastPathComponent().lastPathComponent
            try fileManager.removeItem(at: url)
            logger.info("删除用户要点图片成功: \(url.lastPathComponent)")
            // 图片池变化，重置轮询队列
            resetRoundRobinQueueAfterChange(direction: direction)
            return true
        } catch {
            logger.error("删除用户要点图片失败: \(error.localizedDescription)")
            return false
        }
    }

    /// 获取要点图片数量统计
    /// - Parameter direction: 方向标识（h/z）
    /// - Returns: (系统内置数量, 用户上传数量)
    func getEndPictCounts(direction: String) -> (system: Int, user: Int) {
        let systemCount = systemEndPictCount(direction: direction)
        let userCount = getUserEndPictMediaURLs(direction: direction).count
        return (systemCount, userCount)
    }

    /// 加载用户要点图片缩略图（用于管理页展示）
    /// - Parameters:
    ///   - url: 图片 URL
    ///   - maxDimension: 最大边长，默认 96pt
    /// - Returns: 缩略图
    func loadUserEndPictThumbnail(url: URL, maxDimension: CGFloat = Constants.EndPicts.thumbnailMaxDimension) -> UIImage? {
        return Self.downsampleImageFromFile(url: url, maxDimension: maxDimension)
    }

    /// 加载用户要点视频缩略图（用于管理页展示）
    func loadUserEndPictVideoThumbnail(url: URL, maxDimension: CGFloat = Constants.EndPicts.thumbnailMaxDimension, completion: @escaping (UIImage?) -> Void) {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxDimension * UIScreen.main.scale, height: maxDimension * UIScreen.main.scale)
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) { [weak self] _, cgImage, _, _, error in
            if let error {
                self?.logger.warning("加载用户要点视频缩略图失败: \(error.localizedDescription)")
            }
            let image = cgImage.map { UIImage(cgImage: $0) }
            DispatchQueue.main.async {
                completion(image)
            }
        }
    }

    /// 加载系统内置要点图片缩略图（用于管理页展示）
    /// - Parameters:
    ///   - direction: 方向标识（h/z）
    ///   - index: 图片索引（从 1 开始）
    ///   - maxDimension: 最大边长，默认 96pt
    /// - Returns: 缩略图
    func loadSystemEndPictThumbnail(direction: String, index: Int, maxDimension: CGFloat = Constants.EndPicts.thumbnailMaxDimension) -> UIImage? {
        let resourceNames = systemEndPictResourceNames(direction: direction)
        guard index >= 0 && index < resourceNames.count else { return nil }
        let resourceName = resourceNames[index]
        let imageURL = Bundle.main.url(forResource: resourceName, withExtension: "jpg")
            ?? Bundle.main.url(forResource: resourceName, withExtension: "png")
        guard let imageURL else {
            return nil
        }
        return Self.downsampleImageFromFile(url: imageURL, maxDimension: maxDimension)
    }

    // MARK: - 要点图片队列公开查询

    /// 获取指定方向的要点图片队列信息
    /// - Parameter direction: 方向标识（h/z）
    /// - Returns: 队列信息，无图片时返回 nil
    public func getEndPictQueueInfo(direction: String) -> EndPictQueueInfo? {
        let items = endPictQueueItems(direction: direction)
        let totalCount = items.count

        guard totalCount > 0 else {
            return nil
        }

        // 加载轮询状态
        let state = loadRoundRobinState(direction: direction)
        let queue: [Int]
        let playedIndices: [Int]
        let nextQueueIndex: Int

        if let state = state, state.totalCount == totalCount, state.version == Constants.EndPicts.roundRobinVersion {
            queue = state.queue
            playedIndices = state.playedIndices
            // 下一张是 queue[0]
            nextQueueIndex = 0
        } else {
            // 无有效状态，生成新队列但不保存
            queue = makeEndPictQueue(items: items, totalCount: totalCount)
            playedIndices = []
            nextQueueIndex = 0
        }

        return EndPictQueueInfo(
            items: items,
            queue: queue,
            playedIndices: playedIndices,
            nextQueueIndex: nextQueueIndex
        )
    }

    /// 获取队列中指定位置的图片缩略图
    /// - Parameters:
    ///   - item: 队列项信息
    ///   - maxDimension: 最大边长
    /// - Returns: 缩略图
    public func getEndPictItemThumbnail(item: EndPictQueueItem, maxDimension: CGFloat = Constants.EndPicts.thumbnailMaxDimension) -> UIImage? {
        loadEndPictMediaThumbnail(item: item, maxDimension: maxDimension)
    }

    func loadEndPictMediaThumbnail(item: EndPictQueueItem, maxDimension: CGFloat = Constants.EndPicts.thumbnailMaxDimension) -> UIImage? {
        if item.isSystem, let resourceName = item.resourceName {
            let imageURL = Bundle.main.url(forResource: resourceName, withExtension: "jpg")
                ?? Bundle.main.url(forResource: resourceName, withExtension: "png")
            guard let url = imageURL else { return nil }
            return Self.downsampleImageFromFile(url: url, maxDimension: maxDimension)
        }
        guard let url = item.url else { return nil }
        switch item.kind {
        case .image:
            return loadUserEndPictThumbnail(url: url, maxDimension: maxDimension)
        case .video:
            return nil
        }
    }

    /// 重置指定方向的要点图片播放队列
    /// - Parameter direction: 方向标识（h/z）
    public func resetEndPictQueue(direction: String) {
        resetRoundRobinQueueAfterChange(direction: direction)
        logger.info("要点图片队列手动重置: direction=\(direction)")
    }

    /// 内部实现：实际加载图片
    private func loadImageImpl(sessionId: String, index: Int, maxDimension: CGFloat? = Constants.ImageDisplay.playbackFullScreenMaxDimension) -> UIImage? {
        // 始终走降采样路径，保护内存；maxDimension 无效时使用默认上限
        let effectiveMaxD = (maxDimension ?? 0) > 0 ? maxDimension! : Constants.ImageDisplay.playbackFullScreenMaxDimension
        let cacheKey = "\(sessionId):\(index):\(effectiveMaxD)"
        if let cached = Self.imageLoadCache.object(forKey: cacheKey as NSString) {
            return cached
        }
        // 确定图片文件 URL（内置默认会话从 Bundle 加载）
        let imageURL: URL?
        if isBundledDefaultSession(sessionId) {
            let prefix = Constants.DefaultSession.bundleFilePrefix
            imageURL = Bundle.main.url(forResource: "\(prefix)image_\(index)", withExtension: "jpg")
        } else {
            let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
            let imagesDir = sessionDir.appendingPathComponent("images", isDirectory: true)
            let candidate = imagesDir.appendingPathComponent("image_\(index).jpg")
            imageURL = fileManager.fileExists(atPath: candidate.path) ? candidate : nil
        }
        guard let imageURL else { return nil }
        guard let img = Self.downsampleImageFromFile(url: imageURL, maxDimension: effectiveMaxD) else { return nil }
        Self.imageLoadCache.setObject(img, forKey: cacheKey as NSString)
        return img
    }
    
    private static let imageLoadCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 6
        return c
    }()

    private func invalidateImageLoadCache() {
        Self.imageLoadCache.removeAllObjects()
    }

    private static let homeCardCoverCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = Constants.HomeCard.coverCacheLimit
        return c
    }()

    private func homeCardCoverCacheKey(sessionId: String, maxDimension: CGFloat) -> NSString {
        "\(sessionId):\(maxDimension)" as NSString
    }
    
    /// 使用 Image I/O 从文件直接生成缩略图，不生成全尺寸位图，避免内存突增。
    private static func downsampleImageFromFile(url: URL, maxDimension: CGFloat) -> UIImage? {
        let maxPixel = Int(maxDimension * max(1, UIScreen.main.scale))
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
    
    /// 无缩放时从文件解码（仅当 maxDimension 为 nil 时使用，慎用大图）
    private static func decodeImageFromFile(url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
    
    /// 将内存中的大图缩放到最长边不超过 maxPixelLength（像素），用于保存记录或播放预加载时控制像素与内存。
    static func downsampleImageToMaxPixel(_ image: UIImage, maxPixelLength: Int) -> UIImage? {
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        if max(w, h) <= maxPixelLength { return image }
        guard let data = image.jpegData(compressionQuality: 1.0) else { return image }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelLength
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return image
        }
        return UIImage(cgImage: cgImage)
    }
    
    // MARK: - 记录头像
    private static let avatarFileName = "avatar.jpg"
    private static let coverFileName = "cover.jpg"
    private static let integrityFileName = "integrity.json"
    private static let historyFileName = "history.json"

    private let integrityEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private let integrityDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    
    /// 当 avatar.jpg 缺失时，将传入的已解码图片降采样后写入会话目录（用于列表页回退加载后补写）
    func saveAvatarIfMissing(sessionId: String, image: UIImage) {
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let avatarURL = sessionDir.appendingPathComponent(Self.avatarFileName)
        guard !fileManager.fileExists(atPath: avatarURL.path) else { return }

        // 降采样到 96pt（与 writeAvatarImage 一致，避免超大头像文件）
        let maxDim = Constants.ImageDisplay.recordAvatarMaxDimension
        let maxPixel = Int(maxDim * max(1, UIScreen.main.scale))
        let downsampled = Self.downsampleImageToMaxPixel(image, maxPixelLength: maxPixel) ?? image

        if let jpegData = downsampled.jpegData(compressionQuality: 0.85) {
            try? jpegData.write(to: avatarURL)
        }
    }
    
    /// 从会话目录加载预生成的头像图
    func loadAvatar(sessionId: String) -> UIImage? {
        // 内置默认会话从 Bundle 加载头像
        if isBundledDefaultSession(sessionId) {
            let prefix = Constants.DefaultSession.bundleFilePrefix
            guard let avatarURL = Bundle.main.url(forResource: "\(prefix)avatar", withExtension: "jpg") else { return nil }
            return Self.downsampleImageFromFile(url: avatarURL, maxDimension: Constants.ImageDisplay.recordAvatarMaxDimension)
        }
        
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let avatarURL = sessionDir.appendingPathComponent(Self.avatarFileName)
        guard fileManager.fileExists(atPath: avatarURL.path) else { return nil }
        // 使用 Image I/O 降采样加载头像，与项目其他图片加载路径一致
        return Self.downsampleImageFromFile(url: avatarURL, maxDimension: Constants.ImageDisplay.recordAvatarMaxDimension)
    }
    
    /// 从指定索引的图片生成头像并写入会话目录 avatar.jpg
    private func writeAvatarImage(sessionDir: URL, imagesDir: URL, avatarImageIndex: Int) {
        let sourceURL = imagesDir.appendingPathComponent("image_\(avatarImageIndex).jpg")
        guard fileManager.fileExists(atPath: sourceURL.path) else { return }
        let maxDim = Constants.ImageDisplay.recordAvatarMaxDimension
        guard let img = Self.downsampleImageFromFile(url: sourceURL, maxDimension: maxDim),
              let jpegData = img.jpegData(compressionQuality: 0.85) else { return }
        let avatarURL = sessionDir.appendingPathComponent(Self.avatarFileName)
        do {
            try jpegData.write(to: avatarURL)
            var mutable = avatarURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = false
            try? mutable.setResourceValues(values)
        } catch {
            logger.error("写入头像失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 封面图片

    /// 加载封面图片
    /// - Parameters:
    ///   - sessionId: 会话 ID
    ///   - maxDimension: 最大边长（点），超过则等比缩小
    /// - Returns: 封面图片，不存在或加载失败返回 nil
    func loadCoverImage(sessionId: String, maxDimension: CGFloat? = nil) -> UIImage? {
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let coverURL = sessionDir.appendingPathComponent("cover.jpg")

        guard fileManager.fileExists(atPath: coverURL.path) else { return nil }

        if let maxDim = maxDimension, maxDim > 0 {
            return Self.downsampleImageFromFile(url: coverURL, maxDimension: maxDim)
        } else {
            return UIImage(contentsOfFile: coverURL.path)
        }
    }

    /// 仅读取首页卡片封面缓存，未命中返回 nil
    func loadHomeCardCoverIfCached(sessionId: String, maxDimension: CGFloat = Constants.HomeCard.coverAvatarMaxDimension) -> UIImage? {
        let key = homeCardCoverCacheKey(sessionId: sessionId, maxDimension: maxDimension)
        return Self.homeCardCoverCache.object(forKey: key)
    }

    /// 清理指定会话的首页卡片封面缓存
    func invalidateHomeCardCoverCache(sessionId: String) {
        let key = homeCardCoverCacheKey(sessionId: sessionId, maxDimension: Constants.HomeCard.coverAvatarMaxDimension)
        Self.homeCardCoverCache.removeObject(forKey: key)
    }

    /// 同步加载首页卡片封面：优先 cover.jpg，回退到头像索引，再回退到首图，并写入首页封面缓存
    func loadHomeCardCover(sessionId: String, avatarImageIndex: Int, totalImageCount: Int, maxDimension: CGFloat = Constants.HomeCard.coverAvatarMaxDimension) -> UIImage? {
        let key = homeCardCoverCacheKey(sessionId: sessionId, maxDimension: maxDimension)
        if let cached = Self.homeCardCoverCache.object(forKey: key) {
            return cached
        }

        var image = loadCoverImage(sessionId: sessionId, maxDimension: maxDimension)
        if image == nil, totalImageCount > 0 {
            let avatarIdx = min(max(0, avatarImageIndex), totalImageCount - 1)
            image = loadImage(sessionId: sessionId, index: avatarIdx, maxDimension: maxDimension)
                ?? loadImage(sessionId: sessionId, index: 0, maxDimension: maxDimension)
        }

        if let image {
            Self.homeCardCoverCache.setObject(image, forKey: key)
        }
        return image
    }

    /// 后台预热首页卡片封面缓存
    func preloadHomeCardCover(sessionId: String, avatarImageIndex: Int, totalImageCount: Int, maxDimension: CGFloat = Constants.HomeCard.coverAvatarMaxDimension) {
        let key = homeCardCoverCacheKey(sessionId: sessionId, maxDimension: maxDimension)
        if Self.homeCardCoverCache.object(forKey: key) != nil { return }

        DispatchQueue.global(qos: .utility).async {
            _ = self.loadHomeCardCover(
                sessionId: sessionId,
                avatarImageIndex: avatarImageIndex,
                totalImageCount: totalImageCount,
                maxDimension: maxDimension
            )
        }
    }

    /// 加载第一张图片作为封面备选
    /// - Parameters:
    ///   - sessionId: 会话 ID
    ///   - maxDimension: 最大边长（点），超过则等比缩小
    /// - Returns: 第一张图片，不存在返回 nil
    func loadFirstImageAsCover(sessionId: String, maxDimension: CGFloat? = nil) -> UIImage? {
        return loadImage(sessionId: sessionId, index: 0, maxDimension: maxDimension)
    }

    /// 封面图片完整路径
    /// - Parameter sessionId: 会话 ID
    /// - Returns: 封面图片完整路径，不存在返回 nil
    func coverImagePath(for sessionId: String) -> String? {
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let coverURL = sessionDir.appendingPathComponent("cover.jpg")

        if fileManager.fileExists(atPath: coverURL.path) {
            return coverURL.path
        }
        return nil
    }

    /// 第一张图片完整路径
    /// - Parameter sessionId: 会话 ID
    /// - Returns: 第一张图片完整路径，不存在返回 nil
    func firstImagePath(for sessionId: String) -> String? {
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let imagesDir = sessionDir.appendingPathComponent("images", isDirectory: true)
        let firstImageURL = imagesDir.appendingPathComponent("image_0.jpg")

        if fileManager.fileExists(atPath: firstImageURL.path) {
            return firstImageURL.path
        }
        return nil
    }

    /// 保存封面图片数据
    /// - Parameters:
    ///   - data: JPEG 数据
    ///   - sessionId: 会话 ID
    /// - Returns: 封面文件路径（相对路径），失败抛出异常
    func saveCoverImage(data: Data, sessionId: String) throws -> String {
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let coverURL = sessionDir.appendingPathComponent("cover.jpg")

        try data.write(to: coverURL)

        var mutable = coverURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try? mutable.setResourceValues(values)

        logger.info("封面图片保存成功: \(coverURL.path)")
        return "cover.jpg"
    }

    /// 从来源会话复制头像和封面到目标会话（用于"再次制作"保存新记录时复用老记录的自定义裁剪）
    /// - Parameters:
    ///   - sourceId: 来源会话 ID
    ///   - targetId: 目标会话 ID
    func copyAvatarAndCover(from sourceId: String, to targetId: String) {
        let sourceDir = sessionsDirectory.appendingPathComponent(sourceId, isDirectory: true)
        let targetDir = sessionsDirectory.appendingPathComponent(targetId, isDirectory: true)

        // 复制头像（覆盖 saveSession 生成的默认头像）
        let sourceAvatar = sourceDir.appendingPathComponent(Self.avatarFileName)
        let targetAvatar = targetDir.appendingPathComponent(Self.avatarFileName)
        if fileManager.fileExists(atPath: sourceAvatar.path) {
            do {
                if fileManager.fileExists(atPath: targetAvatar.path) {
                    try fileManager.removeItem(at: targetAvatar)
                }
                try fileManager.copyItem(at: sourceAvatar, to: targetAvatar)
                logger.info("复用头像成功: \(sourceId) -> \(targetId)")
            } catch {
                logger.error("复用头像失败: \(error.localizedDescription)")
            }
        }

        // 复制封面
        let sourceCover = sourceDir.appendingPathComponent("cover.jpg")
        let targetCover = targetDir.appendingPathComponent("cover.jpg")
        if fileManager.fileExists(atPath: sourceCover.path) {
            do {
                try fileManager.copyItem(at: sourceCover, to: targetCover)
                logger.info("复用封面成功: \(sourceId) -> \(targetId)")
            } catch {
                logger.error("复用封面失败: \(error.localizedDescription)")
            }
        }

        _ = removeLocalIntegrityManifestIfExists(sessionDir: targetDir)
    }

    private func encodedDraftImageData(_ image: UIImage) -> Data? {
        let saveMaxPixel = Int(Constants.ImageDisplay.saveImageMaxPixel)
        let imageToSave = Self.downsampleImageToMaxPixel(image, maxPixelLength: saveMaxPixel) ?? image
        return imageToSave.jpegData(compressionQuality: 1.0)
    }

    private func writeDraftImages(_ images: [UIImage], to imagesDir: URL) throws {
        if fileManager.fileExists(atPath: imagesDir.path) {
            try fileManager.removeItem(at: imagesDir)
        }
        try fileManager.createDirectory(at: imagesDir, withIntermediateDirectories: true)

        for (index, image) in images.enumerated() {
            guard let jpegData = encodedDraftImageData(image) else { continue }
            let imageURL = imagesDir.appendingPathComponent("image_\(index).jpg")
            try jpegData.write(to: imageURL)
        }
    }

    private func isFirstDraftImageChanged(sessionDir: URL, newImages: [UIImage]) -> Bool {
        let existingFirstImageURL = sessionDir
            .appendingPathComponent("images", isDirectory: true)
            .appendingPathComponent("image_0.jpg")

        guard let newFirstImage = newImages.first else {
            return fileManager.fileExists(atPath: existingFirstImageURL.path)
        }
        guard fileManager.fileExists(atPath: existingFirstImageURL.path),
              let existingImage = UIImage(contentsOfFile: existingFirstImageURL.path) else {
            return true
        }

        let normalizedExisting = Self.downsampleImageToMaxPixel(existingImage, maxPixelLength: Int(Constants.ImageDisplay.saveImageMaxPixel)) ?? existingImage
        let normalizedNew = Self.downsampleImageToMaxPixel(newFirstImage, maxPixelLength: Int(Constants.ImageDisplay.saveImageMaxPixel)) ?? newFirstImage

        guard let existingPNG = normalizedExisting.pngData(),
              let newPNG = normalizedNew.pngData() else {
            return true
        }
        return existingPNG != newPNG
    }

    private func removeSessionAudioArtifacts(sessionDir: URL) {
        guard let contents = try? fileManager.contentsOfDirectory(at: sessionDir, includingPropertiesForKeys: nil) else {
            return
        }
        for url in contents where url.lastPathComponent.hasPrefix("audio") {
            try? fileManager.removeItem(at: url)
        }
    }

    private func resetSessionArtworkIfNeeded(sessionDir: URL, sessionId: String, removeAvatar: Bool, removeCover: Bool) {
        if removeAvatar {
            try? fileManager.removeItem(at: sessionDir.appendingPathComponent(Self.avatarFileName))
        }
        if removeCover {
            try? fileManager.removeItem(at: sessionDir.appendingPathComponent(Self.coverFileName))
        }
        if removeAvatar || removeCover {
            invalidateHomeCardCoverCache(sessionId: sessionId)
        }
    }

    private func persistSessionRecord(_ record: SessionRecord, sessionDir: URL) throws {
        let recordURL = sessionDir.appendingPathComponent("record.json")
        let metadataURL = sessionDir.appendingPathComponent("metadata.json")

        let recordData = try JSONEncoder().encode(record)
        try recordData.write(to: recordURL)

        let metadata = SessionRecordMetadata(from: record)
        let metadataData = try JSONEncoder().encode(metadata)
        try metadataData.write(to: metadataURL)

        let storageSize = calculateDirectorySize(sessionDir)
        let sizedRecord = record.withStorageSize(storageSize)

        let sizedRecordData = try JSONEncoder().encode(sizedRecord)
        try sizedRecordData.write(to: recordURL)

        let sizedMetadata = SessionRecordMetadata(from: sizedRecord)
        let sizedMetadataData = try JSONEncoder().encode(sizedMetadata)
        try sizedMetadataData.write(to: metadataURL)
    }

    // MARK: - 草稿会话（后台制作）

    /// 保存草稿会话记录（仅落盘图片和 metadata，makeStatus=making，无 OCR/音频结果）
    /// - Parameters:
    ///   - id: 会话ID（由调用方生成，保证与 BackgroundMakeManager 任务对应）
    ///   - name: 草稿名称（如 "25.03.04 未命名-153045"）
    ///   - images: 已降采样的图片数组
    ///   - replaceExistingContent: 复用已有会话时，是否用新图片覆盖原内容
    /// - Returns: 是否保存成功
    func saveDraftSession(id: String, name: String, images: [UIImage], replaceExistingContent: Bool = false) -> Bool {
        let sessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        let metadataURL = sessionDir.appendingPathComponent("metadata.json")
        let recordURL = sessionDir.appendingPathComponent("record.json")

        // 检查是否为复用已有会话（metadata.json 已存在）
        let isReusingExistingSession = fileManager.fileExists(atPath: metadataURL.path)
        let existingRecord = isReusingExistingSession ? loadSession(id: id) : nil
        let shouldReplaceExistingContent = replaceExistingContent && existingRecord != nil
        let firstImageChanged = shouldReplaceExistingContent
            ? isFirstDraftImageChanged(sessionDir: sessionDir, newImages: images)
            : false

        do {
            // 创建会话目录（如果不存在）
            if !fileManager.fileExists(atPath: sessionDir.path) {
                try fileManager.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            }

            let imagesDir = sessionDir.appendingPathComponent("images", isDirectory: true)
            if !isReusingExistingSession || shouldReplaceExistingContent {
                try writeDraftImages(images, to: imagesDir)

                if !isReusingExistingSession, !images.isEmpty {
                    writeAvatarImage(sessionDir: sessionDir, imagesDir: imagesDir, avatarImageIndex: 0)
                }
            }

            // 构建或更新 record
            let record: SessionRecord
            if let existingRecord, shouldReplaceExistingContent {
                let avatarOutOfRange = existingRecord.avatarImageIndex >= images.count
                let shouldResetAvatar = firstImageChanged || avatarOutOfRange
                resetSessionArtworkIfNeeded(
                    sessionDir: sessionDir,
                    sessionId: id,
                    removeAvatar: shouldResetAvatar,
                    removeCover: firstImageChanged
                )
                removeSessionAudioArtifacts(sessionDir: sessionDir)

                let emptySegments = Array(repeating: "", count: images.count)
                record = SessionRecord(
                    id: id,
                    name: existingRecord.name,
                    createdAt: existingRecord.createdAt,
                    updatedAt: Date(),
                    images: images,
                    ocrText: "",
                    ocrTextSegments: emptySegments,
                    audioData: Data(),
                    audioFormat: "mp3",
                    audioDuration: 0,
                    ocrDuration: 0,
                    ttsDuration: 0,
                    validImageCount: 0,
                    voiceSettings: existingRecord.voiceSettings,
                    avatarImageIndex: shouldResetAvatar ? 0 : min(existingRecord.avatarImageIndex, max(0, images.count - 1)),
                    storageSize: existingRecord.storageSize,
                    makeStatus: .making,
                    animationStyle: existingRecord.animationStyle,
                    coverImagePath: firstImageChanged ? nil : existingRecord.coverImagePath
                )
            } else if let existingRecord {
                // 复用已有记录，仅更新 makeStatus 为 making
                record = existingRecord.withMakeStatus(.making)
            } else {
                // 新建记录（空 OCR/音频，makeStatus=making）
                let emptySegments = Array(repeating: "", count: images.count)
                record = SessionRecord(
                    id: id,
                    name: name,
                    images: images,
                    ocrText: "",
                    ocrTextSegments: emptySegments,
                    audioData: Data(),
                    audioFormat: "mp3",
                    audioDuration: 0,
                    ocrDuration: 0,
                    ttsDuration: 0,
                    validImageCount: 0,
                    makeStatus: .making
                )
            }

            // 保存 metadata.json
            let metadata = SessionRecordMetadata(from: record)
            let metadataData = try JSONEncoder().encode(metadata)
            try metadataData.write(to: metadataURL)

            // 保存 record.json
            let recordData = try JSONEncoder().encode(record)
            try recordData.write(to: recordURL)

            invalidateMetadataCache()
            if shouldReplaceExistingContent {
                logger.info("草稿会话图片更新成功: \(name), id=\(id), 图片数=\(images.count)")
            } else if isReusingExistingSession {
                logger.info("草稿会话复用成功: \(name), id=\(id)")
            } else {
                logger.info("草稿会话保存成功: \(name), id=\(id), 图片数=\(images.count)")
            }
            _ = removeLocalIntegrityManifestIfExists(sessionDir: sessionDir)
            return true
        } catch {
            logger.error("草稿会话保存失败: \(error.localizedDescription)")
            return false
        }
    }

    /// 更新草稿会话的制作状态（同时写 metadata.json 和 record.json）
    /// - Parameters:
    ///   - id: 会话ID
    ///   - status: 目标 MakeStatus
    /// - Returns: 是否更新成功
    func updateDraftMakeStatus(id: String, status: MakeStatus) -> Bool {
        let sessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        let metadataURL = sessionDir.appendingPathComponent("metadata.json")
        let recordURL = sessionDir.appendingPathComponent("record.json")
        guard fileManager.fileExists(atPath: metadataURL.path) else {
            logger.error("更新草稿状态失败，metadata.json 不存在: \(id)")
            return false
        }

        do {
            // 更新 metadata.json
            let metaData = try Data(contentsOf: metadataURL)
            let metadata = try JSONDecoder().decode(SessionRecordMetadata.self, from: metaData)
            let updatedMeta = metadata.withMakeStatus(status)
            let encodedMeta = try JSONEncoder().encode(updatedMeta)
            try encodedMeta.write(to: metadataURL)

            // 同步更新 record.json（防止 loadSession 读到旧 makeStatus）
            if fileManager.fileExists(atPath: recordURL.path) {
                let recordData = try Data(contentsOf: recordURL)
                let record = try JSONDecoder().decode(SessionRecord.self, from: recordData)
                let updatedRecord = SessionRecord(
                    id: record.id, name: record.name, createdAt: record.createdAt,
                    updatedAt: record.updatedAt, imageDataList: record.imageDataList,
                    ocrText: record.ocrText, ocrTextSegments: record.ocrTextSegments,
                    audioDataBase64: record.audioDataBase64, audioFormat: record.audioFormat,
                    audioSegments: record.audioSegments,
                    audioDuration: record.audioDuration, ocrDuration: record.ocrDuration,
                    llmDuration: record.llmDuration, ttsDuration: record.ttsDuration,
                    validImageCount: record.validImageCount, totalImageCount: record.totalImageCount,
                    textLength: record.textLength, audioSize: record.audioSize,
                    voiceSettings: record.voiceSettings, avatarImageIndex: record.avatarImageIndex,
                    storageSize: record.storageSize, makeStatus: status,
                    storyHighlights: record.storyHighlights, hasVirtualPage: record.hasVirtualPage,
                    animationStyle: record.animationStyle, coverImagePath: record.coverImagePath
                )
                let encodedRecord = try JSONEncoder().encode(updatedRecord)
                try encodedRecord.write(to: recordURL)
            }

            invalidateMetadataCache()
            logger.info("草稿状态更新成功: id=\(id), status=\(status.rawValue)")
            _ = removeLocalIntegrityManifestIfExists(sessionDir: sessionDir)
            return true
        } catch {
            logger.error("草稿状态更新失败: id=\(id), 错误=\(error.localizedDescription)")
            return false
        }
    }

    /// 更新草稿会话的 OCR 结果（makeStatus 置为 incomplete，用于 TTS 失败时保存已完成的 OCR）
    /// - Parameters:
    ///   - id: 会话ID
    ///   - ocrTexts: OCR 识别文本数组
    ///   - ocrCombinedText: OCR 合并后的完整文本
    ///   - validImageCount: 有效图片数
    ///   - ocrDuration: OCR 耗时
    ///   - llmDuration: LLM 耗时
    ///   - llmStoryName: LLM 生成的故事名
    ///   - llmHighlights: LLM 生成的要点
    ///   - hasVirtualPage: 是否有虚拟页（要点页）
    /// - Returns: 是否更新成功
    func updateDraftWithOCRResults(
        id: String,
        ocrTexts: [String],
        ocrCombinedText: String,
        validImageCount: Int,
        ocrDuration: TimeInterval,
        llmDuration: TimeInterval,
        llmStoryName: String?,
        llmHighlights: String?,
        hasVirtualPage: Bool
    ) -> Bool {
        let sessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        let metadataURL = sessionDir.appendingPathComponent("metadata.json")
        let recordURL = sessionDir.appendingPathComponent("record.json")
        guard fileManager.fileExists(atPath: metadataURL.path) else {
            logger.error("更新草稿OCR结果失败，metadata.json 不存在: \(id)")
            return false
        }

        do {
            // 更新 metadata.json
            let metaData = try Data(contentsOf: metadataURL)
            let metadata = try JSONDecoder().decode(SessionRecordMetadata.self, from: metaData)
            let updatedMeta = metadata.withMakeStatus(.incomplete)
            let encodedMeta = try JSONEncoder().encode(updatedMeta)
            try encodedMeta.write(to: metadataURL)

            // 同步更新 record.json
            if fileManager.fileExists(atPath: recordURL.path) {
                let recordData = try Data(contentsOf: recordURL)
                let record = try JSONDecoder().decode(SessionRecord.self, from: recordData)
                let updatedRecord = SessionRecord(
                    id: record.id, name: record.name, createdAt: record.createdAt,
                    updatedAt: Date(), imageDataList: record.imageDataList,
                    ocrText: ocrCombinedText, ocrTextSegments: ocrTexts,
                    audioDataBase64: record.audioDataBase64, audioFormat: record.audioFormat,
                    audioSegments: record.audioSegments,
                    audioDuration: record.audioDuration, ocrDuration: ocrDuration,
                    llmDuration: llmDuration, ttsDuration: record.ttsDuration,
                    validImageCount: validImageCount, totalImageCount: record.totalImageCount,
                    textLength: ocrCombinedText.count, audioSize: record.audioSize,
                    voiceSettings: record.voiceSettings, avatarImageIndex: record.avatarImageIndex,
                    storageSize: record.storageSize, makeStatus: .incomplete,
                    storyHighlights: llmHighlights, hasVirtualPage: hasVirtualPage,
                    animationStyle: record.animationStyle, coverImagePath: record.coverImagePath
                )
                let encodedRecord = try JSONEncoder().encode(updatedRecord)
                try encodedRecord.write(to: recordURL)
            }

            invalidateMetadataCache()
            logger.info("草稿OCR结果更新成功: id=\(id), 文本长度=\(ocrCombinedText.count)")
            _ = removeLocalIntegrityManifestIfExists(sessionDir: sessionDir)
            return true
        } catch {
            logger.error("草稿OCR结果更新失败: id=\(id), 错误=\(error.localizedDescription)")
            return false
        }
    }

    /// 更新草稿会话的 OCR/TTS 结果（makeStatus 置为 completed）
    /// - Parameters:
    ///   - id: 会话ID
    ///   - audioResponse: Coordinator 返回的完整音频响应
    ///   - ocrDuration: OCR 耗时
    ///   - ttsDuration: TTS 耗时
    /// - Returns: 是否更新成功
    func updateSessionWithResults(id: String, audioResponse: AudioResponse, ocrDuration: TimeInterval, llmDuration: TimeInterval = 0, ttsDuration: TimeInterval) -> Bool {
        let sessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        let recordURL = sessionDir.appendingPathComponent("record.json")
        guard fileManager.fileExists(atPath: recordURL.path) else {
            logger.error("更新草稿失败，record.json 不存在: \(id)")
            return false
        }

        do {
            let data = try Data(contentsOf: recordURL)
            let oldRecord = try JSONDecoder().decode(SessionRecord.self, from: data)

            let ocrText = audioResponse.text
            let ocrTextSegments = audioResponse.recognizedTexts ?? []
            let audioData = audioResponse.audioData ?? Data()
            let audioFormat = audioResponse.format.isEmpty ? "mp3" : audioResponse.format

            // 处理LLM生成的名称：保留日期前缀"yy.MM.dd "，替换后半部分
            let updatedName: String
            if let storyName = audioResponse.storyName, !storyName.isEmpty {
                // 生成默认日期前缀（当前日期）
                let formatter = DateFormatter()
                formatter.dateFormat = Constants.sessionNameDatePrefixFormat
                let defaultDatePrefix = formatter.string(from: Date())
                let normalizedStoryName = SessionRecord(
                    id: oldRecord.id,
                    name: storyName,
                    createdAt: oldRecord.createdAt,
                    updatedAt: oldRecord.updatedAt,
                    imageDataList: oldRecord.imageDataList,
                    ocrText: oldRecord.ocrText,
                    ocrTextSegments: oldRecord.ocrTextSegments,
                    audioDataBase64: oldRecord.audioDataBase64,
                    audioFormat: oldRecord.audioFormat,
                    audioSegments: oldRecord.audioSegments,
                    audioDuration: oldRecord.audioDuration,
                    ocrDuration: oldRecord.ocrDuration,
                    llmDuration: oldRecord.llmDuration,
                    ttsDuration: oldRecord.ttsDuration,
                    validImageCount: oldRecord.validImageCount,
                    totalImageCount: oldRecord.totalImageCount,
                    textLength: oldRecord.textLength,
                    audioSize: oldRecord.audioSize,
                    voiceSettings: oldRecord.voiceSettings,
                    avatarImageIndex: oldRecord.avatarImageIndex,
                    storageSize: oldRecord.storageSize,
                    makeStatus: oldRecord.makeStatus,
                    storyHighlights: oldRecord.storyHighlights,
                    hasVirtualPage: oldRecord.hasVirtualPage,
                    animationStyle: oldRecord.animationStyle,
                    coverImagePath: oldRecord.coverImagePath
                ).nameWithoutDatePrefix
                updatedName = defaultDatePrefix + normalizedStoryName
            } else {
                updatedName = oldRecord.name
            }

            let updatedRecord = SessionRecord(
                id: oldRecord.id,
                name: updatedName,
                createdAt: oldRecord.createdAt,
                updatedAt: Date(),
                imageDataList: oldRecord.imageDataList,
                ocrText: ocrText,
                ocrTextSegments: ocrTextSegments,
                audioDataBase64: "",
                audioFormat: audioFormat,
                audioSegments: audioResponse.audioSegments ?? [],
                audioDuration: audioResponse.duration,
                ocrDuration: ocrDuration,
                llmDuration: llmDuration,
                ttsDuration: ttsDuration,
                validImageCount: audioResponse.validImageCount ?? oldRecord.totalImageCount,
                totalImageCount: oldRecord.totalImageCount,
                textLength: ocrText.count,
                audioSize: audioData.count,
                voiceSettings: audioResponse.voiceSettings,
                avatarImageIndex: oldRecord.avatarImageIndex,
                storageSize: 0,
                makeStatus: .completed,
                storyHighlights: audioResponse.storyHighlights,
                hasVirtualPage: audioResponse.hasVirtualPage ?? false,
                animationStyle: oldRecord.animationStyle
            )

            // 保存音频文件
            if let audioSegments = audioResponse.audioSegments, !audioSegments.isEmpty {
                for (index, segment) in audioSegments.enumerated() {
                    guard let segmentAudioData = segment.audioData else { continue }
                    let fileIndex = segment.sequenceNumber > 0 ? segment.sequenceNumber : (index + 1)
                    let audioURL = sessionDir.appendingPathComponent("audio_\(fileIndex).\(segment.format)")
                    try segmentAudioData.write(to: audioURL)
                }
            } else if !audioData.isEmpty {
                let audioURL = sessionDir.appendingPathComponent("audio.\(audioFormat)")
                try audioData.write(to: audioURL)
            }

            // 保存 record.json
            let updatedRecordData = try JSONEncoder().encode(updatedRecord)
            try updatedRecordData.write(to: recordURL)

            // 保存 metadata.json
            let metadata = SessionRecordMetadata(from: updatedRecord)
            let metadataURL = sessionDir.appendingPathComponent("metadata.json")
            let metadataData = try JSONEncoder().encode(metadata)
            try metadataData.write(to: metadataURL)

            // 更新存储大小
            let storageSize = calculateDirectorySize(sessionDir)
            let sizeUpdatedRecord = updatedRecord.withStorageSize(storageSize)
            let sizeUpdatedRecordData = try JSONEncoder().encode(sizeUpdatedRecord)
            try sizeUpdatedRecordData.write(to: recordURL)
            let sizeUpdatedMetadata = SessionRecordMetadata(from: sizeUpdatedRecord)
            let sizeUpdatedMetadataData = try JSONEncoder().encode(sizeUpdatedMetadata)
            try sizeUpdatedMetadataData.write(to: metadataURL)

            invalidateMetadataCache()
            logger.info("草稿会话更新完成: \(oldRecord.name), id=\(id), 文本长度=\(ocrText.count), 音频大小=\(audioData.count)")
            _ = removeLocalIntegrityManifestIfExists(sessionDir: sessionDir)

            // 生成封面图片
            generateCoverForSession(sessionId: id, record: sizeUpdatedRecord)

            return true
        } catch {
            logger.error("更新草稿会话失败: \(error.localizedDescription)")
            return false
        }
    }

    /// 为会话生成封面图片
    private func generateCoverForSession(sessionId: String, record: SessionRecord) {
        // 获取第一张图片路径
        guard let firstImagePath = firstImagePath(for: sessionId) else {
            logger.warning("无法生成封面，第一张图片不存在: sessionId=\(sessionId)")
            return
        }

        let coverManager = CoverImageManager()

        Task {
            do {
                let coverPath = try await coverManager.generateCover(sessionId: sessionId, firstImagePath: firstImagePath)

                // 更新 SessionRecord 的 coverImagePath
                let updatedRecord = record.withCoverImagePath(coverPath)

                // 保存更新后的 record.json
                let sessionDir = self.sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
                let recordURL = sessionDir.appendingPathComponent("record.json")
                let recordData = try JSONEncoder().encode(updatedRecord)
                try recordData.write(to: recordURL)

                // 保存更新后的 metadata.json
                let metadata = SessionRecordMetadata(from: updatedRecord)
                let metadataURL = sessionDir.appendingPathComponent("metadata.json")
                let metadataData = try JSONEncoder().encode(metadata)
                try metadataData.write(to: metadataURL)

                self.invalidateMetadataCache()
                self.logger.info("封面生成并保存成功: sessionId=\(sessionId), path=\(coverPath)")
                _ = self.removeLocalIntegrityManifestIfExists(sessionDir: sessionDir)
            } catch {
                self.logger.error("封面生成失败: sessionId=\(sessionId), error=\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 更新会话记录

    /// 替换会话中的单张图片，不重跑 OCR / LLM / TTS。
    /// - Parameters:
    ///   - sessionId: 会话 ID
    ///   - index: 图片索引
    ///   - image: 新图片
    /// - Returns: 是否替换成功
    func replaceSessionImage(sessionId: String, index: Int, image: UIImage) -> Bool {
        if isBundledDefaultSession(sessionId) {
            logger.warning("内置默认会话不可更新图片")
            return false
        }
        guard let record = loadSession(id: sessionId) else {
            logger.error("替换会话图片失败，记录不存在: \(sessionId)")
            return false
        }
        guard index >= 0, index < record.totalImageCount else {
            logger.error("替换会话图片失败，索引越界: sessionId=\(sessionId), index=\(index)")
            return false
        }
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let maxDimension = Constants.ImageDisplay.saveImageMaxPixel
        var images: [UIImage] = []

        for currentIndex in 0..<record.totalImageCount {
            if currentIndex == index {
                let normalized = Self.downsampleImageToMaxPixel(
                    image,
                    maxPixelLength: Int(Constants.ImageDisplay.saveImageMaxPixel)
                ) ?? image
                images.append(normalized)
                continue
            }

            guard let existingImage = loadImage(
                sessionId: sessionId,
                index: currentIndex,
                maxDimension: maxDimension
            ) else {
                logger.error("替换会话图片失败，旧图片加载失败: sessionId=\(sessionId), index=\(currentIndex)")
                return false
            }
            images.append(existingImage)
        }

        let shouldResetArtwork = index == 0
        if shouldResetArtwork {
            resetSessionArtworkIfNeeded(
                sessionDir: sessionDir,
                sessionId: sessionId,
                removeAvatar: true,
                removeCover: true
            )
        }

        let updatedRecord = SessionRecord(
            id: record.id,
            name: record.name,
            createdAt: record.createdAt,
            updatedAt: Date(),
            images: images,
            ocrText: record.ocrText,
            ocrTextSegments: record.ocrTextSegments,
            audioData: record.getAudioData() ?? Data(),
            audioFormat: record.audioFormat,
            audioSegments: record.audioSegments,
            audioDuration: record.audioDuration,
            ocrDuration: record.ocrDuration,
            llmDuration: record.llmDuration,
            ttsDuration: record.ttsDuration,
            validImageCount: record.validImageCount,
            voiceSettings: record.voiceSettings,
            avatarImageIndex: shouldResetArtwork ? 0 : record.avatarImageIndex,
            storageSize: record.storageSize,
            makeStatus: record.makeStatus,
            storyHighlights: record.storyHighlights,
            hasVirtualPage: record.hasVirtualPage,
            animationStyle: record.animationStyle,
            coverImagePath: shouldResetArtwork ? nil : record.coverImagePath
        )

        let result = saveSession(updatedRecord)
        if result.success {
            invalidateMetadataCache()
            invalidateImageLoadCache()
            _ = removeLocalIntegrityManifestIfExists(sessionDir: sessionDir)
            logger.info("会话图片替换成功: sessionId=\(sessionId), index=\(index)")
        } else {
            logger.error("替换会话图片失败: sessionId=\(sessionId), index=\(index)")
        }
        return result.success
    }
    
    /// 更新会话记录（名称、头像等可选项，仅更新传入的非 nil 参数）
    /// - Parameters:
    ///   - id: 会话记录ID
    ///   - name: 新名称（nil 表示不修改）
    ///   - avatarImageIndex: 头像图片索引（nil 表示不修改）
    /// - Returns: 更新是否成功
    func updateSession(id: String, name: String? = nil, avatarImageIndex: Int? = nil, animationStyle: AnimationStyle? = nil) -> Bool {
        // 内置默认会话不可更新
        if isBundledDefaultSession(id) {
            logger.warning("内置默认会话不可更新")
            return false
        }
        guard let record = loadSession(id: id) else {
            return false
        }

        let newName = name?.trimmingCharacters(in: .whitespaces) ?? record.name
        guard !newName.isEmpty else { return false }

        let newAvatarIndex: Int
        if let idx = avatarImageIndex {
            newAvatarIndex = min(max(0, idx), record.totalImageCount > 0 ? record.totalImageCount - 1 : 0)
        } else {
            newAvatarIndex = record.avatarImageIndex
        }

        let newAnimationStyle = animationStyle ?? record.animationStyle

        let updatedRecord = SessionRecord(
            id: record.id,
            name: newName,
            createdAt: record.createdAt,
            updatedAt: Date(),
            imageDataList: record.imageDataList,
            ocrText: record.ocrText,
            ocrTextSegments: record.ocrTextSegments,
            audioDataBase64: record.getAudioData()?.base64EncodedString() ?? record.audioDataBase64,
            audioFormat: record.audioFormat,
            audioSegments: record.audioSegments,
            audioDuration: record.audioDuration,
            ocrDuration: record.ocrDuration,
            llmDuration: record.llmDuration,
            ttsDuration: record.ttsDuration,
            validImageCount: record.validImageCount,
            totalImageCount: record.totalImageCount,
            textLength: record.textLength,
            audioSize: record.audioSize,
            voiceSettings: record.voiceSettings,
            avatarImageIndex: newAvatarIndex,
            storageSize: record.storageSize,
            makeStatus: record.makeStatus,
            storyHighlights: record.storyHighlights,
            hasVirtualPage: record.hasVirtualPage,
            animationStyle: newAnimationStyle
        )

        let result = saveSession(updatedRecord)
        if result.success {
            // 名称变更影响日期/系列派生（未播记录改日期等）：发布元数据更新供首页/计划页与自动重生成消费
            NotificationCenter.default.post(
                name: Constants.NotificationNames.sessionMetadataDidUpdate,
                object: nil,
                userInfo: ["sessionId": id]
            )
        }
        return result.success
    }

    // MARK: - 删除会话记录
    
    /// 删除会话记录
    /// - Parameter id: 会话记录ID
    /// - Returns: 删除是否成功
    func deleteSession(id: String) -> Bool {
        // 内置默认会话不可删除
        if isBundledDefaultSession(id) {
            logger.warning("内置默认会话不可删除")
            return false
        }
        
        let sessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        
        // 读取记录名称用于日志
        let metadataURL = sessionDir.appendingPathComponent("metadata.json")
        let sessionName: String
        if let data = try? Data(contentsOf: metadataURL),
           let metadata = try? JSONDecoder().decode(SessionRecordMetadata.self, from: data) {
            sessionName = metadata.name
        } else {
            sessionName = id
        }
        
        do {
            try fileManager.removeItem(at: sessionDir)
            invalidateMetadataCache()
            invalidateHomeCardCoverCache(sessionId: id)
            logger.info("删除会话记录成功: \(sessionName)")
            return true
        } catch {
            logger.error("删除会话记录失败: \(sessionName), 错误: \(error.localizedDescription)")
            return false
        }
    }
    
    // MARK: - 清空所有会话记录

    /// 清空所有会话记录
    /// - Returns: 结果，包含是否全部成功、成功数量、错误描述
    func clearAllSessions() -> (success: Bool, count: Int, errorMessage: String?) {
        let allMetadata = getAllSessionMetadata(caller: "清空记录")
        var successCount = 0
        var failedCount = 0

        for metadata in allMetadata {
            let sessionDir = sessionsDirectory.appendingPathComponent(metadata.id, isDirectory: true)
            do {
                try fileManager.removeItem(at: sessionDir)
                successCount += 1
            } catch {
                logger.error("删除会话记录失败: \(metadata.name), 错误: \(error.localizedDescription)")
                failedCount += 1
            }
        }

        invalidateMetadataCache()
        logger.info("清空会话记录完成: 成功 \(successCount) 个，失败 \(failedCount) 个")
        if failedCount > 0 {
            return (false, successCount, "共 \(allMetadata.count) 个，清空成功 \(successCount) 个，失败 \(failedCount) 个")
        }
        return (true, successCount, nil)
    }

    // MARK: - 获取存储统计信息
    
    /// 获取所有会话记录的总大小（字节）
    /// - Returns: 总大小（字节）
    func getTotalStorageSize() -> Int64 {
        var totalSize: Int64 = 0
        
        do {
            let contents = try fileManager.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey], options: [])
            
            for url in contents {
                if let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) {
                    if resourceValues.isDirectory == true {
                        // 递归计算目录大小
                        totalSize += calculateDirectorySize(url)
                    } else if let fileSize = resourceValues.fileSize {
                        totalSize += Int64(fileSize)
                    }
                }
            }
        } catch {
            logger.error("计算存储大小失败: \(error.localizedDescription)")
        }
        
        return totalSize
    }
    
    /// 获取指定会话记录的存储大小
    /// - Parameter id: 会话记录ID
    /// - Returns: 存储大小（字节），如果不存在则返回nil
    func getSessionStorageSize(id: String) -> Int64? {
        let sessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        guard fileManager.fileExists(atPath: sessionDir.path) else {
            return nil
        }
        return calculateDirectorySize(sessionDir)
    }

    func transferEstimatedSize(sessionIDs: [String], mode: TransferMode) -> Int64 {
        sessionIDs.reduce(Int64(0)) { total, id in
            switch mode {
            case .full, .fullWithStats:
                guard let size = getSessionStorageSize(id: id) else {
                    logger.warning("传输大小估算跳过不存在记录: \(id)")
                    return total
                }
                return total + size
            case .playOnly:
                let historyURL = sessionsDirectory
                    .appendingPathComponent(id, isDirectory: true)
                    .appendingPathComponent("history.json")
                guard let fileSize = try? historyURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                    logger.warning("播放记录传输大小估算跳过缺失历史: \(id)")
                    return total
                }
                return total + Int64(fileSize)
            }
        }
    }

    /// 递归计算目录大小
    private func calculateDirectorySize(_ url: URL) -> Int64 {
        var totalSize: Int64 = 0
        
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: []) else {
            return 0
        }
        
        for case let fileURL as URL in enumerator {
            if let resourceValues = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
               let fileSize = resourceValues.fileSize {
                totalSize += Int64(fileSize)
            }
        }
        
        return totalSize
    }
    
    // MARK: - 修复目录权限
    
    /// 修复会话记录目录内所有文件和子目录的权限
    /// - Parameter sessionDir: 会话记录目录
    private func fixSessionDirectoryPermissions(_ sessionDir: URL) {
        guard let enumerator = fileManager.enumerator(
            at: sessionDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isExcludedFromBackupKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        
        for case let url as URL in enumerator {
            // 先检查当前权限
            if let currentValues = try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]),
               currentValues.isExcludedFromBackup == false {
                // 权限已经正确，跳过
                continue
            }
            
            // 权限不正确，需要修复
            var mutableURL = url
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = false
            try? mutableURL.setResourceValues(resourceValues)
        }
    }

    // MARK: - 修复音频时长

    /// 修复所有会话记录的音频时长（一次性任务，仅在未执行过时运行）
    /// 使用 UserDefaults 标记避免重复执行
    func fixAudioDurationForAllSessionsIfNeeded() {
        let key = "PhotoTTS.AudioDurationFixCompleted"
        guard !UserDefaults.standard.bool(forKey: key) else {
            logger.info("音频时长修复已执行过，跳过")
            return
        }

        _ = fixAudioDurationForAllSessions()
        UserDefaults.standard.set(true, forKey: key)
        logger.info("音频时长修复任务完成，标记已执行")
    }

    /// 修复所有会话记录的音频时长（一次性任务）
    /// 遍历所有会话目录，读取音频文件，使用 AVAudioPlayer 计算正确时长，更新 metadata.json 和 record.json
    /// - Returns: 修复结果（成功数、跳过数、失败数）
    @discardableResult
    func fixAudioDurationForAllSessions() -> (fixed: Int, skipped: Int, failed: Int) {
        logger.info("开始修复所有会话记录的音频时长...")
        var fixed = 0, skipped = 0, failed = 0

        // 获取所有会话目录
        guard let sessionDirs = try? fileManager.contentsOfDirectory(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            logger.warning("无法读取会话目录")
            return (0, 0, 1)
        }

        for sessionDir in sessionDirs {
            let sessionId = sessionDir.lastPathComponent

            // 跳过内置默认会话
            if sessionId == Constants.DefaultSession.id {
                skipped += 1
                continue
            }

            let result = fixAudioDuration(sessionId: sessionId)
            switch result {
            case .fixed:
                fixed += 1
            case .skipped:
                skipped += 1
            case .failed:
                failed += 1
            }
        }

        // 刷新缓存
        invalidateMetadataCache()

        logger.info("音频时长修复完成: 成功=\(fixed), 跳过=\(skipped), 失败=\(failed)")
        return (fixed, skipped, failed)
    }

    /// 修复单个会话的音频时长
    /// - Parameter sessionId: 会话ID
    /// - Returns: 修复结果
    @discardableResult
    func fixAudioDuration(sessionId: String) -> FixResult {
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let recordURL = sessionDir.appendingPathComponent("record.json")
        let metadataURL = sessionDir.appendingPathComponent("metadata.json")

        // 检查目录和文件是否存在
        guard fileManager.fileExists(atPath: sessionDir.path) else {
            logger.warning("会话目录不存在: \(sessionId)")
            return .skipped
        }

        // 读取现有 record.json 获取音频格式
        guard let recordData = try? Data(contentsOf: recordURL),
              var record = try? JSONDecoder().decode(SessionRecord.self, from: recordData) else {
            logger.warning("无法读取 record.json: \(sessionId)")
            return .failed
        }

        // 构建音频文件路径
        let audioFormat = record.audioFormat.isEmpty ? "mp3" : record.audioFormat
        let audioURL = sessionDir.appendingPathComponent("audio.\(audioFormat)")

        guard fileManager.fileExists(atPath: audioURL.path) else {
            logger.info("音频文件不存在，跳过: \(sessionId)")
            return .skipped
        }

        // 使用 AVAudioPlayer 计算正确时长
        let correctDuration = Self.getAudioDuration(from: audioURL)

        guard correctDuration > 0 else {
            logger.warning("无法获取音频时长: \(sessionId)")
            return .failed
        }

        // 检查是否需要修复（差异超过 1 秒）
        let currentDuration = record.audioDuration
        guard abs(currentDuration - correctDuration) > 1.0 else {
            return .skipped
        }

        // 更新 record.json
        record = SessionRecord(
            id: record.id,
            name: record.name,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            imageDataList: record.imageDataList,
            ocrText: record.ocrText,
            ocrTextSegments: record.ocrTextSegments,
            audioDataBase64: record.audioDataBase64,
            audioFormat: record.audioFormat,
            audioDuration: correctDuration,
            ocrDuration: record.ocrDuration,
            llmDuration: record.llmDuration,
            ttsDuration: record.ttsDuration,
            validImageCount: record.validImageCount,
            totalImageCount: record.totalImageCount,
            textLength: record.textLength,
            audioSize: record.audioSize,
            voiceSettings: record.voiceSettings,
            avatarImageIndex: record.avatarImageIndex,
            storageSize: record.storageSize,
            makeStatus: record.makeStatus,
            storyHighlights: record.storyHighlights,
            hasVirtualPage: record.hasVirtualPage,
            animationStyle: record.animationStyle
        )

        do {
            let updatedRecordData = try JSONEncoder().encode(record)
            try updatedRecordData.write(to: recordURL)

            // 更新 metadata.json
            let metadata = SessionRecordMetadata(from: record)
            let metadataData = try JSONEncoder().encode(metadata)
            try metadataData.write(to: metadataURL)

            logger.info("修复音频时长: \(sessionId), 旧值=\(String(format: "%.1f", currentDuration))s, 新值=\(String(format: "%.1f", correctDuration))s")
            return .fixed
        } catch {
            logger.error("写入文件失败: \(sessionId), \(error.localizedDescription)")
            return .failed
        }
    }

    /// 从音频文件计算时长
    /// - Parameter url: 音频文件 URL
    /// - Returns: 音频时长（秒），失败返回 0
    private static func getAudioDuration(from url: URL) -> TimeInterval {
        guard let player = try? AVAudioPlayer(contentsOf: url) else {
            return 0
        }
        let duration = player.duration
        return duration > 0 ? duration : 0
    }

    /// 修复结果枚举
    enum FixResult {
        case fixed
        case skipped
        case failed
    }

    // MARK: - 导出会话记录

    /// 导出单条会话记录到指定目录
    /// 导出结构：destinationURL/<记录名称>/（目录名与全量导出时单条记录目录命名习惯一致）
    /// - Parameters:
    ///   - id: 会话记录ID
    ///   - destinationURL: 目标父目录URL（方法会在其中创建以记录名称命名的子目录）
    /// - Returns: 导出结果
    func exportSession(
        id: String,
        to destinationURL: URL,
        historyMode: ExportHistoryMode = .trimPlayEvents,
        onProgress: ((SessionExportProgress) -> Void)? = nil
    ) -> (success: Bool, size: Int64?, errorMessage: String?) {
        // 内置默认会话不可导出
        if isBundledDefaultSession(id) {
            logger.warning("内置默认会话不可导出")
            return (false, nil, "内置默认会话不可导出")
        }
        let sessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
        guard fileManager.fileExists(atPath: sessionDir.path) else {
            return (false, nil, "会话目录不存在: \(id)")
        }
        // 读取记录名称，用 sanitizeFolderName 处理后作为目录名，与全量导出命名习惯一致
        // 在 do 块外读取，确保 catch 中也能使用名称记日志
        let metadataURL = sessionDir.appendingPathComponent("metadata.json")
        let sessionName: String
        if let metadataData = try? Data(contentsOf: metadataURL),
           let metadata = try? JSONDecoder().decode(SessionRecordMetadata.self, from: metadataData) {
            sessionName = metadata.name
        } else {
            sessionName = id
        }
        do {
            onProgress?(SessionExportProgress(
                message: "正在准备导出「\(sessionName)」",
                completedCount: 0,
                totalCount: 1
            ))
            try fileManager.createDirectory(at: destinationURL, withIntermediateDirectories: true)
            let folderName = sanitizeFolderName(sessionName)
            let targetDir = destinationURL.appendingPathComponent(folderName, isDirectory: true)
            if fileManager.fileExists(atPath: targetDir.path) {
                try fileManager.removeItem(at: targetDir)
            }
            let size = try copySessionSnapshotForExport(
                from: sessionDir,
                to: targetDir,
                historyMode: historyMode
            )
            onProgress?(SessionExportProgress(
                message: "已完成 1/1，正在生成保存项",
                completedCount: 1,
                totalCount: 1
            ))
            logger.info("单条会话记录导出成功: \(sessionName), 文件夹: \(folderName), 大小: \(self.formatStorageSize(size))")
            return (true, size, nil)
        } catch {
            logger.error("单条会话记录导出失败: \(sessionName), 错误: \(error.localizedDescription)")
            return (false, nil, error.localizedDescription)
        }
    }

    /// 导出选中的会话记录到指定目录
    /// 导出结构：
    ///   PhotoTTS_YYMMDD 或 PhotoTTS-P_YYMMDD/
    ///     - export_manifest.json (导出清单，包含版本、导出时间、会话列表等)
    ///     - Sessions/ (选中的会话记录目录)
    ///       - {session_id_1}/
    ///       - {session_id_2}/
    ///       - ...
    /// - Parameters:
    ///   - sessionIDs: 要导出的会话 ID 列表
    ///   - destinationURL: 目标目录 URL（用户选择的目录）
    ///   - isAllSelected: 是否选中了全部记录（用于决定导出目录命名）
    /// - Returns: 导出结果
    func exportSelectedSessions(
        _ sessionIDs: [String],
        to destinationURL: URL,
        isAllSelected: Bool = false,
        integrityReason: String = "批量导出",
        historyMode: ExportHistoryMode = .trimPlayEvents,
        onProgress: ((SessionExportProgress) -> Void)? = nil
    ) -> (success: Bool, sessionCount: Int, totalSize: Int64, errorMessage: String?) {
        do {
            // 生成导出目录名称：全选时用 PhotoTTS_YYMMDD，部分选择时用 PhotoTTS-P_YYMMDD
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "yyMMdd"
            let dateStr = dateFormatter.string(from: Date())
            let exportDirName = isAllSelected ? "PhotoTTS_\(dateStr)" : "PhotoTTS-P_\(dateStr)"
            let exportDir = destinationURL.appendingPathComponent(exportDirName, isDirectory: true)
            
            // 创建导出目录
            try fileManager.createDirectory(at: exportDir, withIntermediateDirectories: true)
            
            var exportedCount = 0
            var totalSize: Int64 = 0
            var exportedSessions: [ExportSessionInfo] = []
            let validSessionIDs = sessionIDs.filter { id in
                !isBundledDefaultSession(id) &&
                fileManager.fileExists(atPath: sessionsDirectory.appendingPathComponent(id, isDirectory: true).path)
            }
            let totalExportCount = validSessionIDs.count

            onProgress?(SessionExportProgress(
                message: totalExportCount > 0 ? "正在准备导出 0/\(totalExportCount)" : "正在准备导出",
                completedCount: 0,
                totalCount: max(totalExportCount, 1)
            ))
            
            // 确保 Sessions 导出目录存在
            let sessionsExportDir = exportDir.appendingPathComponent("Sessions", isDirectory: true)
            if !fileManager.fileExists(atPath: sessionsExportDir.path) {
                try fileManager.createDirectory(at: sessionsExportDir, withIntermediateDirectories: true)
            }
            
            // 复制每个选中的会话记录目录
            for id in validSessionIDs {
                let sourceSessionDir = sessionsDirectory.appendingPathComponent(id, isDirectory: true)
                
                // 读取元数据获取名称
                let metadataURL = sourceSessionDir.appendingPathComponent("metadata.json")
                guard let metadataData = try? Data(contentsOf: metadataURL),
                      let metadata = try? JSONDecoder().decode(SessionRecordMetadata.self, from: metadataData) else {
                    continue
                }
                
                // 计算合法的文件夹名，处理名称冲突
                let baseFolderName = sanitizeFolderName(metadata.name)
                var folderName = baseFolderName
                var collisionIndex = 1
                while fileManager.fileExists(atPath: sessionsExportDir.appendingPathComponent(folderName).path) {
                    folderName = "\(baseFolderName)_\(collisionIndex)"
                    collisionIndex += 1
                }
                let targetSessionDir = sessionsExportDir.appendingPathComponent(folderName, isDirectory: true)
                let nextCount = exportedCount + 1

                onProgress?(SessionExportProgress(
                    message: "正在准备 \(nextCount)/\(max(totalExportCount, 1))：\(metadata.name)",
                    completedCount: exportedCount,
                    totalCount: max(totalExportCount, 1)
                ))
                
                let sessionSize = try copySessionSnapshotForExport(
                    from: sourceSessionDir,
                    to: targetSessionDir,
                    historyMode: historyMode
                )
                totalSize += sessionSize
                exportedCount += 1
                
                exportedSessions.append(ExportSessionInfo(
                    id: metadata.id,
                    name: metadata.name,
                    createdAt: metadata.createdAt,
                    size: sessionSize,
                    folderName: folderName
                ))

                onProgress?(SessionExportProgress(
                    message: "已完成 \(exportedCount)/\(max(totalExportCount, 1))，正在继续准备",
                    completedCount: exportedCount,
                    totalCount: max(totalExportCount, 1)
                ))
                
                logger.info("导出会话记录：\(metadata.name), 文件夹：\(folderName) (\(self.formatStorageSize(sessionSize)))")
            }
            
            // 创建导出清单文件
            let manifest = ExportManifest(
                version: "1.0",
                exportDate: Date(),
                appName: "PhotoTTS",
                totalSessions: exportedCount,
                totalSize: totalSize,
                sessions: exportedSessions
            )
            
            let manifestData = try JSONEncoder().encode(manifest)
            let manifestURL = exportDir.appendingPathComponent("export_manifest.json")
            try manifestData.write(to: manifestURL)
            
            // 创建导出说明文件
            var sessionNameList = ""
            if !exportedSessions.isEmpty {
                let sortedSessions = exportedSessions.sorted { $0.name > $1.name }
                sessionNameList = "\n\n会话列表（按名称倒序）：\n"
                for (index, session) in sortedSessions.enumerated() {
                    sessionNameList += "\(index + 1). \(session.name)\n"
                }
            }
            
            let readmeContent = """
            PhotoTTS 会话记录导出包
            ======================
            
            导出时间：\(manifest.formattedExportDate)
            会话数量：\(exportedCount) 个
            总大小：\(self.formatStorageSize(totalSize))\(sessionNameList)
            
            目录结构：
            - export_manifest.json: 导出清单（包含所有会话的元数据）
            - Sessions/: 会话记录目录
              - {session_id}/: 每个会话记录的完整数据
            
            导入说明：
            将来可以通过 PhotoTTS 应用的导入功能，选择此目录进行导入。
            导入时会自动解析 export_manifest.json 并恢复所有会话记录。
            
            版本：\(manifest.version)
            """
            let readmeURL = exportDir.appendingPathComponent("README.txt")
            try readmeContent.write(to: readmeURL, atomically: true, encoding: .utf8)
            
            // 设置导出目录属性
            var mutableExportDir = exportDir
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = false
            try? mutableExportDir.setResourceValues(resourceValues)

            onProgress?(SessionExportProgress(
                message: "导出准备完成，正在打开保存框",
                completedCount: max(exportedCount, 1),
                totalCount: max(totalExportCount, 1)
            ))
            
            logger.info("导出完成：\(exportedCount) 个会话记录，总大小：\(self.formatStorageSize(totalSize))")
            logger.info("导出位置：\(exportDir.path)")
            
            return (true, exportedCount, totalSize, nil)
            
        } catch {
            logger.error("导出会话记录失败：\(error.localizedDescription)")
            return (false, 0, 0, error.localizedDescription)
        }
    }

    private func sanitizeExportedHistory(in sessionDir: URL, mode: ExportHistoryMode) throws {
        guard mode == .trimPlayEvents else {
            return
        }
        let historyURL = sessionDir.appendingPathComponent(Self.historyFileName)
        guard fileManager.fileExists(atPath: historyURL.path) else {
            return
        }

        let data = try Data(contentsOf: historyURL)
        var history = try historyDecoder.decode(SessionHistory.self, from: data)
        history.playEvents = []
        let sanitizedData = try historyEncoder.encode(history)
        try sanitizedData.write(to: historyURL)
    }
    
    /// 导出所有会话记录到指定目录（全量导出，委托给 exportSelectedSessions）
    /// - Parameter destinationURL: 目标目录 URL（用户选择的目录）
    /// - Returns: 导出结果
    func exportAllSessions(
        to destinationURL: URL,
        historyMode: ExportHistoryMode = .trimPlayEvents,
        onProgress: ((SessionExportProgress) -> Void)? = nil
    ) -> (success: Bool, sessionCount: Int, totalSize: Int64, errorMessage: String?) {
        let allMetadata = getAllSessionMetadata(caller: "全量导出")
        let allIDs = allMetadata.map { $0.id }
        return exportSelectedSessions(
            allIDs,
            to: destinationURL,
            isAllSelected: true,
            integrityReason: "全量导出",
            historyMode: historyMode,
            onProgress: onProgress
        )
    }

    // MARK: - 打包播放历史（仅 history.json）

    /// 将指定 session 的 history.json 打包为 .ptarchive（仅供 PeerTransferManager 使用）
    func packageHistoryFilesOnly(_ sessionIDs: [String], to tempDir: URL) throws -> URL? {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var packagedCount = 0
        for sessionId in sessionIDs {
            let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
            let historyURL = sessionDir.appendingPathComponent(Self.historyFileName)
            guard fileManager.fileExists(atPath: historyURL.path) else { continue }

            // 在 tempDir 下创建 {sessionId}/history.json
            let destDir = tempDir.appendingPathComponent(sessionId, isDirectory: true)
            try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)
            let destURL = destDir.appendingPathComponent(Self.historyFileName)
            try fileManager.copyItem(at: historyURL, to: destURL)
            packagedCount += 1
        }

        guard packagedCount > 0 else { return nil }

        // 复用 PeerTransferManager 的归档基础设施
        return try PeerTransferManager.shared.archiveDirectory(source: tempDir)
    }

    /// 接收方：解压 history.json 包并覆盖本地对应 session 的历史记录
    func applyHistoryPackage(from archiveURL: URL, existingSessionIDs: Set<String>) -> (received: Int, skipped: Int) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(Constants.PeerTransfer.zipTempPrefix + UUID().uuidString)

        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try PeerTransferManager.shared.unarchiveFile(source: archiveURL, destination: tempDir)
            let result = applyHistoryPackageFromUnpackedDirectory(tempDir, existingSessionIDs: existingSessionIDs)
            try? fileManager.removeItem(at: tempDir)
            return result
        } catch {
            os.Logger.sessionRecord.error("应用历史记录包失败: \(error.localizedDescription)")
            try? fileManager.removeItem(at: tempDir)
            return (0, 0)
        }
    }

    /// 接收方：从已解压目录中覆盖本地对应 session 的历史记录
    func applyHistoryPackageFromUnpackedDirectory(_ unpackedDirectory: URL, existingSessionIDs: Set<String>) -> (received: Int, skipped: Int) {
        var received = 0
        var skipped = 0

        if let contents = try? fileManager.contentsOfDirectory(at: unpackedDirectory, includingPropertiesForKeys: [.isDirectoryKey]) {
            for item in contents {
                let resourceValues = try? item.resourceValues(forKeys: [.isDirectoryKey])
                guard resourceValues?.isDirectory == true else { continue }

                let sessionId = item.lastPathComponent
                guard existingSessionIDs.contains(sessionId) else {
                    logger.info("跳过接收播放记录（本地记录不存在）: session=\(sessionId)")
                    skipped += 1
                    continue
                }

                let historyURL = item.appendingPathComponent(Self.historyFileName)
                guard fileManager.fileExists(atPath: historyURL.path) else {
                    logger.warning("跳过接收播放记录（缺少 history.json）: session=\(sessionId)")
                    skipped += 1
                    continue
                }

                guard let data = try? Data(contentsOf: historyURL) else {
                    logger.warning("跳过接收播放记录（读取 history.json 失败）: session=\(sessionId)")
                    skipped += 1
                    continue
                }

                guard let history = try? historyDecoder.decode(SessionHistory.self, from: data) else {
                    logger.warning("跳过接收播放记录（解析 history.json 失败）: session=\(sessionId)")
                    skipped += 1
                    continue
                }

                saveSessionHistory(sessionId: sessionId, history: history)
                received += 1
            }
        }

        return (received, skipped)
    }

    func importTransferredSessionsRecoveringPartials(from unpackedDirectory: URL) -> SessionImportResult {
        let sourceSessionsDir: URL
        let candidateSessionsDir = unpackedDirectory.appendingPathComponent("Sessions", isDirectory: true)
        if fileManager.fileExists(atPath: candidateSessionsDir.path) {
            sourceSessionsDir = candidateSessionsDir
        } else {
            sourceSessionsDir = unpackedDirectory
        }

        let existingMetadata = getAllSessionMetadata(caller: "传输中断恢复", forceRefresh: true)
        var existingIDs = Set(existingMetadata.map { $0.id })
        var importedCount = 0
        var skippedCount = 0
        var duplicateCount = 0
        var totalSize: Int64 = 0
        var skipReasonCounts: [SessionImportSkipReason: Int] = [:]

        let sessionDirectories = findTransferredSessionDirectories(in: sourceSessionsDir)
        guard !sessionDirectories.isEmpty else {
            return .failure("未找到可恢复的记录")
        }

        for sourceSessionDir in sessionDirectories {
            let validationResult = validateTransferredSessionDirectory(sourceSessionDir)
            guard case .valid(let recoveredId, let recoveredName) = validationResult else {
                if case .invalid(let reason) = validationResult {
                    logger.warning("跳过恢复传输记录: session=\(sourceSessionDir.lastPathComponent), reason=\(reason)")
                    incrementSkipReason(classifyValidationFailure(reason: reason), counts: &skipReasonCounts)
                }
                skippedCount += 1
                continue
            }

            let recoveredRecord = (id: recoveredId, name: recoveredName)

            if existingIDs.contains(recoveredRecord.id) {
                let sourceHistoryURL = sourceSessionDir.appendingPathComponent(Self.historyFileName)
                if fileManager.fileExists(atPath: sourceHistoryURL.path),
                   let data = try? Data(contentsOf: sourceHistoryURL),
                   let history = try? historyDecoder.decode(SessionHistory.self, from: data) {
                    saveSessionHistory(sessionId: recoveredRecord.id, history: history)
                }
                logger.info("跳过恢复传输记录（ID重复）: \(recoveredRecord.name)")
                duplicateCount += 1
                incrementSkipReason(.duplicateID, counts: &skipReasonCounts)
                continue
            }

            let targetSessionDir = sessionsDirectory.appendingPathComponent(recoveredRecord.id, isDirectory: true)
            do {
                try fileManager.copyItem(at: sourceSessionDir, to: targetSessionDir)
                var mutableSessionDir = targetSessionDir
                var resourceValues = URLResourceValues()
                resourceValues.isExcludedFromBackup = false
                try? mutableSessionDir.setResourceValues(resourceValues)
                fixSessionDirectoryPermissions(targetSessionDir)

                _ = removeLocalIntegrityManifestIfExists(sessionDir: targetSessionDir)
                let sessionSize = calculateDirectorySize(targetSessionDir)
                updateStorageSizeInFiles(sessionDir: targetSessionDir, size: sessionSize)
                totalSize += sessionSize
                importedCount += 1
                existingIDs.insert(recoveredRecord.id)
                logger.info("恢复已传输会话记录: \(recoveredRecord.name) (\(self.formatStorageSize(sessionSize)))")
            } catch {
                logger.error("恢复已传输会话记录失败: \(recoveredRecord.name), 错误: \(error.localizedDescription)")
                skippedCount += 1
                incrementSkipReason(.copyFailed, counts: &skipReasonCounts)
            }
        }

        invalidateMetadataCache()
        return .success(
            importedCount: importedCount,
            skippedCount: skippedCount,
            duplicateCount: duplicateCount,
            totalSize: totalSize,
            skipReasonCounts: skipReasonCounts
        )
    }

    private func findTransferredSessionDirectories(in sourceDirectory: URL) -> [URL] {
        var sessionDirectories: [URL] = []
        if let enumerator = fileManager.enumerator(at: sourceDirectory, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let fileURL as URL in enumerator {
                guard fileURL.lastPathComponent == "record.json" else { continue }
                sessionDirectories.append(fileURL.deletingLastPathComponent())
            }
        }
        return sessionDirectories.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    func validateTransferredSessionDirectory(_ sourceSessionDir: URL) -> TransferredSessionValidationResult {
        let integrityURL = sourceSessionDir.appendingPathComponent(Self.integrityFileName)
        if fileManager.fileExists(atPath: integrityURL.path) {
            switch verifySessionIntegrityDetailed(sessionDir: sourceSessionDir) {
            case .valid:
                break
            case .invalid(let reason):
                logger.warning("传输记录完整性校验失败: session=\(sourceSessionDir.lastPathComponent), detail=\(reason)")
                return .invalid(reason: "完整性校验失败: \(reason)")
            }
        }

        let recordURL = sourceSessionDir.appendingPathComponent("record.json")
        let metadataURL = sourceSessionDir.appendingPathComponent("metadata.json")
        guard fileManager.fileExists(atPath: recordURL.path) else {
            return .invalid(reason: "缺少 record.json")
        }
        guard fileManager.fileExists(atPath: metadataURL.path) else {
            return .invalid(reason: "缺少 metadata.json")
        }

        guard let recordData = try? Data(contentsOf: recordURL) else {
            return .invalid(reason: "读取 record.json 失败")
        }
        guard let record = try? JSONDecoder().decode(SessionRecord.self, from: recordData) else {
            return .invalid(reason: "解析 record.json 失败")
        }
        guard let metadataData = try? Data(contentsOf: metadataURL) else {
            return .invalid(reason: "读取 metadata.json 失败")
        }
        guard let metadata = try? JSONDecoder().decode(SessionRecordMetadata.self, from: metadataData) else {
            return .invalid(reason: "解析 metadata.json 失败")
        }
        guard record.id == metadata.id else {
            return .invalid(reason: "record.json 与 metadata.json 的记录 ID 不一致")
        }

        let imagesDir = sourceSessionDir.appendingPathComponent("images", isDirectory: true)
        for index in 0..<record.totalImageCount {
            let imageURL = imagesDir.appendingPathComponent("image_\(index).jpg")
            guard fileManager.fileExists(atPath: imageURL.path) else {
                return .invalid(reason: "缺少图片文件 image_\(index).jpg")
            }
        }

        if !record.audioSegments.isEmpty {
            for (index, segment) in record.audioSegments.enumerated() {
                let fileIndex = segment.sequenceNumber > 0 ? segment.sequenceNumber : (index + 1)
                let audioURL = sourceSessionDir.appendingPathComponent("audio_\(fileIndex).\(segment.format)")
                guard fileManager.fileExists(atPath: audioURL.path) else {
                    return .invalid(reason: "缺少音频分段文件 audio_\(fileIndex).\(segment.format)")
                }
            }
        } else if record.audioSize > 0 || record.audioDuration > 0 {
            let audioURL = sourceSessionDir.appendingPathComponent("audio.\(record.audioFormat)")
            guard fileManager.fileExists(atPath: audioURL.path) else {
                return .invalid(reason: "缺少音频文件 audio.\(record.audioFormat)")
            }
        }

        return .valid(id: record.id, name: record.name)
    }

    // MARK: - 导入会话记录
    
    /// 根据所选目录自动识别并导入：若为导出包(含 export_manifest.json) 则全量导入，若为单个会话目录(含 record.json) 则仅导入该条
    /// - Parameter sourceURL: 用户选择的目录（导出包根目录 或 单个会话目录）
    /// - Returns: 导入结果
    func importSessions(from sourceURL: URL) -> SessionImportResult {
        let manifestURL = sourceURL.appendingPathComponent("export_manifest.json")
        let recordURL = sourceURL.appendingPathComponent("record.json")
        if fileManager.fileExists(atPath: manifestURL.path) {
            return importAllSessions(from: sourceURL)
        }
        if fileManager.fileExists(atPath: recordURL.path) {
            return importOneSession(from: sourceURL)
        }
        return .failure("请选择导出包目录(含 export_manifest.json) 或单个会话目录(含 record.json)")
    }
    
    /// 从导出包目录全量导入会话记录
    /// 导入结构：
    ///   PhotoTTS_YYYYMMDD/
    ///     - export_manifest.json (导出清单)
    ///     - Sessions/ (所有会话记录目录)
    ///       - {session_id_1}/
    ///       - {session_id_2}/
    ///       - ...
    /// - Parameter sourceURL: 源目录URL（用户选择的导出目录）
    /// - Returns: 导入结果
    func importAllSessions(from sourceURL: URL) -> SessionImportResult {
        // 注意：调用此方法前，调用方应该已经获取了sourceURL的安全作用域资源访问权限
        do {
            // 检查是否存在export_manifest.json
            let manifestURL = sourceURL.appendingPathComponent("export_manifest.json")
            guard fileManager.fileExists(atPath: manifestURL.path) else {
                return .failure("未找到导出清单文件(export_manifest.json)，请确保选择了正确的导出目录")
            }
            
            // 解析导出清单
            let manifestData = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(ExportManifest.self, from: manifestData)
            
            logger.info("开始导入会话记录，导出时间: \(manifest.formattedExportDate)，会话数量: \(manifest.totalSessions)")
            
            // 检查Sessions目录是否存在
            let sourceSessionsDir = sourceURL.appendingPathComponent("Sessions", isDirectory: true)
            guard fileManager.fileExists(atPath: sourceSessionsDir.path) else {
                return .failure("未找到Sessions目录，导出包可能已损坏")
            }
            
            // 获取所有现有会话ID，用于去重检测
            let existingMetadata = getAllSessionMetadata(caller: "全量导入", forceRefresh: true)
            let existingIDs = Set(existingMetadata.map { $0.id })
            
            var importedCount = 0
            var skippedCount = 0
            var duplicateCount = 0
            var totalSize: Int64 = 0
            var skipReasonCounts: [SessionImportSkipReason: Int] = [:]
            
            // 导入每个会话记录（folderName 为实际目录名；旧版包无此字段时回退为 id）
            for sessionInfo in manifest.sessions {
                let sourceSessionDir = sourceSessionsDir.appendingPathComponent(sessionInfo.folderName, isDirectory: true)
                
                // 检查源会话目录是否存在
                guard fileManager.fileExists(atPath: sourceSessionDir.path) else {
                    logger.warning("跳过会话记录（目录不存在）: \(sessionInfo.name), 文件夹: \(sessionInfo.folderName)")
                    skippedCount += 1
                    incrementSkipReason(.manifestSessionDirectoryMissing, counts: &skipReasonCounts)
                    continue
                }

                let validationResult = validateTransferredSessionDirectory(sourceSessionDir)
                guard case .valid(let validatedId, _) = validationResult,
                      validatedId == sessionInfo.id else {
                    let reason: String
                    switch validationResult {
                    case .valid:
                        reason = "导出清单中的 ID 与记录目录内的 ID 不一致"
                    case .invalid(let validationReason):
                        reason = validationReason
                    }
                    logger.warning("跳过会话记录: \(sessionInfo.name), 文件夹: \(sessionInfo.folderName), 原因: \(reason)")
                    skippedCount += 1
                    if case .valid = validationResult {
                        incrementSkipReason(.manifestRecordIDMismatch, counts: &skipReasonCounts)
                    } else {
                        incrementSkipReason(classifyValidationFailure(reason: reason), counts: &skipReasonCounts)
                    }
                    continue
                }
                
                // ID 重复：跳过会话记录本体，但覆盖播放历史
                if existingIDs.contains(sessionInfo.id) {
                    logger.info("跳过会话记录（ID重复）: \(sessionInfo.name)")
                    // 覆盖本地 history.json（播放记录）
                    let sourceHistoryURL = sourceSessionDir.appendingPathComponent(Self.historyFileName)
                    if fileManager.fileExists(atPath: sourceHistoryURL.path),
                       let data = try? Data(contentsOf: sourceHistoryURL),
                       let history = try? historyDecoder.decode(SessionHistory.self, from: data) {
                        saveSessionHistory(sessionId: sessionInfo.id, history: history)
                        logger.info("已覆盖播放记录（ID重复）: \(sessionInfo.name)")
                    }
                    duplicateCount += 1
                    incrementSkipReason(.duplicateID, counts: &skipReasonCounts)
                    continue
                }
                
                let targetSessionDir = sessionsDirectory.appendingPathComponent(sessionInfo.id, isDirectory: true)
                
                // 复制会话目录
                do {
                    try fileManager.copyItem(at: sourceSessionDir, to: targetSessionDir)
                    
                    // 设置目录和文件权限
                    var mutableSessionDir = targetSessionDir
                    var resourceValues = URLResourceValues()
                    resourceValues.isExcludedFromBackup = false
                    try? mutableSessionDir.setResourceValues(resourceValues)
                    
                    // 修复目录内所有文件和子目录的权限
                    fixSessionDirectoryPermissions(targetSessionDir)
                    
                    // 计算导入的会话大小，并更新文件内的 storageSize 元数据
                    _ = removeLocalIntegrityManifestIfExists(sessionDir: targetSessionDir)
                    let sessionSize = calculateDirectorySize(targetSessionDir)
                    updateStorageSizeInFiles(sessionDir: targetSessionDir, size: sessionSize)
                    totalSize += sessionSize
                    importedCount += 1
                    
                    logger.info("导入会话记录: \(sessionInfo.name) (\(self.formatStorageSize(sessionSize)))")
                    
                } catch {
                    logger.error("导入会话记录失败: \(sessionInfo.name), 错误: \(error.localizedDescription)")
                    skippedCount += 1
                    incrementSkipReason(.copyFailed, counts: &skipReasonCounts)
                }
            }
            
            let totalCount = manifest.sessions.count
            invalidateMetadataCache()
            logger.info("导入完成: 共 \(totalCount) 个，导入 \(importedCount) 个，ID重复跳过 \(duplicateCount) 个，其他跳过 \(skippedCount) 个，总大小: \(self.formatStorageSize(totalSize))")
            
            return .success(
                importedCount: importedCount,
                skippedCount: skippedCount,
                duplicateCount: duplicateCount,
                totalSize: totalSize,
                skipReasonCounts: skipReasonCounts
            )
            
        } catch let error as DecodingError {
            let errorMessage = "解析导出清单失败: \(error.localizedDescription)"
            logger.error("导入失败，\(errorMessage)")
            return .failure(errorMessage)
        } catch {
            logger.error("导入会话记录失败: \(error.localizedDescription)")
            return .failure(error.localizedDescription)
        }
    }
    
    /// 导入单个会话记录（用户选择的目录须直接包含 record.json）
    /// - Parameter sourceURL: 单个会话目录的 URL（其下含 record.json、可选 audio.*、images/）
    /// - Returns: 导入结果
    func importOneSession(from sourceURL: URL) -> SessionImportResult {
        let recordURL = sourceURL.appendingPathComponent("record.json")
        guard fileManager.fileExists(atPath: recordURL.path) else {
            return .failure("该目录下未找到 record.json，请选择单个会话目录")
        }
        do {
            let validationResult = validateTransferredSessionDirectory(sourceURL)
            guard case .valid(let sourceID, let sessionName) = validationResult else {
                if case .invalid(let reason) = validationResult {
                    logger.warning("跳过单条会话记录导入: 目录=\(sourceURL.lastPathComponent), 原因: \(reason)")
                }
                let reason = {
                    if case .invalid(let invalidReason) = validationResult {
                        return invalidReason
                    }
                    return ""
                }()
                return SessionImportResult(
                    success: false,
                    importedCount: 0,
                    skippedCount: 1,
                    duplicateCount: 0,
                    totalSize: 0,
                    errorMessage: "该记录目录不完整或已损坏",
                    skipReasonCounts: [classifyValidationFailure(reason: reason): 1]
                )
            }
            
            let existingMetadata = getAllSessionMetadata(caller: "单条导入", forceRefresh: true)
            let existingIDs = Set(existingMetadata.map { $0.id })
            
            // ID 重复则跳过，不导入
            if existingIDs.contains(sourceID) {
                logger.info("跳过单条会话记录（ID重复）: \(sessionName)")
                return .success(
                    importedCount: 0,
                    skippedCount: 0,
                    duplicateCount: 1,
                    totalSize: 0,
                    skipReasonCounts: [.duplicateID: 1]
                )
            }
            
            let targetSessionDir = sessionsDirectory.appendingPathComponent(sourceID, isDirectory: true)
            try fileManager.copyItem(at: sourceURL, to: targetSessionDir)
            var mutableSessionDir = targetSessionDir
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = false
            try? mutableSessionDir.setResourceValues(resourceValues)
            fixSessionDirectoryPermissions(targetSessionDir)
            // 计算导入的会话大小，并更新文件内的 storageSize 元数据
            _ = removeLocalIntegrityManifestIfExists(sessionDir: targetSessionDir)
            let sessionSize = calculateDirectorySize(targetSessionDir)
            updateStorageSizeInFiles(sessionDir: targetSessionDir, size: sessionSize)
            invalidateMetadataCache()
            logger.info("导入单条会话记录: \(sessionName) (\(self.formatStorageSize(sessionSize)))")
            return .success(importedCount: 1, skippedCount: 0, duplicateCount: 0, totalSize: sessionSize)
        } catch {
            logger.error("导入单条会话记录失败: \(error.localizedDescription)")
            return SessionImportResult(
                success: false,
                importedCount: 0,
                skippedCount: 1,
                duplicateCount: 0,
                totalSize: 0,
                errorMessage: error.localizedDescription,
                skipReasonCounts: [.copyFailed: 1]
            )
        }
    }
    
    /// 将记录名称转换为合法的文件系统文件夹名
    /// 替换 /\:*?"<>| 及控制字符，截断超长名称，空串回退为 "session"
    private func sanitizeFolderName(_ name: String) -> String {
        let invalidChars = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var sanitized = name
            .unicodeScalars
            .map { invalidChars.contains($0) ? "_" : Character($0) }
            .map { String($0) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.isEmpty { sanitized = "session" }
        // iOS/macOS 文件名最大 255 字节，预留 "_999" 后缀空间
        while sanitized.utf8.count > 240 {
            sanitized = String(sanitized.dropLast())
        }
        return sanitized
    }

    /// 更新导入后会话目录中 metadata.json 和 record.json 里的 storageSize 字段
    /// - Parameters:
    ///   - sessionDir: 目标会话目录
    ///   - size: 导入后计算的实际磁盘占用（字节）
    private func updateStorageSizeInFiles(sessionDir: URL, size: Int64) {
        let metadataURL = sessionDir.appendingPathComponent("metadata.json")
        let recordURL = sessionDir.appendingPathComponent("record.json")

        if let data = try? Data(contentsOf: metadataURL),
           let metadata = try? JSONDecoder().decode(SessionRecordMetadata.self, from: data),
           let updatedData = try? JSONEncoder().encode(metadata.withStorageSize(size)) {
            try? updatedData.write(to: metadataURL)
        }

        if let data = try? Data(contentsOf: recordURL),
           let record = try? JSONDecoder().decode(SessionRecord.self, from: data),
           let updatedData = try? JSONEncoder().encode(record.withStorageSize(size)) {
            try? updatedData.write(to: recordURL)
        }

    }

    // MARK: - 会话历史（history.json）

    private let historyEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private let historyDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// 加载指定会话的历史记录
    func loadSessionHistory(sessionId: String) -> SessionHistory {
        // 内置默认会话从 Bundle 加载历史
        if isBundledDefaultSession(sessionId) {
            let prefix = Constants.DefaultSession.bundleFilePrefix
            guard let historyURL = Bundle.main.url(forResource: "\(prefix)history", withExtension: "json"),
                  let data = try? Data(contentsOf: historyURL),
                  let history = try? historyDecoder.decode(SessionHistory.self, from: data) else {
                return SessionHistory()
            }
            return history
        }
        
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        let historyURL = sessionDir.appendingPathComponent(Self.historyFileName)
        guard fileManager.fileExists(atPath: historyURL.path),
              let data = try? Data(contentsOf: historyURL),
              let history = try? historyDecoder.decode(SessionHistory.self, from: data) else {
            return SessionHistory()
        }
        return history
    }

    /// 批量加载指定 session 的播放统计（同步方法，调用方负责后台线程调度）
    /// playCount=0 的 session 不包含在结果中
    func loadPlayStats(sessionIds: [String]) -> [String: PlayStatInfo] {
        var result: [String: PlayStatInfo] = [:]
        for sessionId in sessionIds {
            let history = loadSessionHistory(sessionId: sessionId)
            let playEvents = history.playEvents
            guard !playEvents.isEmpty else { continue }
            guard let lastPlayedAt = playEvents.map(\.timestamp).max() else { continue }
            result[sessionId] = PlayStatInfo(lastPlayedAt: lastPlayedAt, playCount: playEvents.count)
        }
        return result
    }

    /// 保存指定会话的历史记录
    func saveSessionHistory(sessionId: String, history: SessionHistory) {
        let sessionDir = sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true)
        guard fileManager.fileExists(atPath: sessionDir.path) else {
            logger.warning("保存历史失败，会话目录不存在: \(sessionId)")
            return
        }
        let historyURL = sessionDir.appendingPathComponent(Self.historyFileName)
        do {
            let data = try historyEncoder.encode(history)
            try data.write(to: historyURL)
            _ = removeLocalIntegrityManifestIfExists(sessionDir: sessionDir)
        } catch {
            logger.error("保存会话历史失败: \(error.localizedDescription)")
        }
    }

    /// 向指定会话追加一条制作事件
    func addMakeEvent(sessionId: String, timestamp: Date = Date(), identity: String) {
        // 内置默认会话不记录事件
        if isBundledDefaultSession(sessionId) { return }
        var history = loadSessionHistory(sessionId: sessionId)
        history.makeEvents.append(SessionHistoryEvent(timestamp: timestamp, identity: identity))
        history.makeEvents.sort { $0.timestamp > $1.timestamp }
        saveSessionHistory(sessionId: sessionId, history: history)
    }

    /// 向指定会话追加一条播放事件
    func addPlayEvent(sessionId: String, timestamp: Date = Date(), identity: String) {
        // 内置默认会话不记录事件
        if isBundledDefaultSession(sessionId) {
            // [Diag] 播放完成诊断：默认会话跳过
            DebugLogManager.shared.directLog("播放事件跳过: 内置默认会话 sessionId=\(sessionId)")
            return
        }
        var history = loadSessionHistory(sessionId: sessionId)
        history.playEvents.append(SessionHistoryEvent(timestamp: timestamp, identity: identity))
        history.playEvents.sort { $0.timestamp > $1.timestamp }
        // 裁剪到上限
        if history.playEvents.count > Constants.maxPlayHistoryRecords {
            history.playEvents = Array(history.playEvents.prefix(Constants.maxPlayHistoryRecords))
        }
        // [Diag] 播放完成诊断：写盘前状态
        let sessionDirExists = fileManager.fileExists(atPath: sessionsDirectory.appendingPathComponent(sessionId, isDirectory: true).path)
        DebugLogManager.shared.directLog("播放事件写盘: sessionId=\(sessionId), 目录存在=\(sessionDirExists), 事件数=\(history.playEvents.count)")
        saveSessionHistory(sessionId: sessionId, history: history)
    }

    /// 加载所有会话的历史记录（聚合），返回 (sessionId, name, history) 三元组列表
    /// 内置默认会话不参与历史聚合
    func loadAllSessionHistories() -> [(id: String, name: String, history: SessionHistory)] {
        let allMetadata = getAllSessionMetadata(caller: "历史聚合")
        var result: [(id: String, name: String, history: SessionHistory)] = []
        for metadata in allMetadata {
            // 内置默认会话不出现在播放/制作历史中
            if isBundledDefaultSession(metadata.id) { continue }
            let history = loadSessionHistory(sessionId: metadata.id)
            if !history.makeEvents.isEmpty || !history.playEvents.isEmpty {
                result.append((id: metadata.id, name: metadata.name, history: history))
            }
        }
        return result
    }

    // MARK: - 内置默认会话（Bundle 资源，用户无记录时展示）

    /// 判断是否为内置默认会话
    func isBundledDefaultSession(_ id: String) -> Bool {
        return id == Constants.DefaultSession.id
    }

    /// 从 Bundle 加载内置默认会话的元数据
    private func loadBundledDefaultSessionMetadata() -> SessionRecordMetadata? {
        let prefix = Constants.DefaultSession.bundleFilePrefix
        guard let url = Bundle.main.url(forResource: "\(prefix)metadata", withExtension: "json") else {
            return nil
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SessionRecordMetadata.self, from: data)
    }

    /// 从 Bundle 加载内置默认会话的完整记录
    private func loadBundledDefaultSession() -> SessionRecord? {
        let prefix = Constants.DefaultSession.bundleFilePrefix
        guard let recordURL = Bundle.main.url(forResource: "\(prefix)record", withExtension: "json") else {
            logger.warning("内置默认会话 record.json 不存在")
            return nil
        }
        do {
            let data = try Data(contentsOf: recordURL)
            let record = try JSONDecoder().decode(SessionRecord.self, from: data)

            // 加载音频
            let audioURL = Bundle.main.url(forResource: "\(prefix)audio", withExtension: record.audioFormat)
            let audioData: Data = audioURL.flatMap { try? Data(contentsOf: $0) } ?? Data()

            let resultRecord = SessionRecord(
                id: record.id,
                name: record.name,
                createdAt: record.createdAt,
                updatedAt: record.updatedAt,
                imageDataList: record.imageDataList,
                ocrText: record.ocrText,
                ocrTextSegments: record.ocrTextSegments,
                audioDataBase64: audioData.base64EncodedString(),
                audioFormat: record.audioFormat,
                audioDuration: record.audioDuration,
                ocrDuration: record.ocrDuration,
                llmDuration: record.llmDuration,
                ttsDuration: record.ttsDuration,
                validImageCount: record.validImageCount,
                totalImageCount: record.totalImageCount,
                textLength: record.textLength,
                audioSize: audioData.count,
                voiceSettings: record.voiceSettings,
                avatarImageIndex: record.avatarImageIndex,
                storageSize: record.storageSize,
                makeStatus: record.makeStatus,
                storyHighlights: record.storyHighlights,
                hasVirtualPage: record.hasVirtualPage,
                animationStyle: record.animationStyle
            )

            logger.info("加载内置默认会话成功: \(record.name)")
            return resultRecord
        } catch {
            logger.error("加载内置默认会话失败: \(error.localizedDescription)")
            return nil
        }
    }

    /// 更新会话记录目录中的ID（当导入时ID冲突需要生成新ID时使用）
    /// - Parameters:
    ///   - sessionDir: 会话记录目录
    ///   - newID: 新ID
    private func updateSessionID(in sessionDir: URL, newID: String) {
        do {
            // 更新record.json - 直接修改JSON中的ID字段
            let recordURL = sessionDir.appendingPathComponent("record.json")
            if fileManager.fileExists(atPath: recordURL.path),
               let recordData = try? Data(contentsOf: recordURL),
               var recordDict = try? JSONSerialization.jsonObject(with: recordData) as? [String: Any] {
                // 更新ID字段
                recordDict["id"] = newID
                
                // 写回文件
                let updatedRecordData = try JSONSerialization.data(withJSONObject: recordDict)
                try updatedRecordData.write(to: recordURL)
            }
            
            // 更新metadata.json - 直接修改JSON中的ID字段
            let metadataURL = sessionDir.appendingPathComponent("metadata.json")
            if fileManager.fileExists(atPath: metadataURL.path),
               let metadataData = try? Data(contentsOf: metadataURL),
               var metadataDict = try? JSONSerialization.jsonObject(with: metadataData) as? [String: Any] {
                // 更新ID字段
                metadataDict["id"] = newID
                
                // 写回文件
                let updatedMetadataData = try JSONSerialization.data(withJSONObject: metadataDict)
                try updatedMetadataData.write(to: metadataURL)
            }
            
        } catch {
            logger.warning("更新会话ID失败: \(error.localizedDescription)")
        }
    }
    // MARK: - 连播队列

    /// 从指定记录开始，收集同日期的后续已完成记录 ID 列表（遇到跨天记录即停止）
    /// 日期判断使用名称前缀中的日期（如 "26.03.16 小红帽" -> 2026-03-16），解析失败时回退到 createdAt
    static func buildSameDateQueue(from startId: String, in metadataList: [SessionRecordMetadata]) -> [String] {
        guard let startIndex = metadataList.firstIndex(where: { $0.id == startId }) else {
            return []
        }

        let startDate = metadataList[startIndex].namePrefixDate
        var queue: [String] = []

        for i in startIndex..<metadataList.count {
            let metadata = metadataList[i]
            guard Calendar.current.isDate(metadata.namePrefixDate, inSameDayAs: startDate) else {
                break
            }
            // makeStatus == nil 表示旧数据（已完成），makeStatus == .completed 表示已完成
            if hasCompletedMakeStatus(metadata) {
                queue.append(metadata.id)
            }
        }

        return queue
    }

    // MARK: - 播放计划目标本数配置

    /// 严格读取补入目标本数 N
    /// 缺键、布尔、字符串、非整数、非有限及越界值统一返回缺省值 2
    /// UserDefaults 桥接后 Swift Bool 落盘为 CFBoolean，与普通 NSNumber 的 CFTypeID 不同，据此拒绝布尔隐式转换
    /// - Parameter defaults: 读取的 UserDefaults 实例，默认 standard
    /// - Returns: 有效范围内的 N；非法时返回缺省值
    @MainActor
    static func playPlanQueueTargetCount(defaults: UserDefaults = .standard) -> Int {
        let defaultValue = Constants.PlayPlanQueue.targetCountDefault
        guard let object = defaults.object(forKey: Constants.UserDefaultsKeys.playPlanQueueTargetCount) else {
            return defaultValue
        }
        guard let number = object as? NSNumber else {
            return defaultValue
        }
        // 拒绝布尔值
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return defaultValue
        }
        let doubleValue = number.doubleValue
        // 拒绝非有限、非整数及超出 Int 表达范围的数值
        guard doubleValue.isFinite,
              doubleValue == doubleValue.rounded(.towardZero),
              let intValue = Int(exactly: doubleValue),
              Constants.PlayPlanQueue.targetCountRange.contains(intValue) else {
            return defaultValue
        }
        return intValue
    }

    /// 设置补入目标本数 N
    /// 越界输入忽略并返回当前有效值；实际发生变更时写入，相同值不写入
    /// - Parameters:
    ///   - value: 目标本数
    ///   - defaults: 写入的 UserDefaults 实例，默认 standard
    /// - Returns: 设置后的有效值
    @discardableResult
    @MainActor
    static func setPlayPlanQueueTargetCount(_ value: Int, defaults: UserDefaults = .standard) -> Int {
        guard Constants.PlayPlanQueue.targetCountRange.contains(value) else {
            return playPlanQueueTargetCount(defaults: defaults)
        }
        let current = playPlanQueueTargetCount(defaults: defaults)
        guard current != value else {
            return value
        }
        defaults.set(value, forKey: Constants.UserDefaultsKeys.playPlanQueueTargetCount)
        return value
    }

    // MARK: - 播放计划补入候选

    /// 播放计划已播候选资格判定（分组生成与重选共用的唯一资格来源）
    /// 只依据元数据与统计判定资格，不读取偏好
    /// - Parameters:
    ///   - metadata: 全部记录元数据快照
    ///   - statsMap: 播放统计（ID 到统计信息）
    /// - Returns: 合格候选，按播放次数、名称、ID 升序排序
    static func eligibleSupplementCandidates(
        in metadata: [SessionRecordMetadata],
        statsMap: [String: PlayStatInfo]
    ) -> [PlanSupplementCandidate] {
        var seenIds = Set<String>()
        var result: [PlanSupplementCandidate] = []
        for item in metadata {
            // 内置默认会话与未命名记录不具备补入资格
            guard !item.isDefault, !isUnnamedSession(item) else {
                continue
            }
            // 仅接受已完成记录；makeStatus == nil 表示旧数据（已完成）
            guard hasCompletedMakeStatus(item) else {
                continue
            }
            // 只有读到正数播放次数的记录有资格
            guard let stat = statsMap[item.id], stat.playCount > 0 else {
                continue
            }
            // 按 ID 唯一化，重复 ID 保留首个出现位置
            guard seenIds.insert(item.id).inserted else {
                continue
            }
            result.append(PlanSupplementCandidate(id: item.id, name: item.name, playCount: stat.playCount))
        }
        return result.sorted { lhs, rhs in
            if lhs.playCount != rhs.playCount {
                return lhs.playCount < rhs.playCount
            }
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }
            return lhs.id < rhs.id
        }
    }

    // MARK: - 播放计划快照（分组）

    /// 有效时长：元数据缺失、非有限或负值按零处理
    /// 分组生成、重选与页面时长汇总共用的唯一口径
    static func effectiveAudioDuration(
        _ id: String,
        metadataMap: [String: SessionRecordMetadata]
    ) -> TimeInterval {
        guard let duration = metadataMap[id]?.audioDuration, duration.isFinite, duration > 0 else {
            return 0
        }
        return duration
    }

    /// 已播系列限制键：候选的系列名；无法提取系列（未分类）不是真实系列，返回 nil 不参与限制
    /// 分组生成与重选共用的唯一口径
    private static func playPlanSeriesKey(
        _ id: String,
        metadataMap: [String: SessionRecordMetadata]
    ) -> String? {
        guard let series = metadataMap[id]?.seriesName,
              series != Constants.GroupDisplay.uncategorizedLabel else {
            return nil
        }
        return series
    }

    /// 快照结构校验：零组（除非显式允许）、空成员 ID、日期组与纯已播组排布异常
    /// 完成标记是否匹配今天不参与结构校验；少于最少组数是完成升序后的合法状态
    /// - Parameters:
    ///   - snapshot: 待校验快照
    ///   - allowZeroGroups: 完成升序删除最后一组时允许零组快照
    /// - Returns: 首个命中的结构错误；结构合法时返回 nil
    private static func validatePlayPlanSnapshotStructure(
        _ snapshot: PlayPlanSnapshot,
        allowZeroGroups: Bool = false
    ) -> PlayPlanSnapshotInvalidReason? {
        if snapshot.groups.isEmpty {
            return allowZeroGroups ? nil : .zeroGroups
        }
        var previousDayStart: Date?
        var sawPurePlayedGroup = false
        for group in snapshot.groups {
            if group.members.contains(where: { $0.id.isEmpty }) {
                return .emptyMemberId
            }
            if let dayStart = group.dayStart {
                // 日期组不可出现在纯已播组之后，日期须严格递增且不重复
                if sawPurePlayedGroup {
                    return .invalidGroupStructure
                }
                if let previousDayStart, dayStart <= previousDayStart {
                    return .invalidGroupStructure
                }
                // 日期组至少保留一个未播成员
                if group.members.isEmpty {
                    return .invalidGroupStructure
                }
                previousDayStart = dayStart
            } else {
                sawPurePlayedGroup = true
            }
        }
        return nil
    }

    /// 写入快照载荷（JSON Data），集中提交的唯一落盘入口
    @MainActor
    static func savePlayPlanSnapshot(_ payload: Data, defaults: UserDefaults = .standard) {
        defaults.set(payload, forKey: Constants.UserDefaultsKeys.playPlanSnapshot)
    }

    /// 清除播放计划快照并发布清除通知（关闭总开关时调用，重新开启需重新生成计划）
    /// 键不存在时为无操作，不发布通知
    @MainActor
    static func clearPlayPlanSnapshot(defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: Constants.UserDefaultsKeys.playPlanSnapshot) != nil else {
            return
        }
        defaults.removeObject(forKey: Constants.UserDefaultsKeys.playPlanSnapshot)
        NotificationCenter.default.post(name: Constants.NotificationNames.playPlanSnapshotDidClear, object: nil)
        os.Logger.sessionRecord.info("播放计划快照已清除")
    }

    /// 播放计划总开关严格布尔读取（与 PlayHistoryManager 完成钩子同一口径，见 DEBT026）
    private static func isPlayPlanMasterSwitchOn(defaults: UserDefaults) -> Bool {
        guard let object = defaults.object(forKey: Constants.UserDefaultsKeys.playPlanEnabled) else {
            return Constants.UserDefaultsKeys.playPlanEnabledDefault
        }
        guard let number = object as? NSNumber,
              String(cString: number.objCType) == "c" else {
            return false
        }
        return number.boolValue
    }

    /// 读取播放计划快照：区分缺键、有效与无效载荷；无效时不删除已存储字节
    @MainActor
    static func loadPlayPlanSnapshot(defaults: UserDefaults = .standard) -> PlayPlanSnapshotReadResult {
        guard let object = defaults.object(forKey: Constants.UserDefaultsKeys.playPlanSnapshot) else {
            return .missing
        }
        guard let data = object as? Data else {
            os.Logger.sessionRecord.warning("播放计划快照载荷类型无效")
            return .invalid(.notData)
        }
        // 先探测版本，区分未知版本与解码失败
        guard let probe = try? PlayPlanSnapshotCodec.decoder.decode(PlayPlanSnapshotVersionProbe.self, from: data) else {
            os.Logger.sessionRecord.warning("播放计划快照解码失败")
            return .invalid(.decodeFailed)
        }
        guard probe.version == PlayPlanSnapshotFormat.current else {
            os.Logger.sessionRecord.warning("播放计划快照版本未知: \(probe.version)")
            return .invalid(.unknownVersion)
        }
        guard let snapshot = try? PlayPlanSnapshotCodec.decoder.decode(PlayPlanSnapshot.self, from: data) else {
            os.Logger.sessionRecord.warning("播放计划快照解码失败")
            return .invalid(.decodeFailed)
        }
        if let reason = validatePlayPlanSnapshotStructure(snapshot) {
            os.Logger.sessionRecord.warning("播放计划快照结构无效: \(String(describing: reason))")
            return .invalid(reason)
        }
        return .valid(snapshot)
    }

    /// 集中提交：校验并编码完整结果，成功后一次替换并发布快照提交通知
    /// 每次成功提交生成新修订；校验或编码失败时保留旧字节且不发布通知
    /// - Parameters:
    ///   - groups: 有序分组（组序号由数组位置派生）
    ///   - completedDay: 当日完成标记（本地日字符串 yyyy-MM-dd）
    ///   - generatedAt: 生成时间（重选与完成升序沿用原快照的值）
    ///   - defaults: 偏好存储实例，默认 standard
    ///   - allowZeroGroups: 完成升序删除最后一组时允许零组快照
    ///   - encodePayload: 编码闭包，供测试注入失败路径
    /// - Returns: 已提交的快照（与落盘内容一致）；校验或编码失败时返回 nil
    @MainActor
    static func commitPlayPlanSnapshot(
        groups: [PlayPlanSnapshotGroup],
        completedDay: String?,
        generatedAt: Date = Date(),
        defaults: UserDefaults = .standard,
        allowZeroGroups: Bool = false,
        encodePayload: (PlayPlanSnapshot) throws -> Data = { try PlayPlanSnapshotCodec.encoder.encode($0) }
    ) -> PlayPlanSnapshot? {
        let snapshot = PlayPlanSnapshot(
            version: PlayPlanSnapshotFormat.current,
            revision: UUID().uuidString,
            generatedAt: generatedAt,
            completedDay: completedDay,
            groups: groups
        )
        if let reason = validatePlayPlanSnapshotStructure(snapshot, allowZeroGroups: allowZeroGroups) {
            os.Logger.sessionRecord.error("播放计划快照提交结构校验失败: \(String(describing: reason))")
            return nil
        }
        let payload: Data
        do {
            payload = try encodePayload(snapshot)
        } catch {
            os.Logger.sessionRecord.error("播放计划快照编码失败: \(error.localizedDescription)")
            return nil
        }
        savePlayPlanSnapshot(payload, defaults: defaults)
        NotificationCenter.default.post(
            name: Constants.NotificationNames.playPlanSnapshotDidCommit,
            object: nil,
            userInfo: ["revision": snapshot.revision]
        )
        os.Logger.sessionRecord.info("播放计划快照已提交: 组数=\(snapshot.groups.count)")
        return snapshot
    }

    /// 组内未播成员排序：沿用 .list 基准比较（日期倒序、系列、名称），基准等价时按 ID 升序决胜
    private static func orderedUnplayedMembers(_ items: [SessionRecordMetadata]) -> [PlayPlanSnapshotMember] {
        let sorted = items.sorted { lhs, rhs in
            if compareMetadata(lhs, rhs, primary: \.namePrefixDate, secondary: \.seriesName) {
                return true
            }
            if compareMetadata(rhs, lhs, primary: \.namePrefixDate, secondary: \.seriesName) {
                return false
            }
            return lhs.id < rhs.id
        }
        return sorted.map { PlayPlanSnapshotMember(id: $0.id, kind: .unplayed) }
    }

    /// 按 1/(Double(playCount)+1) 权重抽取一个候选（dart 小于累计权重命中，越界回退末位）
    /// 调用方必须保证池非空；空池立即失败而不是回退末位产生越界崩溃
    private static func weightedPick(
        from pool: [PlanSupplementCandidate],
        randomDouble: () -> Double
    ) -> PlanSupplementCandidate {
        precondition(!pool.isEmpty, "weightedPick 空池：调用方须先保证池非空")
        let totalWeight = pool.reduce(0.0) { $0 + $1.weight }
        let dart = randomDouble() * totalWeight
        var cumulative = 0.0
        var pickIndex = pool.count - 1
        for (index, candidate) in pool.enumerated() {
            cumulative += candidate.weight
            if dart < cumulative {
                pickIndex = index
                break
            }
        }
        return pool[pickIndex]
    }

    /// 播放计划合格记录按 ID 去重（资格优先判定后保留首次出现）：
    /// 非内置默认、非未命名、制作完成（旧数据 nil 视为完成）
    /// 分组生成与默认未播日期分组共用的唯一资格口径
    private static func eligiblePlayPlanRecords(
        in metadata: [SessionRecordMetadata]
    ) -> [String: SessionRecordMetadata] {
        var eligibleById: [String: SessionRecordMetadata] = [:]
        for item in metadata {
            guard !item.isDefault, !isUnnamedRecord(item), hasCompletedMakeStatus(item) else {
                continue
            }
            if eligibleById[item.id] == nil {
                eligibleById[item.id] = item
            }
        }
        return eligibleById
    }

    /// 默认未播日期分组（未生成快照时的展示口径）：合格记录中无正数播放统计的记录
    /// 按 namePrefixDate 本地日从老到新分组，组内沿用未播成员排序；
    /// 不含纯已播填充与已播补入（无快照即无配额语义），仅供展示，不落盘
    /// - Parameters:
    ///   - metadata: 全库元数据
    ///   - statsMap: 播放统计（缺 ID 代表无播放事件）
    ///   - calendar: 本地日历，用于日期归组
    /// - Returns: 有序日期分组（仅含未播成员）
    static func buildDefaultUnreadDateGroups(
        metadata: [SessionRecordMetadata],
        statsMap: [String: PlayStatInfo],
        calendar: Calendar
    ) -> [PlayPlanSnapshotGroup] {
        let eligibleById = eligiblePlayPlanRecords(in: metadata)
        let isPlayed: (String) -> Bool = { (statsMap[$0]?.playCount ?? 0) > 0 }
        var unreadByDay: [Date: [SessionRecordMetadata]] = [:]
        for item in eligibleById.values where !isPlayed(item.id) {
            let dayStart = calendar.startOfDay(for: item.namePrefixDate)
            unreadByDay[dayStart, default: []].append(item)
        }
        return unreadByDay.keys.sorted().map { dayStart in
            PlayPlanSnapshotGroup(
                dayStart: dayStart,
                members: orderedUnplayedMembers(unreadByDay[dayStart] ?? [])
            )
        }
    }

    /// 构建无采样的未播日期分组（纯算法，不落盘）
    /// 开机一致性扫描的比对口径：与 buildDefaultUnreadDateGroups 同源，仅含未播日期组，
    /// 无纯已播填充与已播补入，输出确定性结果供投影比对
    /// - Parameters:
    ///   - metadata: 全库元数据
    ///   - statsMap: 播放统计（缺 ID 代表无播放事件）
    ///   - calendar: 本地日历，用于日期归组
    /// - Returns: 有序日期分组（仅含未播成员）
    static func buildPlayPlanGroups(
        metadata: [SessionRecordMetadata],
        statsMap: [String: PlayStatInfo],
        calendar: Calendar
    ) -> [PlayPlanSnapshotGroup] {
        buildDefaultUnreadDateGroups(metadata: metadata, statsMap: statsMap, calendar: calendar)
    }

    /// 构建播放计划分组（纯算法，不落盘）
    /// 日期组按生成时本地日从老到新排列并完整保留未播；不足最少组数以纯已播组填充；
    /// 已播候选全计划共用无放回池，按组顺序消耗，池耗尽才重开下一轮；
    /// 同一系列的已播记录全计划仅保留一个（优先不同系列，无可用时回退补足；未分类不参与限制）
    /// - Parameters:
    ///   - metadata: 全库元数据（生成请求开始时捕获的后台快照）
    ///   - statsMap: 播放统计（缺 ID 代表无播放事件）
    ///   - targetCount: 生成请求开始时捕获的补入目标本数 N
    ///   - calendar: 生成时的本地日历，用于日期归组
    ///   - randomDouble: [0,1) 随机源
    /// - Returns: 有序分组，组数 = max(最少组数, 含未播日期数)
    static func buildPlayPlanGroups(
        metadata: [SessionRecordMetadata],
        statsMap: [String: PlayStatInfo],
        targetCount: Int,
        calendar: Calendar,
        randomDouble: () -> Double
    ) -> [PlayPlanSnapshotGroup] {
        // 合格记录按 ID 去重（资格口径见 eligiblePlayPlanRecords）
        let eligibleById = eligiblePlayPlanRecords(in: metadata)

        // 按正数播放次数区分已播与未播
        let isPlayed: (String) -> Bool = { (statsMap[$0]?.playCount ?? 0) > 0 }

        // 未播按本地日归组，日期从老到新
        var unplayedByDay: [Date: [SessionRecordMetadata]] = [:]
        for item in eligibleById.values where !isPlayed(item.id) {
            let dayStart = calendar.startOfDay(for: item.namePrefixDate)
            unplayedByDay[dayStart, default: []].append(item)
        }
        var groups: [PlayPlanSnapshotGroup] = unplayedByDay.keys.sorted().map { dayStart in
            PlayPlanSnapshotGroup(
                dayStart: dayStart,
                members: orderedUnplayedMembers(unplayedByDay[dayStart] ?? [])
            )
        }

        // 日期数不足最少组数时以纯已播组填充
        let pureGroupCount = max(Constants.PlayPlanQueue.minGroupCount, groups.count) - groups.count
        if pureGroupCount > 0 {
            groups.append(
                contentsOf: Array(repeating: PlayPlanSnapshotGroup(dayStart: nil, members: []), count: pureGroupCount)
            )
        }

        // 已播候选沿用资格规则（已按播放次数、名称、ID 升序排序）
        let playedCandidates = eligibleSupplementCandidates(in: metadata, statsMap: statsMap)
        var pool = playedCandidates
        // 全计划已放置已播成员的系列集合：同一系列的已播记录全计划仅保留一个
        var usedSeries = Set<String>()

        func pickPlayed(groupDuration: TimeInterval) -> PlanSupplementCandidate? {
            if pool.isEmpty {
                // 当前轮耗尽，重开下一轮无放回采样
                pool = playedCandidates
            }
            guard !pool.isEmpty else {
                return nil
            }
            // 系列偏好：与已放置已播成员不同系列的候选；无系列（未分类）不参与限制
            let seriesUnused = pool.filter {
                playPlanSeriesKey($0.id, metadataMap: eligibleById).map { !usedSeries.contains($0) } ?? true
            }
            func fitting(in candidates: [PlanSupplementCandidate]) -> [PlanSupplementCandidate] {
                candidates.filter {
                    groupDuration + effectiveAudioDuration($0.id, metadataMap: eligibleById)
                        <= Constants.PlayPlanQueue.groupDurationLimitSeconds
                }
            }
            // 偏好层级：系列不同且时长合规 > 系列不同 > 时长合规 > 当前池；
            // 后层均为回退路径，不产生空位（与时长约束的补足先例一致）
            let target: [PlanSupplementCandidate]
            let preferredFitting = fitting(in: seriesUnused)
            if !preferredFitting.isEmpty {
                target = preferredFitting
            } else if !seriesUnused.isEmpty {
                target = seriesUnused
            } else {
                let fittingPool = fitting(in: pool)
                target = fittingPool.isEmpty ? pool : fittingPool
            }
            let picked = weightedPick(from: target, randomDouble: randomDouble)
            pool.removeAll { $0.id == picked.id }
            if let series = playPlanSeriesKey(picked.id, metadataMap: eligibleById) {
                usedSeries.insert(series)
            }
            return picked
        }

        for index in groups.indices {
            var groupDuration = groups[index].members.reduce(TimeInterval(0)) {
                $0 + effectiveAudioDuration($1.id, metadataMap: eligibleById)
            }
            let needed = max(0, targetCount - groups[index].members.count)
            for _ in 0..<needed {
                guard let picked = pickPlayed(groupDuration: groupDuration) else {
                    break
                }
                groups[index].members.append(PlayPlanSnapshotMember(id: picked.id, kind: .played))
                groupDuration += effectiveAudioDuration(picked.id, metadataMap: eligibleById)
            }
        }
        return groups
    }

    /// 生成播放计划快照并集中提交（成功生成清除当日完成标记）
    /// N 与本地日历由调用方在生成请求开始时捕获传入，后台读取期间 Stepper 变化只供下次请求
    /// - Parameters:
    ///   - metadata: 全库元数据
    ///   - statsMap: 播放统计（缺 ID 代表无播放事件）
    ///   - targetCount: 生成请求开始时捕获的补入目标本数 N
    ///   - calendar: 生成时的本地日历
    ///   - now: 生成时刻
    ///   - defaults: 偏好存储实例，默认 standard
    ///   - randomDouble: [0,1) 随机源
    ///   - encodePayload: 编码闭包，供测试注入失败路径
    /// - Returns: 已提交的快照；构建校验、结构校验或编码失败时返回 nil
    @MainActor
    static func generatePlayPlanSnapshot(
        metadata: [SessionRecordMetadata],
        statsMap: [String: PlayStatInfo],
        targetCount: Int,
        calendar: Calendar,
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        randomDouble: () -> Double = { Double.random(in: 0..<1) },
        encodePayload: (PlayPlanSnapshot) throws -> Data = { try PlayPlanSnapshotCodec.encoder.encode($0) }
    ) -> PlayPlanSnapshot? {
        // 总开关关闭时不生成（关闭即清空快照，重开需重新生成）；主 actor 串行保证与开关写入无竞态
        guard isPlayPlanMasterSwitchOn(defaults: defaults) else {
            os.Logger.sessionRecord.info("播放计划总开关关闭，跳过生成")
            return nil
        }
        let groups = buildPlayPlanGroups(
            metadata: metadata,
            statsMap: statsMap,
            targetCount: targetCount,
            calendar: calendar,
            randomDouble: randomDouble
        )
        // 生成结果校验组数等于 max(最少组数, 未播日期数)
        let datedCount = groups.filter { $0.dayStart != nil }.count
        guard groups.count == max(Constants.PlayPlanQueue.minGroupCount, datedCount) else {
            os.Logger.sessionRecord.error("播放计划快照生成校验失败: 组数=\(groups.count), 日期组数=\(datedCount)")
            return nil
        }
        return commitPlayPlanSnapshot(
            groups: groups,
            completedDay: nil,
            generatedAt: now,
            defaults: defaults,
            encodePayload: encodePayload
        )
    }

    /// 重选指定已播位置并集中提交
    /// 由主 actor 调用：重读快照并核对修订、位置、原 ID 与成员类型，全部匹配才采样提交
    /// 固定排除原 ID 及快照所有未播来源 ID；优先排除其它已播位置 ID 与同系列记录（未分类不参与限制），
    /// 偏好池空才逐层回退，不产生无候选
    /// - Parameters:
    ///   - groupIndex: 目标组序号（自 0 起）
    ///   - memberIndex: 目标组内索引
    ///   - expectedRevision: 重选入口捕获的快照修订
    ///   - expectedMemberId: 重选入口捕获的原 ID
    ///   - metadata: 全库元数据
    ///   - statsMap: 播放统计（缺 ID 代表无播放事件）
    ///   - defaults: 偏好存储实例，默认 standard
    ///   - randomDouble: [0,1) 随机源
    ///   - encodePayload: 编码闭包，供测试注入失败路径
    /// - Returns: 重选结果；过期时不写入，页面应读取最新快照
    ///   注意：载荷损坏（无法解码/结构非法）与修订竞态统一折叠为 .stale，
    ///   调用方无法从返回值区分两者，均按“重新读取最新快照”处理
    @MainActor
    static func rerollPlayPlanSnapshotMember(
        groupIndex: Int,
        memberIndex: Int,
        expectedRevision: String,
        expectedMemberId: String,
        metadata: [SessionRecordMetadata],
        statsMap: [String: PlayStatInfo],
        defaults: UserDefaults = .standard,
        randomDouble: () -> Double = { Double.random(in: 0..<1) },
        encodePayload: (PlayPlanSnapshot) throws -> Data = { try PlayPlanSnapshotCodec.encoder.encode($0) }
    ) -> PlayPlanRerollResult {
        guard case .valid(let snapshot) = loadPlayPlanSnapshot(defaults: defaults),
              snapshot.revision == expectedRevision,
              snapshot.groups.indices.contains(groupIndex),
              snapshot.groups[groupIndex].members.indices.contains(memberIndex),
              snapshot.groups[groupIndex].members[memberIndex].kind == .played,
              snapshot.groups[groupIndex].members[memberIndex].id == expectedMemberId else {
            return .stale
        }

        // 固定排除原 ID 与全部未播来源 ID；优先排除其它已播位置 ID
        let candidates = eligibleSupplementCandidates(in: metadata, statsMap: statsMap)
        let unplayedIds = Set(
            snapshot.groups.flatMap { $0.members }
                .filter { $0.kind == .unplayed }
                .map(\.id)
        )
        var otherPlayedIds = Set<String>()
        for (groupOffset, group) in snapshot.groups.enumerated() {
            for (memberOffset, member) in group.members.enumerated()
            where member.kind == .played && !(groupOffset == groupIndex && memberOffset == memberIndex) {
                otherPlayedIds.insert(member.id)
            }
        }
        let basePool = candidates.filter { $0.id != expectedMemberId && !unplayedIds.contains($0.id) }
        let metadataMap = playPlanMetadataMap(from: metadata)
        // 其它已播位置的系列集合（不含目标位，替换目标位的系列本身不占用）
        var otherPlayedSeries = Set<String>()
        for (groupOffset, group) in snapshot.groups.enumerated() {
            for (memberOffset, member) in group.members.enumerated()
            where member.kind == .played && !(groupOffset == groupIndex && memberOffset == memberIndex) {
                if let series = playPlanSeriesKey(member.id, metadataMap: metadataMap) {
                    otherPlayedSeries.insert(series)
                }
            }
        }
        // 系列偏好：与其它已播位置不同系列的候选；无系列（未分类）不参与限制
        let seriesUnused = { (pool: [PlanSupplementCandidate]) -> [PlanSupplementCandidate] in
            pool.filter {
                playPlanSeriesKey($0.id, metadataMap: metadataMap).map { !otherPlayedSeries.contains($0) } ?? true
            }
        }
        let preferredPool = basePool.filter { !otherPlayedIds.contains($0.id) }
        // 偏好层级：不同 ID 且系列不同 > 不同 ID > 系列不同 > 全量；
        // 后层均为回退路径，不产生空位（与生成侧层级一致）
        let seriesNewPreferred = seriesUnused(preferredPool)
        let pool: [PlanSupplementCandidate]
        if !seriesNewPreferred.isEmpty {
            pool = seriesNewPreferred
        } else if !preferredPool.isEmpty {
            pool = preferredPool
        } else {
            let seriesNewBase = seriesUnused(basePool)
            pool = seriesNewBase.isEmpty ? basePool : seriesNewBase
        }
        guard !pool.isEmpty else {
            return .noReplacement
        }

        // 目标组移除旧位置后的时长约束：优先不超上限的候选，无符合者才回退
        let baseDuration = snapshot.groups[groupIndex].members.enumerated()
            .filter { $0.offset != memberIndex }
            .reduce(TimeInterval(0)) { $0 + effectiveAudioDuration($1.element.id, metadataMap: metadataMap) }
        let fitting = pool.filter {
            baseDuration + effectiveAudioDuration($0.id, metadataMap: metadataMap)
                <= Constants.PlayPlanQueue.groupDurationLimitSeconds
        }
        let picked = weightedPick(from: fitting.isEmpty ? pool : fitting, randomDouble: randomDouble)

        var groups = snapshot.groups
        groups[groupIndex].members[memberIndex] = PlayPlanSnapshotMember(id: picked.id, kind: .played)
        guard let committed = commitPlayPlanSnapshot(
            groups: groups,
            completedDay: snapshot.completedDay,
            generatedAt: snapshot.generatedAt,
            defaults: defaults,
            encodePayload: encodePayload
        ) else {
            return .saveFailed
        }
        return .committed(committed)
    }

    /// 完成升序检查与提交
    /// 第 1 组含未播成员且全部未播来源 ID 已有正数播放统计时判定完成：
    /// 合并当日完成标记、删除第 1 组、剩余组前移（不重抽不补组）；其余情况保持原值
    /// 纯已播组（含空组）不触发自动完成；删除最后一组时允许写入零组快照
    /// - Parameters:
    ///   - expectedRevision: 触发时捕获的快照修订
    ///   - statsMap: 第 1 组未播来源 ID 的最新播放统计
    ///   - calendar: 触发时的本地日历
    ///   - now: 触发时刻
    ///   - defaults: 偏好存储实例，默认 standard
    ///   - encodePayload: 编码闭包，供测试注入失败路径
    /// - Returns: 完成升序结果
    @MainActor
    static func completePlayPlanFirstGroupIfDone(
        expectedRevision: String,
        statsMap: [String: PlayStatInfo],
        calendar: Calendar,
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        encodePayload: (PlayPlanSnapshot) throws -> Data = { try PlayPlanSnapshotCodec.encoder.encode($0) }
    ) -> PlayPlanCompletionResult {
        guard case .valid(let snapshot) = loadPlayPlanSnapshot(defaults: defaults),
              snapshot.revision == expectedRevision else {
            return .stale
        }
        // 完成判定仅适用于含未播成员的组
        let unplayedIds = snapshot.groups.first?.members.filter { $0.kind == .unplayed }.map(\.id) ?? []
        guard !unplayedIds.isEmpty else {
            return .notCompleted
        }
        let allPlayed = unplayedIds.allSatisfy { (statsMap[$0]?.playCount ?? 0) > 0 }
        guard allPlayed else {
            return .notCompleted
        }
        let today = playPlanDayString(for: now, calendar: calendar)
        guard snapshot.completedDay != today else {
            return .alreadyCompleted
        }
        guard let committed = commitPlayPlanSnapshot(
            groups: Array(snapshot.groups.dropFirst()),
            completedDay: today,
            generatedAt: snapshot.generatedAt,
            defaults: defaults,
            allowZeroGroups: true,
            encodePayload: encodePayload
        ) else {
            return .saveFailed
        }
        return .committed(committed)
    }

    /// 全库元数据按 ID 建映射（重复 ID 保留首次出现），供时长汇总与成员可用性解析使用
    static func playPlanMetadataMap(from metadata: [SessionRecordMetadata]) -> [String: SessionRecordMetadata] {
        var map: [String: SessionRecordMetadata] = [:]
        for item in metadata where map[item.id] == nil {
            map[item.id] = item
        }
        return map
    }

    /// 共享成员解析：存在、制作完成、非内置默认、非未命名 = 当前可用
    /// 按位置逐成员解析（重复 ID 的各位置独立判定）
    /// - Parameters:
    ///   - id: 成员来源 ID
    ///   - metadataMap: 全库元数据映射
    /// - Returns: 当前可用性；已删除指元数据不存在，失效指存在但不满足资格
    static func playPlanMemberAvailability(
        id: String,
        metadataMap: [String: SessionRecordMetadata]
    ) -> PlayPlanMemberAvailability {
        guard let metadata = metadataMap[id] else {
            return .deleted
        }
        let isAvailable = !metadata.isDefault
            && !isUnnamedRecord(metadata)
            && hasCompletedMakeStatus(metadata)
        return isAvailable ? .available : .invalidated
    }

    /// 本地日字符串格式化器（静态缓存，避免每次调用重新创建；日历随调用方设置）
    private static let playPlanDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// 本地日字符串（yyyy-MM-dd），当日完成标记使用
    static func playPlanDayString(for date: Date, calendar: Calendar) -> String {
        playPlanDayFormatter.calendar = calendar
        return playPlanDayFormatter.string(from: date)
    }
}

// MARK: - 播放计划补入候选

/// 播放计划补入候选（资格过滤后的最小信息，不含偏好状态）
struct PlanSupplementCandidate: Equatable {
    /// 记录 ID
    let id: String
    /// 记录名称
    let name: String
    /// 播放次数（正数）
    let playCount: Int
    /// 采样权重：播放次数越少权重越大；先转 Double 再加 1，避免 Int 溢出
    var weight: Double {
        1 / (Double(playCount) + 1)
    }
}

// MARK: - 播放计划快照模型

/// 播放计划快照格式版本
enum PlayPlanSnapshotFormat {
    /// 当前格式版本
    static let current = 1
}

/// 播放计划快照统一编解码器：日期策略固定为秒级时间戳（ISO-8601/默认策略变更时
/// 不会静默改写落盘格式，避免历史载荷整体退化为 decodeFailed）
private enum PlayPlanSnapshotCodec {
    /// 日期编码策略固定为自 1970 起的秒数
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()
    /// 日期解码策略固定为自 1970 起的秒数，与编码策略配对
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()
}

/// 播放计划成员入组类型（入组时的来源）
enum PlayPlanMemberKind: String, Codable, Equatable {
    /// 入组时无正数播放次数
    case unplayed
    /// 入组时有正数播放次数
    case played
}

/// 播放计划快照成员：仅存非空来源 ID 与入组类型，位置由组序号与组内索引标识
struct PlayPlanSnapshotMember: Codable, Equatable {
    /// 来源记录 ID（候选不足时不同位置可重复）
    let id: String
    /// 入组类型
    let kind: PlayPlanMemberKind
}

/// 播放计划快照分组：可空日期与有序成员，组序号由数组位置派生
struct PlayPlanSnapshotGroup: Codable, Equatable {
    /// 日期组的本地日（生成时 startOfDay 固定，不随后续时区或改名变化）；纯已播组为 nil
    let dayStart: Date?
    /// 有序成员（重选按位置替换成员）
    var members: [PlayPlanSnapshotMember]
}

/// 播放计划分组快照，以 JSON Data 存储于 UserDefaults 单键
struct PlayPlanSnapshot: Codable, Equatable {
    /// 格式版本
    let version: Int
    /// 每次成功提交更新的修订标识（UUID）
    let revision: String
    /// 生成时间（重选与完成升序沿用原值）
    let generatedAt: Date
    /// 当日完成标记（本地日字符串 yyyy-MM-dd；成功生成时清除为 nil）
    let completedDay: String?
    /// 有序分组
    let groups: [PlayPlanSnapshotGroup]
}

/// 播放计划快照无效原因
enum PlayPlanSnapshotInvalidReason: Equatable {
    /// 载荷不是 Data
    case notData
    /// 格式版本未知
    case unknownVersion
    /// 解码失败
    case decodeFailed
    /// 零组（读取时视为无效，消费方按无快照展示）
    case zeroGroups
    /// 成员 ID 为空
    case emptyMemberId
    /// 日期组与纯已播组排布异常（顺序、日期重复或日期组无成员）
    case invalidGroupStructure
}

/// 播放计划快照读取结果：区分缺键、有效与无效
enum PlayPlanSnapshotReadResult: Equatable {
    case missing
    case valid(PlayPlanSnapshot)
    case invalid(PlayPlanSnapshotInvalidReason)
}

/// 重选结果：区分已提交、无替换、过期与保存失败
enum PlayPlanRerollResult: Equatable {
    case committed(PlayPlanSnapshot)
    case noReplacement
    case stale
    case saveFailed
}

/// 完成升序结果：区分已提交、未完成、同日已标记、过期与保存失败
enum PlayPlanCompletionResult: Equatable {
    case committed(PlayPlanSnapshot)
    case notCompleted
    case alreadyCompleted
    case stale
    case saveFailed
}

/// 成员当前可用性：区分可用、已删除与失效
enum PlayPlanMemberAvailability: Equatable {
    case available
    case deleted
    case invalidated
}

/// 快照版本探测载荷（区分未知版本与解码失败）
private struct PlayPlanSnapshotVersionProbe: Codable {
    let version: Int
}

// MARK: - 导出数据结构

/// 导出清单数据模型
struct ExportManifest: Codable {
    /// 导出格式版本
    let version: String
    /// 导出时间
    let exportDate: Date
    /// 应用名称
    let appName: String
    /// 会话总数
    let totalSessions: Int
    /// 总大小（字节）
    let totalSize: Int64
    /// 会话列表
    let sessions: [ExportSessionInfo]
    
    /// 格式化导出日期
    var formattedExportDate: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .medium
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: exportDate)
    }
}

/// 导出会话信息
struct ExportSessionInfo: Codable {
    /// 会话ID
    let id: String
    /// 会话名称
    let name: String
    /// 创建时间
    let createdAt: Date
    /// 存储大小（字节）
    let size: Int64
    /// 导出时实际使用的文件夹名（经合法性校验，可能与 name 不同）；旧版包不含此字段时回退为 id
    let folderName: String

    init(id: String, name: String, createdAt: Date, size: Int64, folderName: String) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.size = size
        self.folderName = folderName
    }

    // 兼容不含 folderName 的旧版导出包
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        size = try c.decode(Int64.self, forKey: .size)
        folderName = try c.decodeIfPresent(String.self, forKey: .folderName) ?? id
    }

    enum CodingKeys: String, CodingKey {
        case id, name, createdAt, size, folderName
    }
}

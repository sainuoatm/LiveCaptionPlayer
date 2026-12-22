import CryptoKit
import Foundation

/// 一条持久缓存字幕（预识别结果 + 译文）
struct CachedCaption: Codable {
    var start: Double
    var end: Double
    var original: String
    var translated: String?
    var translatedSource: String?
    var inferSeconds: Double
    var contextUsed: Bool
    var windowStart: Double
}

/// 一个 10 秒时间段的缓存。lowQuality 段（有声无字幕/碎片未决）
/// 在提前量充足时会自动重识别覆盖；isFinal 表示该段已到片尾。
struct CachedCaptionSegment: Codable {
    var segmentStart: Double
    var captions: [CachedCaption]
    var lowQuality: Bool
    var isFinal: Bool
    var updatedAt: Double
}

/// 一个视频在某个模型+语言下的全部缓存段。
/// 模型/语言/缓存版本都进文件名哈希：换模型或升级缓存格式自动失效
/// （旧文件靠容量淘汰清理，不会误读）。
struct CachedVideoCaptions: Codable {
    var version: Int
    var url: String
    var model: String
    var language: String
    var segments: [String: CachedCaptionSegment]
    var updatedAt: Double
}

/// 预识别字幕持久缓存：按 视频URL+模型+语言 分文件存 Application Support，
/// 段粒度 10 秒对齐网格，重播/seek 命中直接上屏、不再识别。
/// 容量上限 50MB / 100 个文件，超限按最久未更新淘汰。
final class CaptionCacheStore: @unchecked Sendable {
    static let shared = CaptionCacheStore()
    /// 缓存格式/识别管线大改时 +1，旧缓存自动失效
    static let version = 1
    static let segmentSeconds: Double = 10
    private static let maxBytes: Int64 = 50_000_000
    private static let maxFiles = 100
    private static let maxMemoryEntries = 8

    private let queue = DispatchQueue(label: "subly.caption-cache",
                                      qos: .utility)
    private var memory: [String: CachedVideoCaptions] = [:]
    private var lastAccess: [String: Date] = [:]

    private var directory: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("CaptionCache", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func segmentStart(for time: Double) -> Double {
        (max(time, 0) / segmentSeconds).rounded(.down) * segmentSeconds
    }

    /// 去掉 URL 里的凭据/会话参数（Emby api_key、PlaySessionId 等）：
    /// 既不让 token 落进缓存文件，每次播放 session 不同也能命中同一缓存。
    static func normalizedURLString(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url.absoluteString }
        let sensitive: Set<String> = ["api_key", "playsessionid", "token",
                                      "access_token", "x-emby-token"]
        comps.queryItems = comps.queryItems?.filter {
            !sensitive.contains($0.name.lowercased())
        }
        if comps.queryItems?.isEmpty == true { comps.queryItems = nil }
        return comps.string ?? url.absoluteString
    }

    private func key(url: URL, model: String, language: String) -> String {
        let raw = "\(Self.normalizedURLString(url))|\(model)|\(language)|v\(Self.version)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(forKey key: String) -> URL? {
        directory?.appendingPathComponent("\(key).json")
    }

    // MARK: - 读

    func segment(url: URL, model: String, language: String,
                 segmentStart: Double) -> CachedCaptionSegment? {
        let k = key(url: url, model: model, language: language)
        return queue.sync {
            guard let video = loadLocked(key: k) else { return nil }
            return video.segments[String(Int(segmentStart))]
        }
    }

    func segments(url: URL, model: String, language: String,
                  from: Double, to: Double) -> [CachedCaptionSegment] {
        let k = key(url: url, model: model, language: language)
        return queue.sync {
            guard let video = loadLocked(key: k) else { return [] }
            return video.segments.values
                .filter { $0.segmentStart >= from && $0.segmentStart < to }
                .sorted { $0.segmentStart < $1.segmentStart }
        }
    }

    private func loadLocked(key: String) -> CachedVideoCaptions? {
        if let hit = memory[key] {
            lastAccess[key] = Date()
            return hit
        }
        guard let file = fileURL(forKey: key),
              let data = try? Data(contentsOf: file),
              let video = try? JSONDecoder().decode(
                CachedVideoCaptions.self, from: data),
              video.version == Self.version else { return nil }
        memory[key] = video
        lastAccess[key] = Date()
        trimMemoryLocked(keeping: key)
        return video
    }

    private func trimMemoryLocked(keeping key: String) {
        while memory.count > Self.maxMemoryEntries {
            guard let oldest = lastAccess
                .filter({ $0.key != key })
                .min(by: { $0.value < $1.value })?.key else { return }
            memory[oldest] = nil
            lastAccess[oldest] = nil
        }
    }

    // MARK: - 写（异步落盘，读走同一串行队列保证顺序）

    func saveSegment(url: URL, model: String, language: String,
                     segment: CachedCaptionSegment) {
        let k = key(url: url, model: model, language: language)
        queue.async { [self] in
            var video = loadLocked(key: k) ?? CachedVideoCaptions(
                version: Self.version, url: Self.normalizedURLString(url),
                model: model, language: language, segments: [:],
                updatedAt: Date().timeIntervalSince1970)
            video.segments[String(Int(segment.segmentStart))] = segment
            video.updatedAt = Date().timeIntervalSince1970
            memory[k] = video
            lastAccess[k] = Date()
            trimMemoryLocked(keeping: k)
            persistLocked(key: k, video: video)
        }
    }

    /// 译文回填进缓存（翻译预取完成后调用，重播直接带译文上屏）
    func updateTranslation(url: URL, model: String, language: String,
                           start: Double, original: String,
                           translated: String, source: String?) {
        let k = key(url: url, model: model, language: language)
        queue.async { [self] in
            guard var video = loadLocked(key: k) else { return }
            // 条目可能因跨段合并记在相邻段里，逐段找同 start+原文
            var changed = false
            for segKey in video.segments.keys {
                guard var seg = video.segments[segKey] else { continue }
                for idx in seg.captions.indices
                where abs(seg.captions[idx].start - start) < 0.01
                    && seg.captions[idx].original == original
                    && seg.captions[idx].translated == nil {
                    seg.captions[idx].translated = translated
                    seg.captions[idx].translatedSource = source
                    video.segments[segKey] = seg
                    changed = true
                }
            }
            guard changed else { return }
            video.updatedAt = Date().timeIntervalSince1970
            memory[k] = video
            persistLocked(key: k, video: video)
        }
    }

    private func persistLocked(key: String, video: CachedVideoCaptions) {
        guard let file = fileURL(forKey: key),
              let data = try? JSONEncoder().encode(video) else { return }
        try? data.write(to: file, options: .atomic)
        pruneLocked(keeping: key)
    }

    /// 容量上限：超 50MB 或 100 个文件时删最久未更新的
    private func pruneLocked(keeping key: String) {
        guard let dir = directory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey,
                                                      .contentModificationDateKey])
        else { return }
        var infos: [(url: URL, size: Int64, modified: Date)] = files.compactMap {
            guard $0.pathExtension == "json",
                  let values = try? $0.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey])
            else { return nil }
            return ($0, Int64(values.fileSize ?? 0),
                    values.contentModificationDate ?? .distantPast)
        }
        var total = infos.reduce(Int64(0)) { $0 + $1.size }
        infos.sort { $0.modified < $1.modified }
        for info in infos {
            guard total > Self.maxBytes || infos.count > Self.maxFiles
            else { break }
            let fileKey = info.url.deletingPathExtension().lastPathComponent
            guard fileKey != key else { continue }
            try? FileManager.default.removeItem(at: info.url)
            memory[fileKey] = nil
            lastAccess[fileKey] = nil
            total -= info.size
            infos.removeAll { $0.url == info.url }
        }
    }

    // MARK: - 清理（同步完成，UI 可立即刷新占用）

    func removeSegment(url: URL, model: String, language: String,
                       segmentStart: Double) {
        let k = key(url: url, model: model, language: language)
        queue.sync {
            guard var video = loadLocked(key: k) else { return }
            video.segments[String(Int(segmentStart))] = nil
            video.updatedAt = Date().timeIntervalSince1970
            memory[k] = video
            persistLocked(key: k, video: video)
        }
    }

    /// 清除该视频全部模型/语言的缓存，返回删除文件数
    @discardableResult
    func clearVideo(url: URL) -> Int {
        queue.sync {
            guard let dir = directory,
                  let files = try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: nil)
            else { return 0 }
            var removed = 0
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let video = try? JSONDecoder().decode(
                        CachedVideoCaptions.self, from: data),
                      video.url == url.absoluteString else { continue }
                try? FileManager.default.removeItem(at: file)
                let fileKey = file.deletingPathExtension().lastPathComponent
                memory[fileKey] = nil
                lastAccess[fileKey] = nil
                removed += 1
            }
            return removed
        }
    }

    func clearAll() {
        queue.sync {
            memory.removeAll()
            lastAccess.removeAll()
            guard let dir = directory else { return }
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
        }
    }

    func totalBytes() -> Int64 {
        queue.sync {
            guard let dir = directory,
                  let files = try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.fileSizeKey])
            else { return 0 }
            return files.reduce(Int64(0)) { sum, file in
                sum + Int64((try? file.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
    }
}

import AVFoundation
import Foundation
import WhisperKit

enum CaptionLanguage: String, CaseIterable, Identifiable {
    case japanese = "日语（译中文）", auto = "自动", chinese = "中文", english = "英文"
    var id: String { rawValue }
    var code: String? {
        switch self {
        case .auto: return nil
        case .japanese: return "ja"
        case .chinese: return "zh"
        case .english: return "en"
        }
    }
    /// 日语模式下需要走 Apple Translation 译成中文
    var needsTranslation: Bool { self == .japanese }
}

struct CaptionLine: Identifiable, Equatable {
    let id = UUID()
    var original: String
    var translated: String?
    /// 该句语音在视频中的近似时间（秒）
    var videoTime: Double = 0
    /// 识别推理耗时（秒）
    var inferSeconds: Double = 0
    /// 显示时刻，用于停留超时淡出
    var shownAt: Date = Date()
}

/// 预识别字幕时间线一条
struct TimedCaption: Identifiable, Equatable {
    let id = UUID()
    var start: Double
    var end: Double
    var original: String
    var translated: String?
    var inferSeconds: Double = 0
}

/// 调试日志一条
struct DebugEntry: Identifiable, Equatable {
    let id: UUID
    var videoTime: Double
    var original: String
    var translated: String?
    var inferSeconds: Double
    /// 语音窗口结束到字幕上屏的延迟（毫秒），上屏后回填
    var displayLatencyMs: Int?
    /// 来源：预识别 / 实时 / 系统
    var source: String = "实时"

    var text: String {
        let t = Int(videoTime)
        let stamp = String(format: "%02d:%02d.%d", t / 60, t % 60,
                           Int((videoTime - Double(t)) * 10))
        let latency = displayLatencyMs.map { " | 上屏延迟\($0)ms" } ?? ""
        let src = " | \(source)"
        return "[\(stamp)] \(original) | \(translated ?? "（未译）") | 耗时\(String(format: "%.1f", inferSeconds))s\(latency)\(src)"
    }
}

enum CaptionDisplayMode: String, CaseIterable, Identifiable {
    case bilingual = "双语", chineseOnly = "仅中文", originalOnly = "仅原文"
    var id: String { rawValue }
}

enum WhisperModel: String, CaseIterable, Identifiable {
    case tiny = "openai_whisper-tiny"
    case base = "openai_whisper-base"
    case small = "openai_whisper-small"
    /// large-v3-turbo 量化版（官方仓库最小的 turbo 变体，约 646MB）
    case largeV3Turbo = "openai_whisper-large-v3-v20240930_turbo_632MB"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .tiny: return "tiny（最快，约75MB）"
        case .base: return "base（均衡，约145MB）"
        case .small: return "small（默认，约465MB）"
        case .largeV3Turbo: return "large-v3-turbo（更准更耗电，约650MB）"
        }
    }
}

enum DownloadEndpoint: String, CaseIterable, Identifiable {
    case mirror = "镜像（hf-mirror，推荐）"
    case official = "官方（huggingface.co）"
    var id: String { rawValue }
    var url: String {
        switch self {
        case .mirror: return "https://hf-mirror.com"
        case .official: return "https://huggingface.co"
        }
    }
}

enum ModelState: Equatable {
    case idle
    case downloading(fraction: Double, downloaded: Int64, total: Int64)
    case loading
    case ready
    case failed(message: String, detail: String)
}

@MainActor
final class CaptionEngine: ObservableObject {
    @Published var lines: [CaptionLine] = []
    @Published var debugLog: [DebugEntry] = []
    @Published var modelState: ModelState = .idle
    var isReady: Bool { modelState == .ready }
    var status: String {
        switch modelState {
        case .idle: return "模型未下载"
        case .downloading(let f, _, _): return "正在下载模型 \(Int(f * 100))%…"
        case .loading: return "正在加载模型…"
        case .ready: return "模型就绪"
        case .failed(let m, _): return m
        }
    }

    private var whisper: WhisperKit?
    private var loadedModel: WhisperModel?
    private var buffer: [Float] = []
    private let lock = NSLock()
    private var worker: Task<Void, Never>?
    var language: CaptionLanguage = .japanese
    var enabled = true
    /// 幻听过滤：丢弃纯音乐段的假字幕（默认开）
    var hallucinationFilter = true
    var displayDelay: Double = 0
    /// 同时保留显示的句数（默认 1，新句替换旧句）
    var keepCount = 1
    /// 无新句时字幕停留秒数，超时淡出
    var holdSeconds: Double = 4
    /// 当前播放时间提供者（秒），用于日志时间戳
    var videoTimeProvider: () -> Double = { 0 }
    private var pending: [(line: CaptionLine, release: Date, chunkEndWall: Date)] = []

    // MARK: - 预识别（点播提前识别，字幕与语音同步上屏）
    var prefetchEnabled = true
    /// 提前量（秒）：15/30/60
    var prefetchAhead: Double = 30
    @Published private(set) var timeline: [TimedCaption] = []
    private var prefetchTask: Task<Void, Never>?
    private var prefetchAsset: AVURLAsset?
    private var prefetchFrom: Double = 0
    private var coveredUntil: Double = 0
    private var prefetchFailed = false
    private var prefetchFinished = false
    private var loggedTimelineIds = Set<UUID>()
    private var shownTimelineId: UUID?

    private let sampleRate = 16000
    private var windowSamples: Int { sampleRate * 3 }      // 3 秒窗口（v0.1.4 缩小降延迟）
    private var overlapSamples: Int { sampleRate }          // 1 秒重叠，每 2 秒步进推理

    func loadModel(_ model: WhisperModel, endpoint: DownloadEndpoint = .mirror, force: Bool = false) async {
        if case .downloading = modelState { return }
        if modelState == .loading { return }
        guard force || loadedModel != model || whisper == nil else { return }
        modelState = .downloading(fraction: 0, downloaded: 0, total: 0)
        do {
            let folder = try await WhisperKit.download(
                variant: model.rawValue,
                endpoint: endpoint.url
            ) { [weak self] progress in
                let fraction = progress.fractionCompleted
                let done = progress.completedUnitCount
                let total = progress.totalUnitCount
                Task { @MainActor in
                    guard let self, case .downloading = self.modelState else { return }
                    self.modelState = .downloading(fraction: fraction, downloaded: done, total: total)
                }
            }
            modelState = .loading
            whisper = try await WhisperKit(WhisperKitConfig(
                model: model.rawValue,
                modelEndpoint: endpoint.url,
                modelFolder: folder.path,
                download: false
            ))
            loadedModel = model
            modelState = .ready
            startWorkerIfNeeded()
        } catch {
            whisper = nil
            loadedModel = nil
            modelState = .failed(message: Self.friendlyMessage(for: error),
                                  detail: String(describing: error))
        }
    }

    private static func friendlyMessage(for error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut: return "下载超时，请检查网络后重试（可切换下载源）"
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "网络已断开，请联网后重试"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost:
                return "连不上下载服务器，可切换下载源后重试"
            default: break
            }
        }
        return "模型下载/加载失败，请重试"
    }

    /// 由音频 tap 线程调用
    nonisolated func append(_ samples: [Float]) {
        Task { @MainActor in self.enqueue(samples) }
    }

    private func enqueue(_ samples: [Float]) {
        lock.lock(); buffer.append(contentsOf: samples)
        if buffer.count > sampleRate * 30 { buffer.removeFirst(buffer.count - sampleRate * 30) }
        lock.unlock()
    }

    func reset() {
        lock.lock(); buffer.removeAll(); lock.unlock()
        lines = []
        pending = []
        timeline = []
        shownTimelineId = nil
        prefetchTask?.cancel()
        prefetchTask = nil
    }

    /// 播放/seek 后调用：从 from 处提前识别 prefetchAhead 秒
    func startPrefetch(asset: AVURLAsset, from: Double) {
        prefetchAsset = asset
        prefetchFrom = from
        coveredUntil = from
        prefetchFailed = false
        prefetchFinished = false
        timeline = []
        shownTimelineId = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        guard prefetchEnabled else { return }
        prefetchTask = Task { [weak self] in await self?.prefetchLoop() }
    }

    /// 设置里重新打开预识别时，从当前播放位置恢复
    func resumePrefetchIfNeeded() {
        guard prefetchEnabled, prefetchTask == nil, let asset = prefetchAsset else { return }
        startPrefetch(asset: asset, from: videoTimeProvider())
    }

    private func prefetchLoop() async {
        while !Task.isCancelled {
            guard prefetchEnabled, !prefetchFailed, !prefetchFinished,
                  let asset = prefetchAsset else { return }
            guard isReady, enabled else {
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            let target = videoTimeProvider() + prefetchAhead
            if coveredUntil >= target {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            // 每次往前读 10 秒音频（只提前有限时长，不整片下载）
            let segStart = coveredUntil
            let segEnd = segStart + 10
            do {
                let samples = try await Self.readAudio(asset: asset, from: segStart, to: segEnd)
                if Task.isCancelled { return }
                if samples.count < sampleRate / 2 {
                    prefetchFinished = true
                    return
                }
                let segSeconds = Double(samples.count) / Double(sampleRate)
                var offset = 0.0
                while offset + 1.5 <= segSeconds {
                    if Task.isCancelled { return }
                    let startIdx = Int(offset * Double(sampleRate))
                    let endIdx = min(startIdx + windowSamples, samples.count)
                    let chunk = Array(samples[startIdx..<endIdx])
                    if let (text, infer) = await transcribeChunk(chunk) {
                        let entry = TimedCaption(start: segStart + offset,
                                                 end: segStart + offset + 3,
                                                 original: text, translated: nil,
                                                 inferSeconds: infer)
                        if timeline.last?.original != text,
                           !(timeline.last?.original.contains(text) ?? false) {
                            timeline.append(entry)
                        }
                    }
                    offset += 2
                }
                coveredUntil = segStart + segSeconds
                if segSeconds < 9 { prefetchFinished = true }
            } catch {
                prefetchFailed = true
                debugLog.append(DebugEntry(
                    id: UUID(), videoTime: videoTimeProvider(),
                    original: "[预识别不可用（该流不支持提前读音频），退回实时识别]",
                    translated: nil, inferSeconds: 0, source: "系统"))
                return
            }
        }
    }

    /// 用 AVAssetReader 按时间范围读音频轨，转 16kHz 单声道 Float32
    private nonisolated static func readAudio(asset: AVURLAsset,
                                              from: Double, to: Double) async throws -> [Float] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw NSError(domain: "prefetch", code: 1) }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: from, preferredTimescale: 600),
            end: CMTime(seconds: to, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw NSError(domain: "prefetch", code: 2) }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "prefetch", code: 3)
        }
        var samples: [Float] = []
        while reader.status == .reading {
            guard let buffer = output.copyNextSampleBuffer() else { break }
            if let block = CMSampleBufferGetDataBuffer(buffer) {
                var length = 0
                var pointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                               totalLengthOut: &length,
                                               dataPointerOut: &pointer) == noErr,
                   let pointer, length > 0 {
                    let count = length / MemoryLayout<Float>.size
                    pointer.withMemoryRebound(to: Float.self, capacity: count) { floats in
                        samples.append(contentsOf: UnsafeBufferPointer(start: floats, count: count))
                    }
                }
            }
        }
        if reader.status == .failed {
            throw reader.error ?? NSError(domain: "prefetch", code: 4)
        }
        return samples
    }

    /// 时间线命中则直接上屏，返回 true 表示当前由预识别覆盖
    private func showFromTimeline() -> Bool {
        guard prefetchEnabled, !timeline.isEmpty else { return false }
        let t = videoTimeProvider() + displayDelay
        guard let entry = timeline.last(where: { $0.start <= t && t < $0.end + 1.5 }) else {
            return coveredUntil > t + 3
        }
        if shownTimelineId != entry.id {
            shownTimelineId = entry.id
            lines = [CaptionLine(original: entry.original, translated: entry.translated,
                                 videoTime: entry.start, inferSeconds: entry.inferSeconds)]
            if loggedTimelineIds.insert(entry.id).inserted {
                debugLog.append(DebugEntry(id: entry.id, videoTime: entry.start,
                                           original: entry.original,
                                           translated: entry.translated,
                                           inferSeconds: entry.inferSeconds,
                                           displayLatencyMs: 0, source: "预识别"))
                if debugLog.count > 500 { debugLog.removeFirst(debugLog.count - 500) }
            }
        } else if let translated = entry.translated, lines.first?.translated == nil {
            lines[0].translated = translated
        }
        return true
    }

    /// 翻译回填时间线（提前翻译，播放到时译文已就绪）
    func noteTimelineTranslation(id: UUID, translated: String) {
        if let idx = timeline.firstIndex(where: { $0.id == id }) {
            timeline[idx].translated = translated
        }
        noteTranslation(lineId: id, translated: translated)
    }

    private func flushPending() {
        let now = Date()
        while let first = pending.first, first.release <= now {
            var line = first.line
            line.shownAt = now
            lines.append(line)
            if let idx = debugLog.firstIndex(where: { $0.id == line.id }) {
                debugLog[idx].displayLatencyMs =
                    max(Int(now.timeIntervalSince(first.chunkEndWall) * 1000), 0)
            }
            pending.removeFirst()
        }
        let keep = max(keepCount, 1)
        if lines.count > keep { lines.removeFirst(lines.count - keep) }
        // 无新句超过停留时长则淡出消失
        lines.removeAll { now.timeIntervalSince($0.shownAt) > holdSeconds }
    }

    /// 翻译完成后回填日志
    func noteTranslation(lineId: UUID, translated: String) {
        if let idx = debugLog.firstIndex(where: { $0.id == lineId }) {
            debugLog[idx].translated = translated
        }
    }

    func clearDebugLog() { debugLog = [] }

    var debugLogText: String {
        (["# LiveCaptionPlayer 调试日志（时间戳为语音在视频中的近似位置）"]
            + debugLog.map(\.text)).joined(separator: "\n")
    }

    /// 去掉纯音乐段常见幻听：括号标注（音楽/エンディング/BGM 等）、重复短语
    /// 剥离 Whisper 特殊标记 <|...|>（双保险，options 已 skipSpecialTokens）
    static func stripSpecialTokens(_ raw: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<\\|[^|>]*\\|>") else { return raw }
        let range = NSRange(raw.startIndex..., in: raw)
        return regex.stringByReplacingMatches(in: raw, range: range, withTemplate: "")
    }

    static func stripHallucination(_ raw: String) -> String {
        var text = stripSpecialTokens(raw)
        // 括号标注整体移除，如 (音楽)（エンディング）[Music]【拍手】
        let bracketPattern = "[\\(\\（\\[【][^\\)\\）\\]】]{0,20}[\\)\\）\\]】]"
        if let regex = try? NSRegularExpression(pattern: bracketPattern) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        }
        let blacklist = ["音楽", "エンディング", "オープニング", "BGM",
                         "ご視聴ありがとうございました", "チャンネル登録",
                         "字幕", "拍手", "笑い声", "Music", "music"]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if blacklist.contains(trimmed) { return "" }
        // 重复短语：同一短句重复 3 次以上视为幻听
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        if compact.count >= 6 {
            for len in 2...6 where compact.count % len == 0 {
                let unit = String(compact.prefix(len))
                if String(repeating: unit, count: compact.count / len) == compact {
                    return ""
                }
            }
        }
        return trimmed
    }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !self.showFromTimeline() {
                    self.flushPending()
                    await self.processOnce()
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// 识别一段音频（实时与预识别共用），返回清洗后文本与推理耗时
    private func transcribeChunk(_ chunk: [Float]) async -> (String, Double)? {
        guard let whisper else { return nil }
        let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(chunk.count, 1)))
        guard rms > 0.005 else { return nil }
        let options = DecodingOptions(
            task: .transcribe,
            language: language.code,
            temperatureFallbackCount: 0,
            detectLanguage: language == .auto,
            skipSpecialTokens: true,
            withoutTimestamps: true
        )
        // 注意：不要收紧 noSpeech/logProb/compression 阈值——会触发
        // temperature fallback 多轮重试解码，字幕明显变慢（v0.1.3 教训）。
        // 幻听过滤按 segment 字段后处理，不影响解码轮次。
        let start = Date()
        guard let results = try? await whisper.transcribe(audioArray: chunk, decodeOptions: options)
        else { return nil }
        let infer = Date().timeIntervalSince(start)
        var text: String
        if hallucinationFilter {
            let segments = results.flatMap(\.segments).filter { segment in
                !(segment.noSpeechProb > 0.6 && segment.avgLogprob > -0.5)
                    && segment.noSpeechProb <= 0.85
            }
            text = segments.isEmpty ? "" : segments.map(\.text).joined()
            text = Self.stripHallucination(text)
        } else {
            text = Self.stripSpecialTokens(results.map(\.text).joined())
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("[BLANK_AUDIO]") else { return nil }
        return (text, infer)
    }

    private func processOnce() async {
        guard enabled, let whisper else { return }
        lock.lock()
        guard buffer.count >= windowSamples else { lock.unlock(); return }
        let chunk = Array(buffer.prefix(windowSamples))
        buffer.removeFirst(windowSamples - overlapSamples)
        // 窗口音频结束的墙钟时刻近似：当前时刻减去窗口之后已缓冲的音频时长
        let extraSeconds = Double(max(buffer.count - overlapSamples, 0)) / Double(sampleRate)
        let chunkEndWall = Date().addingTimeInterval(-extraSeconds)
        lock.unlock()

        let speechTime = max(videoTimeProvider() - Double(windowSamples) / Double(sampleRate), 0)
        guard let (text0, infer) = await transcribeChunk(chunk) else { return }
        var text = text0
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("[BLANK_AUDIO]") else { return }
        let lastText = pending.last?.line.original ?? lines.last?.original
        if lastText != text, !(lastText?.contains(text) ?? false) {
            let line = CaptionLine(original: text, translated: nil,
                                   videoTime: speechTime, inferSeconds: infer)
            pending.append((line, Date().addingTimeInterval(max(displayDelay, 0)), chunkEndWall))
            debugLog.append(DebugEntry(id: line.id, videoTime: speechTime,
                                       original: text, translated: nil,
                                       inferSeconds: infer))
            if debugLog.count > 500 { debugLog.removeFirst(debugLog.count - 500) }
        }
        flushPending()
    }
}

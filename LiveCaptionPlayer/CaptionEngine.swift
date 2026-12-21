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

/// 调试日志一条
struct DebugEntry: Identifiable, Equatable {
    let id: UUID
    var videoTime: Double
    var original: String
    var translated: String?
    var inferSeconds: Double
    /// 语音窗口结束到字幕上屏的延迟（毫秒），上屏后回填
    var displayLatencyMs: Int?

    var text: String {
        let t = Int(videoTime)
        let stamp = String(format: "%02d:%02d.%d", t / 60, t % 60,
                           Int((videoTime - Double(t)) * 10))
        let latency = displayLatencyMs.map { " | 上屏延迟\($0)ms" } ?? ""
        return "[\(stamp)] \(original) | \(translated ?? "（未译）") | 耗时\(String(format: "%.1f", inferSeconds))s\(latency)"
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
                self.flushPending()
                await self.processOnce()
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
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

        // 简单能量 VAD：太安静跳过，避免幻听字幕
        let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(chunk.count))
        guard rms > 0.005 else { return }

        var options = DecodingOptions(
            task: .transcribe,
            language: language.code,
            temperatureFallbackCount: 0,
            detectLanguage: language == .auto,
            skipSpecialTokens: true,
            withoutTimestamps: true
        )
        // 注意：不要收紧 noSpeech/logProb/compression 阈值——会触发
        // temperature fallback 多轮重试解码，字幕明显变慢（v0.1.3 教训）。
        // 幻听过滤改在下方按 segment 字段后处理，不影响解码轮次。
        // chunk 是已播放音频，语音位置近似为当前播放时间减窗口长度
        let speechTime = max(videoTimeProvider() - Double(windowSamples) / Double(sampleRate), 0)
        let start = Date()
        guard let results = try? await whisper.transcribe(audioArray: chunk, decodeOptions: options) else { return }
        let infer = Date().timeIntervalSince(start)
        var text: String
        if hallucinationFilter {
            // 按 segment 的 noSpeechProb / avgLogprob 再过滤一层
            let segments = results.flatMap(\.segments).filter { segment in
                !(segment.noSpeechProb > 0.6 && segment.avgLogprob > -0.5)
                    && segment.noSpeechProb <= 0.85
            }
            text = segments.isEmpty
                ? ""
                : segments.map(\.text).joined()
            text = Self.stripHallucination(text)
        } else {
            text = Self.stripSpecialTokens(results.map(\.text).joined())
        }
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

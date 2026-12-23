import AVFoundation
import Compression
import Foundation
import WhisperKit
import SherpaOnnx
import HaasCoreML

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
    var id = UUID()
    var original: String
    var translated: String?
    /// 译文来源：Google / 苹果
    var translatedSource: String?
    /// 该句语音在视频中的近似时间（秒）
    var videoTime: Double = 0
    var endTime: Double = 0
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
    var translatedSource: String?
    var inferSeconds: Double = 0
    var contextUsed: Bool = false
    var windowStart: Double = 0
}

/// Whisper segment（相对窗口的起止秒）
struct SegmentResult {
    var text: String
    var start: Double
    var end: Double
}

/// 调试日志一条
struct DebugEntry: Identifiable, Equatable {
    let id: UUID
    var videoTime: Double
    var original: String
    var translated: String?
    /// 译文来源：Google / 苹果
    var translatedSource: String?
    var inferSeconds: Double
    /// 语音窗口结束到字幕上屏的延迟（毫秒），上屏后回填
    var displayLatencyMs: Int?
    /// 来源：预识别 / 实时 / 系统
    var source: String = "实时"
    /// 本窗口识别是否带上一句上下文（promptTokens）
    var contextUsed: Bool = false
    /// 句子真实结束时间（segment 时间戳换算）；nil 表示未知
    var sentenceEnd: Double?
    /// 识别窗口在视频中的起始时间
    var windowStart: Double?

    static func stamp(_ v: Double) -> String {
        let t = Int(max(v, 0))
        return String(format: "%02d:%02d.%d", t / 60, t % 60,
                      Int((max(v, 0) - Double(t)) * 10))
    }

    var text: String {
        let stamp = Self.stamp(videoTime)
        let range = sentenceEnd.map { "-\(Self.stamp($0))" } ?? ""
        let win = windowStart.map { " 窗口\(Self.stamp($0))" } ?? ""
        let latency = displayLatencyMs.map { " | 上屏延迟\($0)ms" } ?? ""
        let src = " | \(source)"
        let ctx = source == "系统" ? "" : (contextUsed ? " | 带上下文" : " | 无上下文")
        let tsrc = translatedSource.map { " | 译:\($0)" } ?? ""
        return "[\(stamp)\(range)\(win)] \(original) | \(translated ?? "（未译）") | 耗时\(String(format: "%.1f", inferSeconds))s\(latency)\(src)\(ctx)\(tsrc)"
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
    /// kotoba-whisper v2.2 日语专用（large-v3 蒸馏+ReazonSpeech 训练，
    /// 社区 CoreML 版 yslinear/kotoba-whisper-v2.2-coreml，约 1.5GB）
    case kotoba = "kotoba-tech_kotoba-whisper-v2.2"
    /// kotoba 量化版（自转换 6-bit 调色板量化 CoreML，约 513MB，
    /// 从公开模型仓库 Release 下载 zip 解压）
    case kotobaQuantized = "kotoba-whisper-quantized"
    /// Qwen3-ASR 0.6B int8（sherpa-onnx 引擎，多语言，约 990MB）
    case qwen3 = "sherpa-onnx-qwen3-asr-0.6B-int8"
    /// SenseVoice-Small int8（sherpa-onnx，中日韩英粤，约240MB，快）
    case senseVoice = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"
    /// ReazonSpeech Zipformer 日语（sherpa-onnx transducer，约177MB，快）
    case reazon = "sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01"
    /// Haas-ja-v1.5 日语（sherpa-onnx 社区 int8 版，CER 5.11% 开源最准，约908MB）
    case haas = "sherpa-onnx-haas-ja-v1.5-int8"
    /// Haas-ja-v1.5 官方 CoreML int8 流式版（third-intelligence，约684MB，
    /// LiveSession 原生流式 0.8s 延迟，与 sherpa 版并存对比）
    case haasStream = "haas-ja-v1.5-coreml-int8"
    var id: String { rawValue }
    var shortName: String {
        switch self {
        case .tiny: return "tiny"
        case .base: return "base"
        case .small: return "small"
        case .largeV3Turbo: return "large-v3-turbo"
        case .kotoba: return "kotoba-whisper"
        case .kotobaQuantized: return "kotoba量化版"
        case .qwen3: return "Qwen3-ASR"
        case .senseVoice: return "SenseVoice"
        case .reazon: return "ReazonSpeech"
        case .haas: return "Haas-ja-v1.5(sherpa)"
        case .haasStream: return "Haas流式"
        }
    }
    /// 已知约总大小（MB），下载回调不给字节数时估算进度显示
    var approxMB: Double {
        switch self {
        case .tiny: return 75
        case .base: return 145
        case .small: return 465
        case .largeV3Turbo: return 646
        case .kotoba: return 1533
        case .kotobaQuantized: return 513
        case .qwen3: return 987
        case .senseVoice: return 240
        case .reazon: return 177
        case .haas: return 908
        case .haasStream: return 717
        }
    }
    var label: String {
        switch self {
        case .tiny: return "tiny（最快，约75MB）"
        case .base: return "base（均衡，约145MB）"
        case .small: return "small（默认，约465MB）"
        case .largeV3Turbo: return "large-v3-turbo（更准更耗电，约650MB）"
        case .kotoba: return "kotoba-whisper 日语专用（约1.5GB）"
        case .kotobaQuantized: return "kotoba-whisper 量化版 日语专用（约513MB）"
        case .qwen3: return "Qwen3-ASR 0.6B（多语言，约990MB）"
        case .senseVoice: return "SenseVoice-Small（中日韩英粤，快，约240MB）"
        case .reazon: return "ReazonSpeech Zipformer（日语，快，约177MB）"
        case .haas: return "Haas-ja-v1.5 sherpa版（日语，最准，约908MB）"
        case .haasStream: return "Haas-ja-v1.5 流式版（日语，最准，约684MB）"
        }
    }
    /// 模型管理紧凑行小字说明（大小由状态行合并显示）
    var detail: String {
        switch self {
        case .tiny: return "最快"
        case .base: return "均衡"
        case .small: return "默认"
        case .largeV3Turbo: return "更准更耗电"
        case .kotoba: return "日语专用"
        case .kotobaQuantized: return "日语专用 · 量化版"
        case .qwen3: return "0.6B · 多语言"
        case .senseVoice: return "中日韩英粤 · 快"
        case .reazon: return "Zipformer · 日语 · 快"
        case .haas: return "日语 · 最准 · sherpa int8"
        case .haasStream: return "日语 · 最准 · CoreML流式"
        }
    }
    /// kotoba 系（原版/量化版）：固定日语、关 prompt、withoutTimestamps
    var isKotoba: Bool { self == .kotoba || self == .kotobaQuantized }
    /// sherpa-onnx 引擎模型（与 WhisperKit 二选一）
    var isSherpa: Bool { self == .qwen3 || self == .senseVoice || self == .reazon || self == .haas }
    /// 官方 CoreML 流式引擎
    var isHaasStream: Bool { self == .haasStream }
    /// 手动逐文件下载（自定义仓库）
    var isManualDownload: Bool { isKotoba || isSherpa || isHaasStream }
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
    case downloading(model: WhisperModel, fraction: Double, downloaded: Int64, total: Int64)
    case loading(model: WhisperModel, local: Bool)
    case ready
    case failed(message: String, detail: String)
}

@MainActor
final class CaptionEngine: ObservableObject {
    @Published var lines: [CaptionLine] = []
    @Published var debugLog: [DebugEntry] = []
    @Published var modelState: ModelState = .idle
    /// 已下载模型管理：每个模型本地占用字节（0=未下载），刷新后更新
    @Published private(set) var modelSizes: [WhisperModel: Int64] = [:]
    /// 当前已加载使用的模型（模型管理页标注「使用中」）
    @Published private(set) var activeModel: WhisperModel?
    var isReady: Bool { modelState == .ready }
    var status: String {
        switch modelState {
        case .idle: return "模型未下载"
        case .downloading(_, let f, _, _): return "正在下载模型 \(Int(f * 100))%…"
        case .loading(let m, _):
            return m.isHaasStream
                ? "正在加载 Haas流式…（首次需编译神经引擎，约30-80秒，请稍候）"
                : "正在加载 \(m.shortName)…"
        case .ready: return "模型就绪"
        case .failed(let m, _): return m
        }
    }

    private var whisper: WhisperKit?
    /// Qwen3-ASR 的 sherpa-onnx 识别器（与 whisper 二选一）
    private var sherpa: SherpaOnnxOfflineRecognizer?
    /// Haas 官方 CoreML 流式识别器（与 whisper/sherpa 三选一）
    private var haas: HaasTranscriber?
    /// 实时流式会话（持久，seek/换视频/切模型时重建）
    private var haasLive: LiveSession?
    private var haasLiveStartVideoTime: Double = 0
    private var haasCommittedCount = 0
    private var haasFedSamples = 0
    /// HaasTranscriber 非线程安全：预识别段与实时会话共用同一实例，
    /// 用门闩串行化，防并发 step 互相踩（关预识别瞬间在途段仍在跑）
    private var haasBusy = false
    private func acquireHaas() async {
        while haasBusy { try? await Task.sleep(nanoseconds: 50_000_000) }
        haasBusy = true
    }
    /// 最近一次 tap PCM 到达墙钟（HLS 无 tap 时靠它判断要不要分片喂实时）
    private var lastTapPCMWall: Date?
    /// HLS 分片喂实时任务（预识别关 + tap 无 PCM 时跟随播放位置喂音频）
    private var hlsRealtimeTask: Task<Void, Never>?
    private var hlsFedUntil: Double?
    /// 流式暂定文本（draft，未定稿；增量翻译走 Google/苹果小字预览，
    /// 定稿后由正式句的 DeepL/Google/苹果翻译替换）
    @Published private(set) var streamDraft = ""
    /// draft 增量译文（小字预览，不消耗 DeepL 额度）
    @Published private(set) var streamDraftTranslation = ""
    private var streamDraftExpiry: Task<Void, Never>?
    private var draftTranslationTask: Task<Void, Never>?
    private var draftTranslationGeneration = 0
    /// 上次 draft 翻译请求的原文与时刻（节流：约 1 秒一次，
    /// 文本增长 ≥6 字或句末标点出现时提前）
    private var lastDraftTranslationSource: String?
    private var lastDraftTranslationAt: Date?
    /// 当前 streamDraftTranslation 对应的原文（判断译文是否已跟上 draft）
    private var streamDraftTranslationFor: String?
    /// 待苹果翻译兜底的 draft 原文（仅苹果模式，或 Google 失败时由
    /// ContentView 的 translationTask 领取翻译）
    private var draftAppleFallback: String?

    /// draft 预览过期清除：无新 draft 2.5 秒后消失（暂停/片尾/静音残留）
    private func setStreamDraft(_ draft: String) {
        let changed = draft != streamDraft
        if changed { streamDraft = draft }
        streamDraftExpiry?.cancel()
        guard !draft.isEmpty else {
            clearDraftTranslation()
            return
        }
        streamDraftExpiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.streamDraft = ""
            self?.clearDraftTranslation()
        }
        if changed { scheduleDraftTranslation(draft) }
    }

    private func clearDraftTranslation() {
        draftTranslationTask?.cancel()
        draftTranslationTask = nil
        draftTranslationGeneration += 1
        streamDraftTranslation = ""
        streamDraftTranslationFor = nil
        draftAppleFallback = nil
        lastDraftTranslationSource = nil
        lastDraftTranslationAt = nil
    }

    /// 翻译引擎/显示模式变更后，按新设置重排当前 draft 的增量翻译
    func draftTranslationSettingsChanged() {
        draftTranslationTask?.cancel()
        draftTranslationGeneration += 1
        draftAppleFallback = nil
        lastDraftTranslationSource = nil
        lastDraftTranslationAt = nil
        if streamDraft.isEmpty {
            streamDraftTranslation = ""
            streamDraftTranslationFor = nil
        } else {
            scheduleDraftTranslation(streamDraft)
        }
    }

    /// draft 增量翻译：节流约 1 秒一次（增长 ≥6 字/句末标点提前到
    /// 0.15 秒防抖后发），新 draft 取消旧请求、旧结果按代次丢弃。
    /// 只用 Google（免费）或苹果兜底，不碰 DeepL 额度；定稿句仍走
    /// 原有 DeepL 优先管线正式翻译并替换小字预览。
    private func scheduleDraftTranslation(_ draft: String) {
        guard language.needsTranslation,
              displayModeName != CaptionDisplayMode.originalOnly.rawValue
        else {
            clearDraftTranslation()
            return
        }
        // 1 字 draft 多为噪声，等长一点再译（旧译文先留着防闪烁）
        guard draft.count >= 2 else { return }
        guard draft != lastDraftTranslationSource,
              draft != streamDraftTranslationFor else { return }
        let now = Date()
        let since = lastDraftTranslationAt.map { now.timeIntervalSince($0) }
        let growth = draft.count - (lastDraftTranslationSource?.count ?? 0)
        let sentenceEnd = draft.last.map { "。！？!?…".contains($0) } ?? false
        let delay: Double
        if since == nil || growth >= 6 || sentenceEnd || (since ?? 0) >= 1 {
            delay = 0.15
        } else {
            delay = max(0.15, 1 - (since ?? 0))
        }
        draftTranslationGeneration += 1
        let generation = draftTranslationGeneration
        draftTranslationTask?.cancel()
        draftTranslationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  generation == self.draftTranslationGeneration,
                  draft == self.streamDraft else { return }
            self.lastDraftTranslationSource = draft
            self.lastDraftTranslationAt = Date()
            // 仅苹果（离线）模式不走 Google，交给苹果会话翻译
            if self.translationEngineName == "仅苹果（离线）" {
                self.draftAppleFallback = draft
                return
            }
            let result = await GoogleTranslator.shared.translate(draft)
            guard !Task.isCancelled,
                  generation == self.draftTranslationGeneration,
                  draft == self.streamDraft else { return }
            if let text = result.text {
                self.streamDraftTranslation = text
                self.streamDraftTranslationFor = draft
                self.draftAppleFallback = nil
                self.addSystemLog(
                    key: "draft-translation",
                    message: "[draft 增量翻译已启用：Google 节流约1s/次小字预览，定稿后正式翻译替换]")
            } else {
                // Google 失败/冷却：苹果兜底一次（ContentView 领取）
                self.draftAppleFallback = draft
            }
        }
    }

    /// ContentView 苹果翻译会话领取待兜底的 draft（已译/已过期返回 nil）
    func draftAppleFallbackSource() -> String? {
        guard let draft = draftAppleFallback, draft == streamDraft,
              streamDraftTranslationFor != draft else { return nil }
        return draft
    }

    /// 苹果兜底译文回填（draft 已变化则丢弃，防旧译文盖新句）
    func applyDraftTranslation(_ text: String, for source: String) {
        guard source == streamDraft, !text.isEmpty else { return }
        streamDraftTranslation = text
        streamDraftTranslationFor = source
        draftAppleFallback = nil
        addSystemLog(
            key: "draft-translation",
            message: "[draft 增量翻译已启用：苹果兜底小字预览，定稿后正式翻译替换]")
    }
    private var loadedModel: WhisperModel? {
        didSet {
            // 换模型：旧模型预识别/缓存字幕自动失效，从当前位置按
            // 新模型重建时间线（缓存按模型分文件，不会误读旧结果）
            guard let model = loadedModel, model != oldValue,
                  prefetchEnabled, let asset = prefetchAsset else { return }
            let headers = prefetchOptions["AVURLAssetHTTPHeaderFieldsKey"]
                as? [String: String] ?? [:]
            startPrefetch(asset: asset, from: videoTimeProvider(),
                          headers: headers, force: true)
        }
    }
    /// 设置里选中的模型（加载完成前缓存查找用它，缓存命中不等模型）
    var selectedModel: WhisperModel?
    /// 字幕缓存开关（默认开；关则不读不写持久缓存）
    var captionCacheEnabled = true
    /// 最近一个已加载模型的实例缓存：切回时秒切（内存只保留一个旧的）
    private var cachedWhisper: (model: WhisperModel, kit: WhisperKit)?
    private var cachedSherpa: (model: WhisperModel, rec: SherpaOnnxOfflineRecognizer)?
    private var cachedHaas: HaasTranscriber?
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

    // MARK: - 预识别（默认开，点播提前识别，字幕与语音同步上屏）
    var prefetchEnabled = true
    /// 提前量基准（秒）：15/30/60，实际提前量在此基础上自适应
    var prefetchAhead: Double = 30
    /// 预识别推理速度 EMA（推理秒/音频秒，越小越快）
    private var prefetchInferRatioEMA: Double?
    /// 连续缓存命中段数（命中越多提前量放得越开，命中几乎零成本）
    private var cacheHitStreak = 0
    /// 上一次 Haas 预识别实际窗口秒数（动态窗口，环境日志用）
    private var lastHaasBatchSeconds: Double = 10
    /// seek/起播后待降窗：跳到未缓存位置先回默认窗口（Haas 6s）
    /// 快速出首句，缓存/预取重新领先后再动态拉大；
    /// 若 seek 落点本身有缓存连中，领先已成立则不降窗
    private var prefetchWarmupPending = true
    /// 当前视频的预识别提前量上限（nil=不限）：Emby/Jellyfin 转码
    /// HLS 的分片是 ffmpeg 按请求现生成的，预识别抢跑到播放位置
    /// 前 60-120 秒要分片，会把转码任务反复拽到未来位置，AVPlayer
    /// 当前分片反而断粮、表现为播不了/一直转圈。这类流把提前量
    /// 钳到 24 秒（仍够字幕同步），CDN 型 HLS 不受影响。
    private var prefetchAheadCap: Double?
    /// 自适应提前量：识别快自动扩大（基准×3，上限 120s）备足字幕+
    /// 翻译预取时间；识别慢自动收紧（基准×0.66，下限 15s）防落后
    /// 追赶式跳段；缓存连续命中再放大。翻译预取另有 45s 窗口限额度。
    var effectivePrefetchAhead: Double {
        var factor = 1.0
        if let ratio = prefetchInferRatioEMA {
            if ratio < 0.25 { factor = 3 }
            else if ratio < 0.5 { factor = 2 }
            else if ratio > 0.9 { factor = 0.66 }
        }
        if cacheHitStreak >= 3 { factor = max(factor, 4) }
        let ahead = min(max(prefetchAhead * factor, 15), 120)
        if let cap = prefetchAheadCap { return min(ahead, cap) }
        return ahead
    }
    /// 缓存查找用的模型标识（加载中用选中模型，命中不等模型就绪）
    private var cacheModel: WhisperModel? {
        loadedModel ?? selectedModel ?? activeModel
    }
    @Published private(set) var timeline: [TimedCaption] = []
    private var prefetchTask: Task<Void, Never>?
    private var prefetchAsset: AVURLAsset?
    /// 预识别专用 URL/请求头：每次读取都新建独立 AVURLAsset，
    /// 不能与 AVPlayerItem 共用同一资产（Reader 读正在播放的资产会失败）
    private var prefetchURL: URL?
    private var prefetchOptions: [String: Any] = [:]
    private var prefetchHeaders: [String: String] = [:]
    /// HLS 分片管线（加密 HLS 无音频轨、Reader 读不了时走这条）；
    /// 换视频时重建，同一视频复用（分片/密钥缓存都在里面）
    private var hlsSource: HLSAudioSource?
    /// HLS 分片管线已成功读到音频（启用后 tap 无 PCM 属预期，不再告警）
    @Published private(set) var hlsPipelineActive = false
    /// 当前是 HLS 且预识别开着：字幕走分片管线，tap 捕获不到属预期
    var hlsPipelineExpected: Bool { hlsSource != nil && prefetchEnabled }
    /// 上一句已接受（上屏/入时间线）的文本与起始时间，用于识别
    /// 静音/音乐段上下文 prompt 引发的同句幻听循环
    private var lastPrefetchAccepted: (text: String, start: Double)?
    private var lastRealtimeAccepted: (text: String, start: Double)?
    /// 实时连续重复次数：连续重复才清上下文（窗口重叠的正常去重不清）
    private var realtimeDupStreak = 0
    /// 字幕在 segment 结束后再停留的宽限秒数，超时自动淡出（预识别/实时统一）
    static let captionGraceSeconds: Double = 1.2
    /// 合并条目显示时长上限：碎片合并后 end 可能被拉到 13s，显示最长 8s 淡出
    static let maxDisplaySeconds: Double = 6
    /// 每条字幕最短显示秒数：滚动窗口每 3 秒刷一句时不许刚上屏就被换掉，
    /// 换句/淡出都等满 2 秒（预识别与实时统一，观感优化）
    static let minDisplaySeconds: Double = 1.4
    /// 暂缓的碎片句：<4 字或未完句先不上屏，等下一窗口合并/补全后再上，
    /// 避免碎片单独闪现；等满一窗仍无下文则照常上屏（短应答不丢）
    private struct HeldCaption {
        var text: String
        var start: Double
        var end: Double
        var infer: Double
        var ctx: Bool
        var windowStart: Double
        var chunkEndWall: Date
    }
    private var heldRealtime: HeldCaption?
    private var heldPrefetch: HeldCaption?
    private var lastPrefetchURLString: String?
    /// 系统提示去重：同类只记一次（换视频时清空）
    private var systemLogKeys = Set<String>()
    private var prefetchFrom: Double = 0
    @Published private(set) var coveredUntil: Double = 0
    private var prefetchFailed = false
    private var prefetchFinished = false
    private var loggedTimelineIds = Set<UUID>()
    private var shownTimelineId: UUID?
    private var prefetchTriggerCount = 0
    /// 预识别单循环标识：同一视频只保留一个循环，新触发只更新目标位置，
    /// 不取消正在读取的段（旧实现每次触发都 cancel，Reader/导出被停止
    /// 报 AVFoundationErrorDomain -11838，且取消被误记为预识别失败）
    private var prefetchLoopId = 0
    private var prefetchLoopRunning = false
    /// 每次 startPrefetch 自增；段读取/识别期间 epoch 变了说明 seek/换视频，
    /// 该段结果丢弃、循环跳到新目标，但不取消正在进行的读取
    private var prefetchEpoch = 0
    /// 实时音频缓冲首采样对应的视频时间（近似），用于窗口起始换算
    private var bufferStartVideoTime: Double?
    /// 本次播放累计收到的 PCM 采样数（调试：确认 tap 是否真的拿到音频）
    private(set) var receivedSamples = 0

    private let sampleRate = 16000
    /// 识别窗口长度（秒），设置可选 3/4/6，默认 4（3 秒误听明显增多）
    var windowSeconds: Double = 4
    /// 窗口时长手动可调 2-10s（设置滑杆，步进 0.5s），快慢模型都生效：
    /// 慢模型（未量化 kotoba/Qwen3）整段策略下窗口即段长、不重叠；
    /// 快模型步进=窗口一半。改动即时生效（下一窗起）并记环境日志。
    /// 用户是否手动调过窗口；未调过时按模型给推荐值（慢 10s/快 sherpa 6s）
    var windowManuallySet = false
    var effectiveWindowSeconds: Double {
        if windowManuallySet { return min(max(windowSeconds, 2), 10) }
        if isSlowModel { return 10 }
        if loadedModel == .senseVoice || loadedModel == .reazon || loadedModel == .haas || loadedModel == .haasStream { return 6 }
        return min(max(windowSeconds, 2), 10)
    }
    var isSlowModel: Bool { loadedModel == .kotoba || loadedModel == .qwen3 }
    var stepSeconds: Double {
        isSlowModel ? effectiveWindowSeconds : effectiveWindowSeconds / 2
    }
    private var windowSamples: Int { Int(Double(sampleRate) * effectiveWindowSeconds) }
    private var overlapSamples: Int { windowSamples - Int(Double(sampleRate) * stepSeconds) }
    /// 上下文识别：上一句文本经 promptTokens 喂给下一窗口（默认开）
    var contextEnabled = true
    /// 环境信息（日志头/变更行用，由 ContentView.applySettings 同步）
    var translationEngineName = "Google 优先（苹果兜底）"
    var displayModeName = "双语"
    private var lastEnvironmentSignature = ""
    var environmentLine: String {
        let info = Bundle.main.infoDictionary
        let ver = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        var parts: [String] = []
        parts.append("App v\(ver)(\(build))")
        parts.append("模型=\(loadedModel?.shortName ?? "未加载")")
        parts.append("窗口=\(String(format: "%.1f", effectiveWindowSeconds))s")
        parts.append("步进=\(String(format: "%.1f", stepSeconds))s")
        parts.append(prefetchEnabled
            ? "预识别=开/提前\(Int(prefetchAhead))s(自适应至\(Int(effectivePrefetchAhead))s)"
            : "预识别=关")
        parts.append("字幕缓存=\(captionCacheEnabled ? "开" : "关")")
        if loadedModel == .haasStream {
            parts.append("Haas窗=动态随领先量上限20s(上次\(Int(lastHaasBatchSeconds))s)")
        }
        parts.append("翻译=\(translationEngineName)")
        parts.append("语言=\(language.rawValue)")
        parts.append("幻听过滤=\(hallucinationFilter ? "开" : "关")")
        parts.append("上下文=\(contextEnabled ? "开" : "关")")
        parts.append("字幕=\(displayModeName)")
        return parts.joined(separator: " ")
    }
    /// 配置/模型变化时补一行环境变更日志（签名相同不重复记）
    func logEnvironmentChange() {
        let line = environmentLine
        guard line != lastEnvironmentSignature else { return }
        lastEnvironmentSignature = line
        addDebug(DebugEntry(id: UUID(), videoTime: videoTimeProvider(),
                            original: "[环境变更：\(line)]", translated: nil,
                            inferSeconds: 0, source: "系统"))
    }
    private var lastRealtimeText: String?
    /// 识别原始结果日志计数（只记前若干次与异常情况，避免刷屏）
    private var rawTranscribeLogCount = 0
    /// 预识别入队/丢弃决策日志计数（前若干次全记，定位不上屏原因）
    private var timelineDecisionLogCount = 0
    private var lastPrefetchText: String?

    /// 模型下载持久目录（Application Support，不会被系统像 Caches 那样清理）
    private nonisolated static var downloadBase: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask).first?
            .appendingPathComponent("WhisperModels")
    }

    func loadModel(_ model: WhisperModel, endpoint: DownloadEndpoint = .mirror, force: Bool = false) async {
        if case .downloading = modelState { return }
        if case .loading = modelState { return }
        guard force || loadedModel != model || (whisper == nil && sherpa == nil && haas == nil) else { return }
        let switchStart = Date()
        func logSwitch(_ how: String) {
            let ms = Int(Date().timeIntervalSince(switchStart) * 1000)
            addSystemLog(key: "model-switch-\(model.rawValue)-\(ms)",
                         message: "[模型切换 \(model.shortName)：\(how)，耗时 \(ms)ms]")
        }
        // 缓存命中：切回最近加载过的模型秒切
        if !force {
            if let c = cachedWhisper, c.model == model {
                if let cur = loadedModel, let w = whisper { cachedWhisper = (cur, w) }
                whisper = c.kit; sherpa = nil; haas = nil; resetHaasLive(); loadedModel = model
                activeModel = model; modelState = .ready
                logEnvironmentChange(); logSwitch("缓存命中")
                startWorkerIfNeeded(); return
            }
            if let c = cachedSherpa, c.model == model {
                if let cur = loadedModel, let r = sherpa { cachedSherpa = (cur, r) }
                sherpa = c.rec; whisper = nil; haas = nil; resetHaasLive()
                loadedModel = model
                activeModel = model; modelState = .ready
                logEnvironmentChange(); logSwitch("缓存命中")
                startWorkerIfNeeded(); return
            }
            if model.isHaasStream, let c = cachedHaas {
                haas = c; whisper = nil; sherpa = nil; resetHaasLive()
                loadedModel = model
                activeModel = model; modelState = .ready
                logEnvironmentChange(); logSwitch("缓存命中")
                startWorkerIfNeeded(); return
            }
        }
        // 先切到加载状态让 UI 立刻有反馈，耗时操作全放后台
        modelState = .loading(model: model, local: true)
        await Task.yield()
        // 本地已有完整模型：直接本地加载，跳过联网检查/下载（目录扫描放后台不卡 UI）
        let check = await Task.detached(priority: .userInitiated) {
            Self.localModelCheck(for: model)
        }.value
        addSystemLog(key: "model-check-\(model.rawValue)-\(check.found != nil)",
                     message: "[本地模型检查 \(model.shortName)：\(check.detail)]")
        if let local = check.found {
            if model.isSherpa {
                if await loadSherpa(model, folder: local) { return }
                // 加载失败落到下面重新下载
            } else if model.isHaasStream {
                if await loadHaas(folder: local) { return }
            } else {
            if model.isKotoba { Self.sanitizeKotobaConfig(folder: local) }
            do {
                let kit = try await Task.detached(priority: .userInitiated) {
                    try await WhisperKit(WhisperKitConfig(
                        model: model.rawValue,
                        modelEndpoint: endpoint.url,
                        modelFolder: local.path,
                        tokenizerFolder: model.isKotoba ? local : nil,
                        download: false
                    ))
                }.value
                if let cur = loadedModel, let w = whisper, cur != model {
                    cachedWhisper = (cur, w)
                }
                whisper = kit
                sherpa = nil; haas = nil; resetHaasLive()
                loadedModel = model
                logEnvironmentChange()
                activeModel = model
                modelState = .ready
                refreshModelSizes()
                startWorkerIfNeeded()
                return
            } catch {
                // 本地加载失败（文件损坏/tokenizer 缺失等）：记原因后重新下载
                addSystemLog(key: "model-local-load-fail-\(model.rawValue)",
                             message: "[本地模型加载失败 \(model.shortName)，重新下载。原因：\(error)]")
                UserDefaults.standard.removeObject(forKey: Self.folderKey(model))
                whisper = nil
                loadedModel = nil
            }
            }
        }
        guard await downloadModel(model, endpoint: endpoint) != nil else { return }
        guard let folder = Self.localModelCheck(for: model).found else {
            modelState = .failed(message: "模型下载完成但本地文件不完整，请重试",
                                  detail: "download finished but folder incomplete")
            return
        }
        modelState = .loading(model: model, local: false)
        if model.isSherpa {
            if await loadSherpa(model, folder: folder) { return }
            modelState = .failed(message: "\(model.shortName) 加载失败，请重试",
                                  detail: "sherpa recognizer create failed")
            return
        }
        if model.isHaasStream {
            if await loadHaas(folder: folder) { return }
            modelState = .failed(message: "Haas流式 加载失败，请重试",
                                  detail: "HaasCoreML load failed")
            return
        }
        if model.isKotoba { Self.sanitizeKotobaConfig(folder: folder) }
        do {
            let kit = try await Task.detached(priority: .userInitiated) {
                try await WhisperKit(WhisperKitConfig(
                    model: model.rawValue,
                    modelEndpoint: endpoint.url,
                    modelFolder: folder.path,
                    tokenizerFolder: model.isKotoba ? folder : nil,
                    download: false
                ))
            }.value
            if let cur = loadedModel, let w = whisper, cur != model {
                cachedWhisper = (cur, w)
            }
            whisper = kit
            sherpa = nil; haas = nil; resetHaasLive()
            loadedModel = model
                logEnvironmentChange()
            activeModel = model
            modelState = .ready
            refreshModelSizes()
            startWorkerIfNeeded()
        } catch {
            whisper = nil
            loadedModel = nil
            modelState = .failed(message: Self.friendlyMessage(for: error),
                                  detail: String(describing: error))
        }
    }


    private func resetHaasLive() {
        haasLive = nil
        haasCommittedCount = 0
        streamDraftExpiry?.cancel()
        streamDraft = ""
        clearDraftTranslation()
    }

    /// 加载 Haas 官方 CoreML 流式模型（int8，神经引擎）。
    /// 首次加载 ANE 编译约 30-80 秒，prepare(streaming:) 在加载期完成，
    /// 状态文案已提示；之后走编译缓存约 1-3 秒。
    private func loadHaas(folder: URL) async -> Bool {
        let start = Date()
        do {
            let asr = try await HaasTranscriber.load(
                directory: folder, computeUnits: .cpuAndNeuralEngine)
            try await asr.prepare(streaming: true)
            if let cur = haas { cachedHaas = cur }
            haas = asr
            whisper = nil; sherpa = nil
            resetHaasLive()
            loadedModel = .haasStream
            logEnvironmentChange()
            activeModel = .haasStream
            modelState = .ready
            refreshModelSizes()
            addSystemLog(key: "haas-load-\(Int(start.timeIntervalSince1970))",
                         message: "[Haas流式加载完成，耗时 \(String(format: "%.1f", Date().timeIntervalSince(start)))s，流式支持=\(asr.supportsStreaming)]")
            startWorkerIfNeeded()
            return true
        } catch {
            addSystemLog(key: "haas-load-fail-\(Int(start.timeIntervalSince1970))",
                         message: "[Haas流式加载失败：\(error)]")
            return false
        }
    }

    /// 创建 sherpa-onnx 识别器（Qwen3/SenseVoice/ReazonSpeech，CPU 4 线程）。
    /// SenseVoice 语言按当前设置锁定（日语模式锁 ja，自动则留空自检）。
    private func loadSherpa(_ model: WhisperModel, folder: URL) async -> Bool {
        let senseLang: String
        switch language {
        case .japanese: senseLang = "ja"
        case .chinese: senseLang = "zh"
        case .english: senseLang = "en"
        case .auto: senseLang = ""
        }
        let recognizer = await Task.detached(priority: .userInitiated) {
            () -> SherpaOnnxOfflineRecognizer? in
            switch model {
            case .senseVoice:
                var config = sherpaOnnxOfflineRecognizerConfig(
                    featConfig: sherpaOnnxFeatureConfig(),
                    modelConfig: sherpaOnnxOfflineModelConfig(
                        tokens: folder.appendingPathComponent("tokens.txt").path,
                        numThreads: 4,
                        senseVoice: sherpaOnnxOfflineSenseVoiceModelConfig(
                            model: folder.appendingPathComponent("model.int8.onnx").path,
                            language: senseLang,
                            useInverseTextNormalization: true)))
                return SherpaOnnxOfflineRecognizer(config: &config)
            case .reazon:
                var config = sherpaOnnxOfflineRecognizerConfig(
                    featConfig: sherpaOnnxFeatureConfig(),
                    modelConfig: sherpaOnnxOfflineModelConfig(
                        tokens: folder.appendingPathComponent("tokens.txt").path,
                        transducer: sherpaOnnxOfflineTransducerModelConfig(
                            encoder: folder.appendingPathComponent("encoder-epoch-99-avg-1.int8.onnx").path,
                            decoder: folder.appendingPathComponent("decoder-epoch-99-avg-1.onnx").path,
                            joiner: folder.appendingPathComponent("joiner-epoch-99-avg-1.onnx").path),
                        numThreads: 4))
                return SherpaOnnxOfflineRecognizer(config: &config)
            case .haas:
                // Haas-ja-v1.5 社区 int8：nemo_transducer + featureDim 128
                var config = sherpaOnnxOfflineRecognizerConfig(
                    featConfig: sherpaOnnxFeatureConfig(featureDim: 128),
                    modelConfig: sherpaOnnxOfflineModelConfig(
                        tokens: folder.appendingPathComponent("tokens.txt").path,
                        transducer: sherpaOnnxOfflineTransducerModelConfig(
                            encoder: folder.appendingPathComponent("encoder.int8.onnx").path,
                            decoder: folder.appendingPathComponent("decoder.onnx").path,
                            joiner: folder.appendingPathComponent("joiner.onnx").path),
                        numThreads: 4,
                        modelType: "nemo_transducer"))
                return SherpaOnnxOfflineRecognizer(config: &config)
            default: // qwen3
                var config = sherpaOnnxOfflineRecognizerConfig(
                    featConfig: sherpaOnnxFeatureConfig(),
                    modelConfig: sherpaOnnxOfflineModelConfig(
                        tokens: "",
                        numThreads: 4,
                        qwen3Asr: sherpaOnnxOfflineQwen3ASRModelConfig(
                            convFrontend: folder.appendingPathComponent("conv_frontend.onnx").path,
                            encoder: folder.appendingPathComponent("encoder.int8.onnx").path,
                            decoder: folder.appendingPathComponent("decoder.int8.onnx").path,
                            tokenizer: folder.appendingPathComponent("tokenizer").path)))
                return SherpaOnnxOfflineRecognizer(config: &config)
            }
        }.value
        guard let recognizer else { return false }
        if let cur = loadedModel, let r = sherpa, cur != model {
            cachedSherpa = (cur, r)
        }
        sherpa = recognizer
        whisper = nil; haas = nil; resetHaasLive()
        loadedModel = model
                logEnvironmentChange()
        activeModel = model
        modelState = .ready
        refreshModelSizes()
        startWorkerIfNeeded()
        return true
    }

    /// 仅下载模型到本地（不切换使用）；已下载直接返回目录。
    /// 进度经 modelState.downloading 发布，回调不给字节数时按已知大小估算。
    @discardableResult
    func downloadModel(_ model: WhisperModel, endpoint: DownloadEndpoint) async -> URL? {
        if let local = Self.localModelCheck(for: model).found {
            refreshModelSizes()
            return local
        }
        if case .downloading = modelState { return nil }
        let wasReady = isReady
        modelState = .downloading(model: model, fraction: 0, downloaded: 0, total: 0)
        // kotoba/Qwen3 在自定义仓库，WhisperKit.download 只下官方仓库，手动逐文件下载
        if model.isManualDownload {
            let folder = await downloadManual(model, endpoint: endpoint)
            if folder != nil { refreshModelSizes() }
            modelState = folder != nil ? (wasReady ? .ready : .idle)
                : (wasReady ? .ready
                   : .failed(message: "\(model.shortName) 模型下载失败，请检查网络后重试",
                             detail: "manual download failed"))
            return folder
        }
        do {
            let folder = try await WhisperKit.download(
                variant: model.rawValue,
                downloadBase: Self.downloadBase,
                endpoint: endpoint.url
            ) { [weak self] progress in
                let fraction = min(max(progress.fractionCompleted, 0), 1)
                var done = progress.completedUnitCount
                var total = progress.totalUnitCount
                // 回调常只给百分比、字节数为 0：按已知模型大小估算，绝不显示 0/0
                if total <= 0 {
                    total = Int64(model.approxMB * 1_000_000)
                    done = Int64(Double(total) * fraction)
                }
                Task { @MainActor in
                    guard let self, case .downloading = self.modelState else { return }
                    self.modelState = .downloading(model: model, fraction: fraction,
                                                   downloaded: done, total: total)
                }
            }
            UserDefaults.standard.set(folder.path, forKey: Self.folderKey(model))
            refreshModelSizes()
            // 下载的是非当前模型时恢复就绪状态，不打断正在用的字幕
            modelState = wasReady ? .ready : .idle
            return folder
        } catch {
            modelState = wasReady ? .ready
                : .failed(message: Self.friendlyMessage(for: error),
                          detail: String(describing: error))
            return nil
        }
    }


    /// 自定义仓库模型手动下载：文件清单逐个下到持久目录，
    /// 进度按总字节，已下完整的文件跳过（断点续下）。
    private func downloadManual(_ model: WhisperModel, endpoint: DownloadEndpoint) async -> URL? {
        if model == .kotobaQuantized { return await downloadKotobaQuantized() }
        guard let base = Self.downloadBase else { return nil }
        let folder = base.appendingPathComponent(model.rawValue)
        // (仓库, 仓库内路径, 字节数, 落盘相对路径)
        let repo = "yslinear/kotoba-whisper-v2.2-coreml"
        let prefix = "kotoba-tech_kotoba-whisper-v2.2/"
        var files: [(String, String, Int64, String)] = [
            ("AudioEncoder.mlcomputeplan.json", 3780937),
            ("AudioEncoder.mlmodelc/analytics/coremldata.bin", 243),
            ("AudioEncoder.mlmodelc/coremldata.bin", 409),
            ("AudioEncoder.mlmodelc/metadata.json", 1923),
            ("AudioEncoder.mlmodelc/model.mil", 9747080),
            ("AudioEncoder.mlmodelc/weights/weight.bin", 1273974400),
            ("MelSpectrogram.mlcomputeplan.json", 4000),
            ("MelSpectrogram.mlmodelc/analytics/coremldata.bin", 243),
            ("MelSpectrogram.mlmodelc/coremldata.bin", 390),
            ("MelSpectrogram.mlmodelc/metadata.json", 1949),
            ("MelSpectrogram.mlmodelc/model.mil", 10144),
            ("MelSpectrogram.mlmodelc/weights/weight.bin", 373376),
            ("TextDecoder.mlcomputeplan.json", 18073),
            ("TextDecoder.mlmodelc/analytics/coremldata.bin", 243),
            ("TextDecoder.mlmodelc/coremldata.bin", 654),
            ("TextDecoder.mlmodelc/metadata.json", 4483),
            ("TextDecoder.mlmodelc/model.mil", 65435),
            ("TextDecoder.mlmodelc/weights/weight.bin", 238986036),
        ].map { (repo, prefix + $0.0, Int64($0.1), $0.0) }
        let tokRepo = "kotoba-tech/kotoba-whisper-v2.2"
        files += [
            ("tokenizer.json", 3931381), ("tokenizer_config.json", 282863),
            ("vocab.json", 835528), ("merges.txt", 493869),
            ("special_tokens_map.json", 2186), ("added_tokens.json", 34648),
            ("normalizer.json", 52666), ("generation_config.json", 3898),
            ("config.json", 1499), ("preprocessor_config.json", 340),
        ].map { (tokRepo, $0.0, Int64($0.1), $0.0) }
        if model == .qwen3 {
            let qRepo = "csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25"
            files = [
                ("conv_frontend.onnx", 44148281),
                ("encoder.int8.onnx", 182491662),
                ("decoder.int8.onnx", 755914231),
                ("tokenizer/merges.txt", 1671853),
                ("tokenizer/tokenizer_config.json", 12487),
                ("tokenizer/vocab.json", 2776833),
            ].map { (qRepo, $0.0, Int64($0.1), $0.0) }
        }
        if model == .senseVoice {
            let sRepo = "csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"
            files = [
                ("model.int8.onnx", 239233841),
                ("tokens.txt", 315894),
            ].map { (sRepo, $0.0, Int64($0.1), $0.0) }
        }
        if model == .reazon {
            let rRepo = "DeL-TaiseiOzaki/sherpa-onnx-zipformer-ja-reazonspeech-2024-08-01"
            files = [
                ("encoder-epoch-99-avg-1.int8.onnx", 154670139),
                ("decoder-epoch-99-avg-1.onnx", 11767836),
                ("joiner-epoch-99-avg-1.onnx", 10720115),
                ("tokens.txt", 45754),
            ].map { (rRepo, $0.0, Int64($0.1), $0.0) }
        }
        if model == .haasStream {
            let cRepo = "third-intelligence/Haas-ja-v1.5-CoreML"
            let cPrefix = "Haas-ja-v1.5-int8/"
            files = [
                ("config.json", 916),
                ("decoder.bin", 25019004),
                ("encoder.mlpackage/Data/com.apple.CoreML/model.mlmodel", 4522092),
                ("encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin", 635690510),
                ("encoder.mlpackage/Manifest.json", 617),
                ("mel_filterbank.f32", 131584),
                ("mel_window.f32", 1600),
                ("speaker.mlpackage/Data/com.apple.CoreML/model.mlmodel", 439541),
                ("speaker.mlpackage/Data/com.apple.CoreML/weights/weight.bin", 50800064),
                ("speaker.mlpackage/Manifest.json", 617),
                ("tokenizer.json", 405686),
                ("vocab.json", 23661),
            ].map { (cRepo, cPrefix + $0.0, Int64($0.1), $0.0) }
        }
        if model == .haas {
            let hRepo = "sakurasui/Haas-ja-v1.5-sherpa-onnx-int8"
            files = [
                ("encoder.int8.onnx", 879748302),
                ("decoder.onnx", 15793936),
                ("joiner.onnx", 12158641),
                ("tokens.txt", 28704),
            ].map { (hRepo, $0.0, Int64($0.1), $0.0) }
        }
        let total = files.reduce(Int64(0)) { $0 + $1.2 }
        var done: Int64 = 0
        let fm = FileManager.default
        for (repoName, path, size, rel) in files {
            let dest = folder.appendingPathComponent(rel)
            // 已下完整的文件跳过（断点续下）
            if let attrs = try? fm.attributesOfItem(atPath: dest.path),
               (attrs[.size] as? NSNumber)?.int64Value == size {
                done += size
                continue
            }
            guard let url = URL(string: "\(endpoint.url)/\(repoName)/resolve/main/\(path)") else { return nil }
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                let baseDone = done
                let tmp = try await Self.downloadFile(url) { written in
                    Task { @MainActor in
                        guard case .downloading = self.modelState else { return }
                        let d = baseDone + written
                        self.modelState = .downloading(
                            model: model,
                            fraction: Double(d) / Double(total),
                            downloaded: d, total: total)
                    }
                }
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: tmp, to: dest)
            } catch {
                addSystemLog(key: "manual-dl-fail-\(model.rawValue)-\(rel)",
                             message: "[\(model.shortName) 下载失败 \(rel)：\(error)]")
                return nil
            }
            done += size
            modelState = .downloading(model: model,
                                      fraction: Double(done) / Double(total),
                                      downloaded: done, total: total)
        }
        guard Self.missingComponents(folder, for: model).isEmpty else { return nil }
        UserDefaults.standard.set(folder.path, forKey: Self.folderKey(model))
        return folder
    }


    /// kotoba 量化版：从公开模型仓库 Release 下载 zip 并解压到模型目录。
    /// （App 所在仓库为私有，Release 资产匿名下不了，故模型单独放公开仓库，
    /// Apache-2.0 权重转换产物，仓库 README 有出处与许可说明）
    private func downloadKotobaQuantized() async -> URL? {
        guard let base = Self.downloadBase else { return nil }
        let folder = base.appendingPathComponent(WhisperModel.kotobaQuantized.rawValue)
        let url = URL(string: "https://github.com/sainuoatm/kotoba-whisper-quantized-coreml/releases/download/v1/kotoba-whisper-quantized.zip")!
        let total = Int64(WhisperModel.kotobaQuantized.approxMB * 1_000_000)
        do {
            let zip = try await Self.downloadFile(url) { written in
                Task { @MainActor in
                    guard case .downloading = self.modelState else { return }
                    self.modelState = .downloading(
                        model: .kotobaQuantized,
                        fraction: min(Double(written) / Double(total), 0.99),
                        downloaded: written, total: total)
                }
            }
            defer { try? FileManager.default.removeItem(at: zip) }
            try Self.unzip(zip, to: folder, stripTopFolder: "kotoba-whisper-quantized")
        } catch {
            addSystemLog(key: "kotoba-quantized-dl-fail",
                         message: "[kotoba 量化版下载/解压失败：\(error)]")
            return nil
        }
        guard Self.missingComponents(folder, for: .kotobaQuantized).isEmpty else {
            addSystemLog(key: "kotoba-quantized-incomplete",
                         message: "[kotoba 量化版解压后组件不完整]")
            return nil
        }
        UserDefaults.standard.set(folder.path, forKey: Self.folderKey(.kotobaQuantized))
        return folder
    }

    /// 最小 zip 解压（stored/deflate，Compression 框架 inflate），
    /// 不引入第三方依赖。拒绝路径穿越条目。
    private nonisolated static func unzip(_ zipURL: URL, to dest: URL,
                                          stripTopFolder: String) throws {
        let data = try Data(contentsOf: zipURL, options: .mappedIfSafe)
        func u16(_ off: Int) -> Int {
            Int(data[off]) | Int(data[off + 1]) << 8
        }
        func u32(_ off: Int) -> Int {
            Int(data[off]) | Int(data[off + 1]) << 8
                | Int(data[off + 2]) << 16 | Int(data[off + 3]) << 24
        }
        // 找 End of Central Directory
        var eocd = -1
        var i = data.count - 22
        while i >= 0 {
            if u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw NSError(domain: "unzip", code: 1) }
        let count = u16(eocd + 10)
        var cd = u32(eocd + 16)
        let fm = FileManager.default
        for _ in 0..<count {
            guard cd + 46 <= data.count, u32(cd) == 0x02014b50 else {
                throw NSError(domain: "unzip", code: 2)
            }
            let method = u16(cd + 10)
            let compSize = u32(cd + 20)
            let uncompSize = u32(cd + 24)
            let nameLen = u16(cd + 28)
            let extraLen = u16(cd + 30)
            let commentLen = u16(cd + 32)
            let localOff = u32(cd + 42)
            let name = String(decoding: data[(cd + 46)..<(cd + 46 + nameLen)],
                              as: UTF8.self)
            cd += 46 + nameLen + extraLen + commentLen
            if name.hasSuffix("/") { continue }
            var rel = name
            if rel.hasPrefix(stripTopFolder + "/") {
                rel = String(rel.dropFirst(stripTopFolder.count + 1))
            }
            guard !rel.isEmpty, !rel.split(separator: "/").contains("..") else {
                throw NSError(domain: "unzip", code: 3)
            }
            // 本地头定位数据区
            guard localOff + 30 <= data.count, u32(localOff) == 0x04034b50 else {
                throw NSError(domain: "unzip", code: 4)
            }
            let dataStart = localOff + 30 + u16(localOff + 26) + u16(localOff + 28)
            guard dataStart + compSize <= data.count else {
                throw NSError(domain: "unzip", code: 5)
            }
            let payload = data[dataStart..<(dataStart + compSize)]
            let out: Data
            if method == 0 {
                out = Data(payload)
            } else if method == 8 {
                var dst = Data(count: uncompSize)
                let written = dst.withUnsafeMutableBytes { dstBuf in
                    payload.withUnsafeBytes { srcBuf in
                        compression_decode_buffer(
                            dstBuf.bindMemory(to: UInt8.self).baseAddress!,
                            uncompSize,
                            srcBuf.bindMemory(to: UInt8.self).baseAddress!,
                            compSize, nil, COMPRESSION_ZLIB)
                    }
                }
                guard written == uncompSize else {
                    throw NSError(domain: "unzip", code: 6)
                }
                out = dst
            } else {
                throw NSError(domain: "unzip", code: 7)
            }
            let target = dest.appendingPathComponent(rel)
            try fm.createDirectory(at: target.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try out.write(to: target)
        }
    }

    /// 单文件下载（带已写字节回调），返回临时文件 URL
    private nonisolated static func downloadFile(
        _ url: URL, onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            let delegate = FileDownloadDelegate(onProgress: onProgress) { result in
                cont.resume(with: result)
            }
            let session = URLSession(configuration: .default, delegate: delegate,
                                     delegateQueue: nil)
            delegate.session = session
            session.downloadTask(with: url).resume()
        }
    }

    /// 刷新各模型本地占用（设置页模型管理用）
    func refreshModelSizes() {
        var sizes: [WhisperModel: Int64] = [:]
        for model in WhisperModel.allCases {
            if let folder = Self.localModelCheck(for: model).found {
                sizes[model] = Self.directorySize(folder)
            }
        }
        modelSizes = sizes
    }

    /// 删除已下载模型释放空间。使用中的模型不删（先切换到别的模型）。
    /// 返回删除释放的字节数；使用中/未下载返回 nil。
    @discardableResult
    func deleteModel(_ model: WhisperModel) -> Int64? {
        guard model != activeModel, model != loadedModel else { return nil }
        guard let folder = Self.localModelCheck(for: model).found else { return nil }
        let size = Self.directorySize(folder)
        try? FileManager.default.removeItem(at: folder)
        UserDefaults.standard.removeObject(forKey: Self.folderKey(model))
        refreshModelSizes()
        return size
    }

    private nonisolated static func folderKey(_ model: WhisperModel) -> String {
        "modelFolder.\(model.rawValue)"
    }

    private nonisolated static func requiredComponents(for model: WhisperModel) -> [String] {
        switch model {
        case .qwen3:
            return ["conv_frontend.onnx", "encoder.int8.onnx", "decoder.int8.onnx",
                    "tokenizer/vocab.json", "tokenizer/merges.txt",
                    "tokenizer/tokenizer_config.json"]
        case .senseVoice:
            return ["model.int8.onnx", "tokens.txt"]
        case .reazon:
            return ["encoder-epoch-99-avg-1.int8.onnx",
                    "decoder-epoch-99-avg-1.onnx",
                    "joiner-epoch-99-avg-1.onnx", "tokens.txt"]
        case .haas:
            return ["encoder.int8.onnx", "decoder.onnx", "joiner.onnx", "tokens.txt"]
        case .haasStream:
            return ["config.json", "decoder.bin", "tokenizer.json", "vocab.json",
                    "mel_filterbank.f32", "mel_window.f32",
                    "encoder.mlpackage/Manifest.json",
                    "encoder.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                    "encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                    "speaker.mlpackage/Manifest.json",
                    "speaker.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                    "speaker.mlpackage/Data/com.apple.CoreML/weights/weight.bin"]
        default:
            return ["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc",
                    "TextDecoder.mlmodelc"]
        }
    }

    /// 目录缺哪些组件（空=完整）
    private nonisolated static func missingComponents(_ url: URL, for model: WhisperModel) -> [String] {
        let fm = FileManager.default
        return requiredComponents(for: model).filter {
            !fm.fileExists(atPath: url.appendingPathComponent($0).path)
        }
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in en {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    /// 查找本地已下载模型：记录路径 → 持久下载目录 → 各容器 huggingface
    /// 目录递归找同名变体目录（WhisperKit 默认下到
    /// Caches/huggingface/hub/models--argmaxinc--whisperkit-coreml/snapshots/<hash>/<variant>，
    /// 旧检查只扫 huggingface/models 固定路径，扫不到误判未下载导致重复下载）。
    /// 返回找到的完整目录与检查详情（供调试日志）。
    private nonisolated static func localModelCheck(for model: WhisperModel) -> (found: URL?, detail: String) {
        let fm = FileManager.default
        var notes: [String] = []
        func consider(_ url: URL, _ origin: String) -> URL? {
            guard fm.fileExists(atPath: url.path) else { return nil }
            let missing = missingComponents(url, for: model)
            if missing.isEmpty {
                UserDefaults.standard.set(url.path, forKey: folderKey(model))
                notes.append("\(origin) 完整：\(url.path)")
                return url
            }
            notes.append("\(origin) 缺 \(missing.joined(separator: ","))：\(url.path)")
            return nil
        }
        if let path = UserDefaults.standard.string(forKey: folderKey(model)),
           let hit = consider(URL(fileURLWithPath: path), "记录路径") {
            return (hit, notes.joined(separator: "；"))
        }
        let bases: [URL] = [downloadBase,
                            fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
                            fm.urls(for: .documentDirectory, in: .userDomainMask).first,
                            fm.urls(for: .cachesDirectory, in: .userDomainMask).first]
            .compactMap { $0 }
        for base in bases {
            // 递归找名为变体名的目录（深度有限，huggingface 布局约 5 层）
            let roots = [base, base.appendingPathComponent("huggingface")]
            for root in roots {
                guard let en = fm.enumerator(at: root,
                                             includingPropertiesForKeys: [.isDirectoryKey],
                                             options: [.skipsHiddenFiles]) else { continue }
                for case let item as URL in en {
                    let depth = item.pathComponents.count - root.pathComponents.count
                    if depth > 6 { en.skipDescendants(); continue }
                    guard item.lastPathComponent == model.rawValue else { continue }
                    if let hit = consider(item, "扫描") {
                        return (hit, notes.joined(separator: "；"))
                    }
                    en.skipDescendants()
                }
            }
        }
        if notes.isEmpty { notes.append("未找到本地目录") }
        return (nil, notes.joined(separator: "；"))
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
        lastTapPCMWall = Date()
        if receivedSamples == 0 {
            logCapture(key: "pcm-first",
                       message: "[音频捕获正常：已收到 PCM 采样，实时识别工作]")
        }
        receivedSamples += samples.count
        lock.lock()
        if buffer.isEmpty {
            // 缓冲为空时，新采样近似对应当前播放位置
            bufferStartVideoTime = videoTimeProvider()
        }
        buffer.append(contentsOf: samples)
        if buffer.count > sampleRate * 30 {
            let drop = buffer.count - sampleRate * 30
            buffer.removeFirst(drop)
            if let start = bufferStartVideoTime {
                bufferStartVideoTime = start + Double(drop) / Double(sampleRate)
            }
        }
        lock.unlock()
    }

    /// 分片管线喂实时：带明确视频时间入缓冲（与 tap 同一缓冲/管线）。
    /// 不连续（seek）时清缓冲与流式会话，从新位置重建。
    private func enqueueSegmentAudio(_ samples: [Float], startVideoTime: Double) {
        lock.lock()
        let expected = bufferStartVideoTime.map {
            $0 + Double(buffer.count) / Double(sampleRate)
        }
        if let expected, abs(expected - startVideoTime) > 1.0 {
            buffer.removeAll()
            bufferStartVideoTime = startVideoTime
            lock.unlock()
            resetHaasLive()
            haasFedSamples = 0
            lock.lock()
        } else if buffer.isEmpty {
            bufferStartVideoTime = startVideoTime
        }
        buffer.append(contentsOf: samples)
        if buffer.count > sampleRate * 30 {
            let drop = buffer.count - sampleRate * 30
            buffer.removeFirst(drop)
            if let start = bufferStartVideoTime {
                bufferStartVideoTime = start + Double(drop) / Double(sampleRate)
            }
        }
        lock.unlock()
    }

    func reset() {
        receivedSamples = 0
        lastTapPCMWall = nil
        hlsFedUntil = nil
        lock.lock(); buffer.removeAll(); lock.unlock()
        bufferStartVideoTime = nil
        lastRealtimeText = nil
        lastPrefetchText = nil
        lastPrefetchAccepted = nil
        lastRealtimeAccepted = nil
        realtimeDupStreak = 0
        lines = []
        pending = []
        timeline = []
        shownTimelineId = nil
        heldRealtime = nil
        heldPrefetch = nil
        resetHaasLive()
        // 不取消预识别循环：seek/load 紧接着会 startPrefetch 更新目标位置，
        // 正在读取的段读完后按 epoch 丢弃结果即可（取消会让 Reader/导出
        // 报 -11838 操作已停止，并被误记为预识别不可用）
    }

    /// 播放/seek 后调用：从 from 处提前识别 prefetchAhead 秒。
    /// 同一视频重复触发（续播 seek、手动 seek、设置变更）只更新目标位置，
    /// 不取消正在读取的段；换视频才取消旧循环。
    func startPrefetch(asset: AVURLAsset, from: Double,
                       headers: [String: String] = [:],
                       force: Bool = false) {
        prefetchAsset = asset
        prefetchURL = asset.url
        // AVURLAsset 没有公开 options 属性，请求头由播放器显式传入
        prefetchOptions = headers.isEmpty
            ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        prefetchHeaders = headers
        // Emby/Jellyfin 转码 HLS 识别：/videos/{id}/master.m3u8 且
        // 带 PlaySessionId/api_key（见 prefetchAheadCap 说明）
        let urlLower = asset.url.absoluteString.lowercased()
        let isMediaServerHLS = HLSAudioSource.isHLS(asset.url)
            && urlLower.contains("/videos/")
            && (urlLower.contains("playsessionid=") || urlLower.contains("api_key="))
        prefetchAheadCap = isMediaServerHLS ? 24 : nil
        if isMediaServerHLS {
            addSystemLog(key: "prefetch-emby-cap",
                         message: "[预识别提前量钳制：检测到媒体服务器转码 HLS，提前量上限 24s，避免抢跑未来分片拽走转码任务饿死播放器]")
        }
        let sameVideo = lastPrefetchURLString == asset.url.absoluteString
        if !sameVideo {
            lastPrefetchURLString = asset.url.absoluteString
            systemLogKeys.removeAll()
            // HLS 走分片下载管线（同时解决预识别与实时捕获）；
            // 非 HLS 保持 AVAssetReader 原路径
            hlsSource = HLSAudioSource.isHLS(asset.url)
                ? HLSAudioSource(url: asset.url, headers: headers) : nil
            hlsPipelineActive = false
        }
        // 同一视频、同一位置的重复触发（load+续播 seek 等连发）直接忽略：
        // 旧实现每次都清空 timeline 并自增 epoch，正在识别的结果被 epoch
        // 丢弃、已入队字幕被清掉，慢模型（kotoba）永远追不上、永不上屏
        // 重播/seek 回开头时不能走这条忽略：上一轮已到片尾
        // （prefetchFinished）或失败、或 reset() 已清时间线时，
        // 必须重新触发并清状态，否则全程退回实时（真机日志：
        // 重播报「已到片尾」后预识别再没起来）
        if !force, sameVideo, prefetchLoopRunning, abs(from - prefetchFrom) < 1.5,
           coveredUntil > from, !prefetchFinished, !prefetchFailed,
           !timeline.isEmpty {
            prefetchTriggerCount += 1
            addSystemLog(key: "prefetch-dup-trigger-\(prefetchTriggerCount)",
                         message: "[预识别重复触发已忽略：from=\(String(format: "%.1f", from))s 已覆盖到 \(String(format: "%.1f", coveredUntil))s，不清时间线]")
            return
        }
        prefetchFrom = from
        lastPrefetchText = nil
        lastPrefetchAccepted = nil
        coveredUntil = from
        prefetchFailed = false
        prefetchFinished = false
        timeline = []
        shownTimelineId = nil
        heldPrefetch = nil
        loggedTimelineIds.removeAll()
        cacheHitStreak = 0
        prefetchWarmupPending = true
        prefetchEpoch += 1
        prefetchTriggerCount += 1
        let trigger = prefetchTriggerCount
        // seek/重播快速重建：先把缓存段同步载入时间线，当前句立刻
        // 可上屏、译文一并就绪，不等预识别循环逐段推进
        if prefetchEnabled { preloadCachedTimeline(from: from) }
        guard prefetchEnabled else {
            addSystemLog(key: "prefetch-trigger-\(trigger)",
                         message: "[预识别未触发：设置开关关闭（from=\(String(format: "%.1f", from))s）]")
            return
        }
        if sameVideo, prefetchLoopRunning {
            // 单循环已在跑：只更新目标位置，正在读的段读完后按 epoch 丢弃，
            // 绝不 cancel（取消正是 -11838/CancellationError 的来源）
            addSystemLog(key: "prefetch-trigger-\(trigger)",
                         message: "[预识别已更新目标#\(trigger)：from=\(String(format: "%.1f", from))s 提前量=\(Int(effectivePrefetchAhead))s(自适应)（单循环继续，不取消正在读取的段）]")
            return
        }
        if prefetchLoopRunning {
            // 换视频：旧循环必须停；旧循环靠 loopId 识别自己已过期，
            // 其取消错误不会被记为失败、不会污染新视频状态
            prefetchTask?.cancel()
        }
        prefetchLoopId += 1
        let loopId = prefetchLoopId
        prefetchLoopRunning = true
        // 触发即记日志，绝不静默：后续启用/失败/等待原因都会再记
        addSystemLog(key: "prefetch-trigger-\(trigger)",
                     message: "[预识别已触发#\(trigger)：from=\(String(format: "%.1f", from))s 提前量=\(Int(effectivePrefetchAhead))s(自适应) 窗口=\(String(format: "%.0f", effectiveWindowSeconds))s 模型=\(loadedModel?.shortName ?? "未加载") 模型就绪=\(isReady) 字幕开=\(enabled) url=\(asset.url.lastPathComponent)]")
        // 独立非结构化任务存放在引擎里，不随 SwiftUI 视图生命周期取消；
        // 模型未就绪时循环内等待，不取消后重触发
        prefetchTask = Task.detached(priority: .utility) { [weak self] in
            await self?.prefetchLoop(loopId: loopId)
        }
    }

    /// 设置里重新打开预识别时，从当前播放位置恢复
    func resumePrefetchIfNeeded() {
        guard prefetchEnabled, !prefetchLoopRunning else { return }
        guard let asset = prefetchAsset else {
            addSystemLog(key: "prefetch-resume-no-asset",
                         message: "[预识别未恢复：尚无播放资产（还没播放过视频）]")
            return
        }
        let headers = prefetchOptions["AVURLAssetHTTPHeaderFieldsKey"] as? [String: String] ?? [:]
        startPrefetch(asset: asset, from: videoTimeProvider(), headers: headers)
    }

    // MARK: - 字幕缓存（预识别结果持久化，重播/seek 命中直接上屏）

    /// 把 from 起自适应提前量内的缓存段载入时间线（seek 秒上屏）
    private func preloadCachedTimeline(from: Double) {
        guard captionCacheEnabled, let url = prefetchURL,
              let model = cacheModel else { return }
        let segStart = CaptionCacheStore.segmentStart(for: from)
        let cached = CaptionCacheStore.shared.segments(
            url: url, model: model.rawValue, language: language.rawValue,
            from: segStart, to: from + effectivePrefetchAhead)
        guard !cached.isEmpty else { return }
        var count = 0
        for segment in cached { count += insertCachedSegment(segment) }
        addSystemLog(
            key: "caption-cache-preload-\(prefetchTriggerCount)",
            message: "[字幕缓存命中：预载 \(cached.count) 段/\(count) 句（模型=\(model.shortName)，含译文直接上屏）]")
    }

    /// 缓存段入时间线，返回新增句数（与已有条目去重/变体合并）
    @discardableResult
    private func insertCachedSegment(_ segment: CachedCaptionSegment) -> Int {
        var added = 0
        for caption in segment.captions {
            if let idx = timeline.firstIndex(where: {
                abs($0.start - caption.start) < 0.01
                    && $0.original == caption.original
            }) {
                // 已有条目缺译文而缓存有：补上
                if timeline[idx].translated == nil,
                   let translated = caption.translated {
                    timeline[idx].translated = translated
                    timeline[idx].translatedSource = caption.translatedSource
                }
                continue
            }
            let entry = TimedCaption(
                start: caption.start,
                end: min(caption.end, caption.start + Self.sentenceDisplayCap(caption.original)),
                original: caption.original, translated: caption.translated,
                translatedSource: caption.translatedSource,
                inferSeconds: caption.inferSeconds,
                contextUsed: caption.contextUsed,
                windowStart: caption.windowStart)
            if resolveTimelineVariant(entry) == nil {
                timeline.append(entry)
                added += 1
            }
        }
        timeline.sort { $0.start < $1.start }
        return added
    }

    /// 识别完一段后快照入缓存（含跨段合并条目，靠入队去重防重复）。
    /// 低质量标记：碎片未决，或有声（RMS 高）却无字幕——这类段在
    /// 提前量充足时自动重识别覆盖，临近播放则先用缓存防断档。
    private func saveSegmentToCache(segStart: Double, segSeconds: Double,
                                    rms: Float, isFinal: Bool,
                                    forceLowQuality: Bool = false) {
        guard captionCacheEnabled, let url = prefetchURL,
              let model = cacheModel else { return }
        let segEnd = segStart + CaptionCacheStore.segmentSeconds
        let captions = timeline
            .filter { $0.start >= segStart - CaptionCacheStore.segmentSeconds
                && $0.start < segEnd }
            .map { CachedCaption(
                start: $0.start, end: $0.end, original: $0.original,
                translated: $0.translated,
                translatedSource: $0.translatedSource,
                inferSeconds: $0.inferSeconds, contextUsed: $0.contextUsed,
                windowStart: $0.windowStart) }
        let inSegment = captions.filter { $0.start >= segStart }
        let heldInSegment = heldPrefetch.map {
            $0.start >= segStart - CaptionCacheStore.segmentSeconds
                && $0.start < segEnd
        } ?? false
        let lowQuality = forceLowQuality || heldInSegment
            || (inSegment.isEmpty && rms > 0.02 && segSeconds >= 5)
        CaptionCacheStore.shared.saveSegment(
            url: url, model: model.rawValue, language: language.rawValue,
            segment: CachedCaptionSegment(
                segmentStart: segStart, captions: captions,
                lowQuality: lowQuality, isFinal: isFinal,
                updatedAt: Date().timeIntervalSince1970))
    }

    /// 清除当前视频字幕缓存（全部模型/语言）并从当前位置重新预识别
    @discardableResult
    func clearCurrentVideoCaptionCache() -> Bool {
        guard let url = prefetchURL, let asset = prefetchAsset else {
            return false
        }
        CaptionCacheStore.shared.clearVideo(url: url)
        addSystemLog(key: "caption-cache-clear-\(Int(Date().timeIntervalSince1970))",
                     message: "[已清除当前视频字幕缓存，重新预识别]")
        let headers = prefetchOptions["AVURLAssetHTTPHeaderFieldsKey"]
            as? [String: String] ?? [:]
        startPrefetch(asset: asset, from: videoTimeProvider(),
                      headers: headers, force: true)
        return true
    }

    /// 重新识别当前段：删该段缓存（低质量段手动覆盖），其余段保留，
    /// 时间线按缓存重建后优先重识别这一段
    @discardableResult
    func reRecognizeCurrentSegment() -> Bool {
        guard let url = prefetchURL, let asset = prefetchAsset else {
            return false
        }
        let segStart = CaptionCacheStore.segmentStart(
            for: videoTimeProvider())
        if captionCacheEnabled, let model = cacheModel {
            CaptionCacheStore.shared.removeSegment(
                url: url, model: model.rawValue,
                language: language.rawValue, segmentStart: segStart)
        }
        addSystemLog(key: "caption-cache-redo-\(Int(segStart))-\(Int(Date().timeIntervalSince1970))",
                     message: "[重新识别当前段 \(Int(segStart))-\(Int(segStart + 10))s]")
        let headers = prefetchOptions["AVURLAssetHTTPHeaderFieldsKey"]
            as? [String: String] ?? [:]
        startPrefetch(asset: asset, from: segStart,
                      headers: headers, force: true)
        return true
    }

    func clearAllCaptionCache() {
        CaptionCacheStore.shared.clearAll()
        addSystemLog(key: "caption-cache-clear-all-\(Int(Date().timeIntervalSince1970))",
                     message: "[已清除全部字幕缓存]")
    }

    func captionCacheBytes() -> Int64 {
        CaptionCacheStore.shared.totalBytes()
    }

    /// Haas 预识别动态窗口（以 10 秒缓存段为单位）：
    /// 窗口随缓存/预取领先量缩放——领先播放多少秒，窗口就拉到
    /// 约多少秒（10 秒网格对齐），不是固定 30 秒。领先越多，
    /// 一次 LiveSession 连续解码越长，上下文越完整；识别完再
    /// 断句分配时间戳。两道收紧：①按推理速度 EMA 估算，
    /// 预计推理时长不得吃掉领先量（留 5 秒缓冲），慢就缩小；
    /// ②不越过已有可用缓存段（不重复识别/覆盖好缓存），
    /// 也不跑出预识别目标太远。安全上限 90 秒（内存/seek 浪费）。
    /// 缓存仍按 10 秒段落盘，旧缓存格式完全兼容。
    private func dynamicHaasBatchSegments(segStart: Double,
                                          nowPlaying: Double,
                                          target: Double,
                                          cacheStreak: Int,
                                          url: URL) -> Int {
        guard loadedModel == .haasStream else { return 1 }
        let lead = max(segStart - nowPlaying, 0)
        var desired = max(1, Int(lead / CaptionCacheStore.segmentSeconds))
        // 刚连着命中多段缓存说明缓存进度跑在前面，窗口再放一档
        if cacheStreak >= 3 { desired += 1 }
        // 推理速度收紧：预计推理 <= 领先量-5（至少容一档 10 秒）
        let ratio = prefetchInferRatioEMA ?? 0.35
        while desired > 1,
              Double(desired) * CaptionCacheStore.segmentSeconds * ratio
                > max(lead - 5, CaptionCacheStore.segmentSeconds) {
            desired -= 1
        }
        // 不跑出目标太远（允许越过目标一档，与音频预取一致）
        let maxByTarget = max(1, Int(((target + CaptionCacheStore.segmentSeconds
            - segStart) / CaptionCacheStore.segmentSeconds).rounded(.up)))
        // 上限 20 秒：再大 phrase 跨度太粗、断句时间分配失真，上屏不流畅
        desired = min(desired, maxByTarget, 2)
        // 不越过已有可用缓存段：低质量且提前量充足的段可一并重识别
        if captionCacheEnabled, let model = cacheModel, desired > 1 {
            for i in 1..<desired {
                let start = segStart + Double(i)
                    * CaptionCacheStore.segmentSeconds
                if let cached = CaptionCacheStore.shared.segment(
                    url: url, model: model.rawValue,
                    language: language.rawValue, segmentStart: start),
                   !(cached.lowQuality && start > nowPlaying + 20) {
                    desired = i
                    break
                }
            }
        }
        return max(desired, 1)
    }

    /// 翻译前文上下文：本句之前最近两句原文（时间线优先，
    /// 实时句用调试日志顺序），供 DeepL context 参数参考，
    /// 帮助代词/省略/专名连贯；本句本身不进上下文。
    func translationContext(for id: UUID,
                            original: String? = nil) -> String? {
        var previous: [String] = []
        // 显示行 id 与时间线条目 id 不同，按原文兜底定位
        let timelineIdx = timeline.firstIndex(where: { $0.id == id })
            ?? original.flatMap { text in
                timeline.lastIndex(where: { $0.original == text })
            }
        if let idx = timelineIdx {
            previous = timeline[..<idx].suffix(2).map(\.original)
        } else if let idx = debugLog.firstIndex(where: { $0.id == id }) {
            previous = debugLog[..<idx]
                .filter { $0.source != "系统" }
                .suffix(2).map(\.original)
        }
        let joined = previous.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }
        return String(joined.suffix(120))
    }

    /// 预识别单循环：同一视频只有一个循环在跑。
    /// seek/重复触发只更新 prefetchFrom/coveredUntil 并自增 epoch，
    /// 正在读取的段不取消、读完按 epoch 丢弃结果后跳到新目标；
    /// 换视频时 loopId 过期，旧循环的取消错误不记失败、不污染状态。
    private func prefetchLoop(loopId: Int) async {
        defer {
            if loopId == prefetchLoopId {
                prefetchLoopRunning = false
                prefetchTask = nil
            }
        }
        var segmentRetries = 0
        // 下一段音频并行预取：识别当前段时后台取下一段音频，
        // 识别（单模型实例）仍串行，取音频与识别重叠省等待
        var nextAudio: (segStart: Double, segEnd: Double, epoch: Int,
                        task: Task<([Float], String), Error>)?
        while loopId == prefetchLoopId, !Task.isCancelled {
            // 开关关/已失败/已到片尾时不退出循环：seek 或重新打开开关后
            // startPrefetch 会重置状态并更新 epoch，循环自动恢复
            guard prefetchEnabled, enabled, !prefetchFailed, !prefetchFinished,
                  prefetchURL != nil else {
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            // 落后播放位置太多（慢模型推理跟不上步进）就跳到当前播放处：
            // 过期音频识别出来也已过上屏时间，只会越追越远、永无字幕
            let nowPlaying = videoTimeProvider()
            if coveredUntil < nowPlaying - 10 {
                logTimelineDecision("预识别落后播放 \(String(format: "%.0f", nowPlaying - coveredUntil))s，跳过过期段 \(String(format: "%.0f", coveredUntil))→\(String(format: "%.0f", nowPlaying))s 追赶")
                coveredUntil = nowPlaying
                prefetchFrom = nowPlaying
                prefetchWarmupPending = true
            }
            let target = videoTimeProvider() + effectivePrefetchAhead
            if coveredUntil >= target {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            // 段对齐 10 秒网格（缓存键）：seek 到 55s 从 50s 段开始，
            // 重播/seek 回同一位置必然命中同一缓存段
            let segStart = CaptionCacheStore.segmentStart(for: coveredUntil)
            let segEnd = segStart + CaptionCacheStore.segmentSeconds
            let epoch = prefetchEpoch
            if segEnd < nowPlaying - Self.captionGraceSeconds {
                coveredUntil = segEnd
                continue
            }
            // 字幕缓存命中：直接入时间线跳过取音频+识别（模型未就绪
            // 也能先上屏）。低质量段在提前量充足（>20s）时不命中，
            // 自动重识别覆盖；临近播放先用缓存防断档。
            if captionCacheEnabled, let url = prefetchURL,
               let model = cacheModel,
               let cached = CaptionCacheStore.shared.segment(
                url: url, model: model.rawValue,
                language: language.rawValue, segmentStart: segStart) {
                if cached.lowQuality, segStart > nowPlaying + 20 {
                    logTimelineDecision("缓存段 \(Int(segStart))s 质量低且提前量充足，重识别覆盖")
                } else {
                    insertCachedSegment(cached)
                    coveredUntil = segEnd
                    cacheHitStreak += 1
                    // 缓存连中说明领先已成立，不必再降窗热身
                    if cacheHitStreak >= 2 { prefetchWarmupPending = false }
                    if cached.isFinal { prefetchFinished = true }
                    continue
                }
            }
            guard isReady else {
                // 模型未就绪就等，不取消后重触发（旧实现等待中被新触发取消）
                addSystemLog(key: "prefetch-wait-\(loopId)",
                             message: "[预识别等待中：模型未就绪，就绪后自动开始]")
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            let streakAtMiss = cacheHitStreak
            cacheHitStreak = 0
            do {
                guard let url = prefetchURL else {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                // 动态窗口：Haas 按领先量拉大（见 dynamicHaasBatchSegments），
                // 其它模型保持 10 秒段。batchEnd 为本次识别范围，
                // 缓存仍逐 10 秒段落盘。
                // seek 到未缓存位置：先降回默认窗口热身（领先不足时），
                // 本段识别完即解除，之后随领先量动态拉大
                let warmupActive = prefetchWarmupPending
                    && loadedModel == .haasStream
                    && segStart - nowPlaying < 20 && streakAtMiss < 2
                let batchSegments = warmupActive ? 1
                    : dynamicHaasBatchSegments(
                        segStart: segStart, nowPlaying: nowPlaying,
                        target: target, cacheStreak: streakAtMiss, url: url)
                if warmupActive {
                    logTimelineDecision("Haas seek降窗热身：默认窗口 \(String(format: "%.0f", effectiveWindowSeconds))s @\(String(format: "%.0f", segStart))s（未缓存落点，领先后再拉大）")
                }
                let batchEnd = segStart + Double(batchSegments)
                    * CaptionCacheStore.segmentSeconds
                if loadedModel == .haasStream {
                    lastHaasBatchSeconds = batchEnd - segStart
                    logTimelineDecision("Haas动态窗口 \(Int(batchEnd - segStart))s（领先 \(Int(max(segStart - nowPlaying, 0)))s，推理比 \(String(format: "%.2f", prefetchInferRatioEMA ?? -1))，缓存连中 \(streakAtMiss) 段）@\(String(format: "%.0f", segStart))s")
                }
                addSystemLog(key: "prefetch-reading-\(loopId)-\(epoch)",
                             message: "[预识别读取中：\(String(format: "%.1f", segStart))-\(String(format: "%.1f", batchEnd))s 音频]")
                let fetchAudio: @Sendable (Double, Double) async throws
                    -> ([Float], String) = { [hlsSource, prefetchOptions] from, to in
                    if let hlsSource {
                        let samples = try await hlsSource.fetchSamples(
                            from: from, to: to)
                        return (samples, "HLS 分片管线（m3u8 解析+分片下载+AES-128 解密+AAC 解码）")
                    }
                    return try await Self.readAudio(
                        url: url, options: prefetchOptions, from: from, to: to)
                }
                let (samples, path): ([Float], String)
                if let pendingAudio = nextAudio,
                   pendingAudio.segStart == segStart,
                   pendingAudio.segEnd >= batchEnd,
                   pendingAudio.epoch == epoch {
                    nextAudio = nil
                    let (fetched, fetchedPath) =
                        try await pendingAudio.task.value
                    // 预取范围可能比本次动态窗口大：截到本次窗口
                    let wanted = Int((batchEnd - segStart)
                        * Double(sampleRate))
                    samples = fetched.count > wanted
                        ? Array(fetched.prefix(wanted)) : fetched
                    path = fetchedPath
                } else {
                    nextAudio?.task.cancel()
                    nextAudio = nil
                    (samples, path) = try await fetchAudio(segStart, batchEnd)
                }
                if hlsSource != nil { hlsPipelineActive = true }
                // 读取期间 seek/换视频：结果丢弃，coveredUntil 已被新触发
                // 设为新目标，下一轮从新位置读；不把取消/过期记为失败
                guard loopId == prefetchLoopId, epoch == prefetchEpoch else { continue }
                segmentRetries = 0
                addSystemLog(key: "prefetch-path-\(loopId)",
                             message: "[预识别已启用：\(path)]")
                if samples.count < sampleRate / 2 {
                    // 已到片尾：空段也入缓存（final），重播不再探尾
                    saveSegmentToCache(segStart: segStart, segSeconds: 0,
                                       rms: 0, isFinal: true)
                    prefetchFinished = true
                    continue
                }
                let segSeconds = Double(samples.count) / Double(sampleRate)
                // 并行预取下一批音频（缓存命中段不取；不跑太远），
                // 与本批识别重叠；下一批窗口随领先量还会变大，
                // 预取范围按本批+2 段估，届时截取使用；
                // seek 后 epoch 不符自动丢弃
                let nextStart = batchEnd
                let nextCached = captionCacheEnabled && cacheModel != nil
                    && CaptionCacheStore.shared.segment(
                        url: url, model: cacheModel!.rawValue,
                        language: language.rawValue,
                        segmentStart: nextStart) != nil
                let batchSeconds = batchEnd - segStart
                if !nextCached, segSeconds >= batchSeconds - 1,
                   nextStart < target + 10 {
                    let prefetchEnd = nextStart + Double(batchSegments + 2)
                        * CaptionCacheStore.segmentSeconds
                    nextAudio = (nextStart, prefetchEnd, epoch,
                                 Task.detached(priority: .utility) {
                        try await fetchAudio(nextStart, prefetchEnd)
                    })
                }
                var segmentSkippedExpired = false
                // 未量化 kotoba/Qwen3 推理慢（kotoba 未量化编码器每窗约 7-8s；
                // kotoba 量化版编码器已压缩，按快模型小窗口走）：
                // Whisper 编码器固定 30s mel，4s 窗与 10s 整段单次成本相近，
                // 故慢模型整段（10s）一次识别、不重叠步进，调用数降到 1/5，
                // 才能跟上播放；快模型保持 4s 窗/2s 步进的细粒度时间戳
                let slowModel = isSlowModel
                // 慢模型窗口即段长（手动可调，默认设置 4s 时建议调到 10s 整段）
                // Haas流式：整批（动态窗口）一次 LiveSession 连续流式
                // 解码，phrases 自带时间戳，识别后断句分配上屏时间
                // 热身段按默认窗口（6s）分块识别，首块结果先入
                // 时间线出首句；正常批次整批连续解码
                let chunkSeconds = loadedModel == .haasStream && !warmupActive
                    ? segSeconds : min(effectiveWindowSeconds, segSeconds)
                let chunkStep = (slowModel || loadedModel == .haasStream)
                    ? chunkSeconds : stepSeconds
                var offset = 0.0
                while offset + 1.5 <= segSeconds {
                    if loopId != prefetchLoopId || epoch != prefetchEpoch {
                        logTimelineDecision("epoch 变化丢弃段 \(String(format: "%.0f", segStart + offset))s（seek/重复触发）")
                        break
                    }
                    // 本窗结束时已过期（播放位置已越过窗尾+宽限）就跳过不识别
                    if segStart + offset + chunkSeconds
                        < videoTimeProvider() - Self.captionGraceSeconds {
                        logTimelineDecision("跳过已过期窗 \(String(format: "%.0f", segStart + offset))-\(String(format: "%.0f", segStart + offset + chunkSeconds))s（播放已到 \(String(format: "%.0f", videoTimeProvider()))s）")
                        segmentSkippedExpired = true
                        offset += chunkStep
                        continue
                    }
                    let startIdx = Int(offset * Double(sampleRate))
                    let endIdx = min(startIdx + Int(chunkSeconds * Double(sampleRate)),
                                     samples.count)
                    let chunk = Array(samples[startIdx..<endIdx])
                    if let (segments, infer, ctx) = await transcribeChunk(
                        chunk, context: contextEnabled ? lastPrefetchText : nil) {
                        // 推理速度 EMA 驱动自适应提前量
                        let ratio = infer
                            / max(Double(chunk.count) / Double(sampleRate), 0.1)
                        prefetchInferRatioEMA = prefetchInferRatioEMA
                            .map { $0 * 0.7 + ratio * 0.3 } ?? ratio
                        if loopId != prefetchLoopId || epoch != prefetchEpoch {
                            logTimelineDecision("识别完成但 epoch 已变，丢弃 \(segments.count) 句（窗 \(String(format: "%.0f", segStart + offset))s）")
                            break
                        }
                        for (segIndex, seg) in segments.enumerated() {
                            var segText = seg.text
                            var segStartTime = segStart + offset + seg.start
                            var segEndTime = segStart + offset + max(seg.end, seg.start)
                            var mergedFromHeld = false
                            // 暂缓的碎片与本句的关系：本句已包含碎片（变体补全）
                            // 则碎片作废只留更完整的一条；本句是碎片的续句则
                            // 合并后一起上屏；无关则先把碎片入队再处理本句
                            if let held = heldPrefetch {
                                if Self.isSimilar(held.text, segText)
                                    || segText.contains(held.text) {
                                    logTimelineDecision("碎片被更完整变体取代，丢弃「\(String(held.text.prefix(20)))」")
                                    heldPrefetch = nil
                                } else if Self.shouldMerge(prevText: held.text,
                                                           prevEnd: held.end,
                                                           nextStart: segStartTime,
                                                           maxNegativeGap: 2)
                                            || (Self.endsWithParticle(held.text)
                                                && segStartTime - held.end >= -2
                                                && segStartTime - held.end < 2.5) {
                                    segText = held.text + segText
                                    segStartTime = held.start
                                    segEndTime = max(segEndTime, segStartTime)
                                    mergedFromHeld = true
                                    heldPrefetch = nil
                                    logTimelineDecision("碎片合并续句后入队「\(String(segText.prefix(20)))」")
                                } else {
                                    flushHeldPrefetch(reason: "下一句无关")
                                }
                            }
                            // 幻听循环：与上一句已接受文本相同/高度相似且时间
                            // 接近（静音/音乐段 prompt 引发，如同句连刷 5 次）——
                            // 只保留第一条，后续丢弃并清空上下文 prompt 防循环
                            if let accepted = lastPrefetchAccepted,
                               segStartTime - accepted.start <= 15,
                               Self.isRepeatLoop(accepted.text, segText) {
                                logTimelineDecision("幻听循环去重丢弃「\(String(segText.prefix(20)))」@\(String(format: "%.0f", segStartTime))s")
                                lastPrefetchText = nil
                                continue
                            }
                            let entry = TimedCaption(start: segStartTime,
                                                     end: segEndTime,
                                                     original: segText, translated: nil,
                                                     inferSeconds: infer, contextUsed: ctx,
                                                     windowStart: segStart + offset)
                            // 时间段去重（优先于句子合并）：滚动窗口重叠会让
                            // 同一句以不同识别版本多次出现（如 01:30 两条、
                            // 00:42 两条，文本差异大到相似判定抓不住）。新结果
                            // 与已有条目时间重叠超过较短一条的一半即视为同一句
                            // 变体，只保留一条（更长/更完整的），显示与日志
                            // 都不连刷
                            if let kept = resolveTimelineVariant(entry) {
                                logTimelineDecision("时间段变体去重：保留「\(String(kept.original.prefix(20)))」@\(String(format: "%.0f", kept.start))-\(String(format: "%.0f", kept.end))s")
                                lastPrefetchText = kept.original
                                lastPrefetchAccepted = (kept.original, kept.start)
                                continue
                            }
                            // 句子合并：间隔短且前句未完结则并入上一条（时间线按真实时间戳排队）
                            // 正在显示的那条绝不被合并改写（变体不上屏替换）：
                            // 续句单独入队，上一条显示满最短时长后自然换句
                            if var last = timeline.last, last.id != shownTimelineId,
                               !mergedFromHeld,
                               last.end - last.start < Self.maxDisplaySeconds,
                               Self.normalizedLength(last.original) + Self.normalizedLength(segText) <= 28,
                               Self.shouldMerge(prevText: last.original, prevEnd: last.end,
                                                nextStart: segStartTime,
                                                maxNegativeGap: 1.5) {
                                last.original += segText
                                last.end = max(last.end, segEndTime)
                                last.translated = nil
                                last.translatedSource = nil
                                timeline[timeline.count - 1] = last
                                logTimelineDecision("碎片合并入上一句「\(String(last.original.prefix(20)))」@\(String(format: "%.0f", last.start))-\(String(format: "%.0f", last.end))s")
                                lastPrefetchText = last.original
                                lastPrefetchAccepted = (last.original, last.start)
                                continue
                            }
                            let dup = timeline.suffix(3).contains {
                                abs($0.start - entry.start) <= 4
                                    && Self.isSimilar($0.original, segText)
                            }
                            if dup {
                                logTimelineDecision("相似重复丢弃「\(String(segText.prefix(20)))」@\(String(format: "%.0f", segStartTime))s")
                                // 窗口重叠的正常重复也清上下文，避免喂出循环
                                lastPrefetchText = nil
                                continue
                            }
                            // 碎片短句（<4 字或未完句）暂缓入队，等下一窗口
                            // 合并/补全后再上屏，不单独闪现
                            if Self.isFragment(segText), !mergedFromHeld,
                               segIndex == segments.count - 1 {
                                heldPrefetch = HeldCaption(
                                    text: segText, start: segStartTime,
                                    end: segEndTime, infer: infer, ctx: ctx,
                                    windowStart: segStart + offset,
                                    chunkEndWall: Date())
                                logTimelineDecision("碎片暂缓「\(String(segText.prefix(20)))」@\(String(format: "%.0f", segStartTime))s，等下一窗合并")
                                lastPrefetchText = segText
                                lastPrefetchAccepted = (segText, segStartTime)
                                continue
                            }
                            timeline.append(entry)
                            logTimelineDecision("入队「\(String(entry.original.prefix(20)))」@\(String(format: "%.0f", entry.start))-\(String(format: "%.0f", entry.end))s 播放=\(String(format: "%.0f", videoTimeProvider()))s\(entry.end + Self.captionGraceSeconds < videoTimeProvider() ? "（入队时已过期，不会上屏）" : "")")
                            timeline.sort { $0.start < $1.start }
                            lastPrefetchText = segText
                            lastPrefetchAccepted = (segText, segStartTime)
                        }
                    } else {
                        logTimelineDecision("窗 \(String(format: "%.0f", segStart + offset))s 识别无输出（静音/全被过滤，见识别原始日志）")
                        // 静音窗说明碎片后面没续句了：等满一窗照常入队
                        if let held = heldPrefetch,
                           segStart + offset > held.end {
                            flushHeldPrefetch(reason: "后续静音")
                        }
                    }
                    offset += chunkStep
                }
                if let held = heldPrefetch,
                   segStart + segSeconds > held.end + 6 {
                    flushHeldPrefetch(reason: "后续无续句")
                }
                if loopId == prefetchLoopId, epoch == prefetchEpoch {
                    // 段网格对齐推进；音频不足整批视为片尾
                    let reachedEnd = segSeconds >= batchSeconds - 1
                    if warmupActive { prefetchWarmupPending = false }
                    coveredUntil = reachedEnd
                        ? batchEnd : segStart + segSeconds
                    if !reachedEnd { prefetchFinished = true }
                    // 缓存兼容：整批结果逐 10 秒段落盘（旧格式不变），
                    // 每段 RMS/片尾标记按该段音频单独算
                    var subStart = segStart
                    while subStart < batchEnd {
                        let subSeconds = min(
                            CaptionCacheStore.segmentSeconds,
                            max(segStart + segSeconds - subStart, 0))
                        let sIdx = max(Int((subStart - segStart)
                            * Double(sampleRate)), 0)
                        let eIdx = min(sIdx + Int(subSeconds
                            * Double(sampleRate)), samples.count)
                        let slice = eIdx > sIdx
                            ? samples[sIdx..<eIdx] : samples[0..<0]
                        let rms = sqrt(slice.reduce(Float(0)) {
                            $0 + $1 * $1
                        } / Float(max(slice.count, 1)))
                        saveSegmentToCache(
                            segStart: subStart, segSeconds: subSeconds,
                            rms: rms,
                            isFinal: !reachedEnd
                                && subStart + CaptionCacheStore.segmentSeconds
                                    >= batchEnd,
                            forceLowQuality: segmentSkippedExpired)
                        subStart += CaptionCacheStore.segmentSeconds
                    }
                }
            } catch {
                // 过期循环/epoch 已变（seek/换视频）或任务被取消：
                // 不是预识别失败，静默跳到新目标，绝不置 prefetchFailed
                if loopId != prefetchLoopId || epoch != prefetchEpoch
                    || error is CancellationError || Task.isCancelled {
                    continue
                }
                let ns = error as NSError
                // HLS 分片/密钥下载等瞬时错误：同段重试一次再放弃
                if let hlsError = error as? HLSError, hlsError.transient {
                    segmentRetries += 1
                    if segmentRetries <= 1 {
                        addSystemLog(key: "prefetch-retry-\(loopId)-\(epoch)",
                                     message: "[HLS 分片读取失败，同段重试一次：\(hlsError.message)]")
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        continue
                    }
                }
                // -11838 操作已停止多为读取被系统/超时打断，同段重试一次再放弃
                if ns.code == -11838 || ns.localizedDescription.contains("-11838") {
                    segmentRetries += 1
                    if segmentRetries <= 1 {
                        addSystemLog(key: "prefetch-retry-\(loopId)-\(epoch)",
                                     message: "[预识别读取被停止（-11838），同段重试一次：\(String(format: "%.1f", segStart))s]")
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        continue
                    }
                }
                prefetchFailed = true
                addSystemLog(key: "prefetch-failed-\(loopId)-\(epoch)",
                             message: "[预识别不可用，退回实时识别。原因：\(Self.errorDetail(error))]")
                // 不退出：seek 后 startPrefetch 重置 prefetchFailed 即可恢复
            }
        }
    }

    /// 错误原文（domain/code/描述），方便真机日志定位
    nonisolated static func errorDetail(_ error: Error) -> String {
        if let hlsError = error as? HLSError { return hlsError.description }
        let ns = error as NSError
        return "\(ns.domain) code=\(ns.code) \(ns.localizedDescription)"
    }

    /// 给可能挂住的远程资产加载/读取加超时，超时抛错走兜底，绝不静默挂死
    private nonisolated static func withTimeout<T: Sendable>(
        _ seconds: Double, _ label: String,
        _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: "prefetch", code: 30, userInfo: [
                    NSLocalizedDescriptionKey: "\(label) 超时（\(Int(seconds))s）"])
            }
            guard let result = try await group.next() else {
                throw NSError(domain: "prefetch", code: 31, userInfo: [
                    NSLocalizedDescriptionKey: "\(label) 无结果"])
            }
            group.cancelAll()
            return result
        }
    }

    /// 本地下载缓存：同一 URL 只下载一次（detached 任务，seek/epoch 变化不取消）
    private nonisolated static let downloadLock = NSLock()
    private nonisolated(unsafe) static var downloadTasks: [String: Task<URL, Error>] = [:]

    private nonisolated static func downloadToCache(url: URL,
                                                    headers: [String: String]) async throws -> URL {
        let key = url.absoluteString
        downloadLock.lock()
        if let task = downloadTasks[key] {
            downloadLock.unlock()
            return try await task.value
        }
        let task = Task.detached(priority: .utility) { () throws -> URL in
            var request = URLRequest(url: url)
            request.timeoutInterval = 600
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            let (tmp, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw NSError(domain: "prefetch", code: 40, userInfo: [
                    NSLocalizedDescriptionKey: "下载 HTTP \(http.statusCode)"])
            }
            let size = (try? FileManager.default.attributesOfItem(
                atPath: tmp.path)[.size] as? Int64) ?? 0
            if size > 800_000_000 {
                throw NSError(domain: "prefetch", code: 41, userInfo: [
                    NSLocalizedDescriptionKey: "文件过大 \(size / 1_000_000)MB，跳过整片下载"])
            }
            let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("prefetch-cache-\(abs(key.hashValue)).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            return dest
        }
        downloadTasks[key] = task
        downloadLock.unlock()
        do { return try await task.value } catch {
            downloadLock.lock(); downloadTasks[key] = nil; downloadLock.unlock()
            throw error
        }
    }

    /// 提前读音频（非 HLS）：远程 AVURLAsset 与播放器同 URL 时 Reader/导出
    /// 常报 -11838 操作已停止（资源争用+远程 timeRange 不可靠），故优先
    /// URLSession 整片下载到本地缓存再 Reader 读段；失败逐级兜底：
    /// 远程 Reader 直读 → ExportSession 导出。每步失败原因都进日志。
    private nonisolated static func readAudio(url: URL, options: [String: Any],
                                              from: Double, to: Double)
        async throws -> (samples: [Float], path: String) {
        let headers = options["AVURLAssetHTTPHeaderFieldsKey"] as? [String: String] ?? [:]
        var failures: [String] = []
        // 1) 本地缓存文件读段（最可靠）
        if !url.isFileURL {
            do {
                let local = try await downloadToCache(url: url, headers: headers)
                let asset = AVURLAsset(url: local)
                let duration = try await asset.load(.duration).seconds
                let end = duration.isFinite && duration > 0 ? min(to, duration) : to
                guard end > from else { return ([], "已到片尾") }
                let samples = try await readWithReader(asset: asset, from: from, to: end)
                if !samples.isEmpty {
                    let mb = ((try? FileManager.default.attributesOfItem(
                        atPath: local.path)[.size] as? Int64) ?? 0) / 1_000_000
                    return (samples, "URLSession 下载本地缓存（\(mb)MB）+Reader 读段")
                }
                failures.append("本地缓存读到 0 采样")
            } catch {
                if error is CancellationError { throw error }
                failures.append("下载本地缓存失败：\(errorDetail(error))")
            }
        }
        // 2) 远程独立资产 Reader 直读
        let asset = AVURLAsset(url: url, options: options)
        let (duration, isReadable, isExportable) = try await withTimeout(15, "资产属性加载") {
            let d = try await asset.load(.duration).seconds
            let r = try await asset.load(.isReadable)
            let e = try await asset.load(.isExportable)
            return (d, r, e)
        }
        let end = duration.isFinite && duration > 0 ? min(to, duration) : to
        guard end > from else { return ([], "已到片尾") }
        if isReadable {
            do {
                let samples = try await withTimeout(20, "AVAssetReader 直读") {
                    try await readWithReader(asset: asset, from: from, to: end)
                }
                if !samples.isEmpty {
                    return (samples, "AVAssetReader 独立资产直读（\(failures.joined(separator: "；"))）")
                }
                failures.append("远程 Reader 读到 0 采样")
            } catch {
                if error is CancellationError { throw error }
                failures.append("远程 Reader 失败：\(errorDetail(error))")
            }
        } else {
            failures.append("资产 isReadable=false")
        }
        if Task.isCancelled { throw CancellationError() }
        // 3) 导出兜底
        guard isExportable else {
            throw NSError(domain: "prefetch", code: 12, userInfo: [
                NSLocalizedDescriptionKey:
                    failures.joined(separator: "；") + "；isExportable=false 无法导出"])
        }
        do {
            let exportAsset = AVURLAsset(url: url, options: options)
            let samples = try await withTimeout(30, "AVAssetExportSession 导出兜底") {
                try await exportAndRead(asset: exportAsset, from: from, to: end)
            }
            return (samples, "ExportSession 导出读段（\(failures.joined(separator: "；"))）")
        } catch {
            throw NSError(domain: "prefetch", code: 13, userInfo: [
                NSLocalizedDescriptionKey:
                    failures.joined(separator: "；")
                    + "；导出兜底失败：\(errorDetail(error))"])
        }
    }

    /// AVAssetReader 按时间范围读音频轨，转 16kHz 单声道 Float32。
    /// Float32 输出设置被拒时退回 Int16 设置再转换。
    private nonisolated static func readWithReader(asset: AVURLAsset,
                                                   from: Double, to: Double) async throws -> [Float] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw NSError(domain: "prefetch", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "资产没有音频轨"])
        }
        var lastError: Error?
        for useFloat in [true, false] {
            do {
                return try readWithReader(asset: asset, track: track,
                                          from: from, to: to, useFloat: useFloat)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(domain: "prefetch", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "AVAssetReader 未知失败"])
    }

    private nonisolated static func readWithReader(asset: AVURLAsset, track: AVAssetTrack,
                                                   from: Double, to: Double,
                                                   useFloat: Bool) throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: from, preferredTimescale: 600),
            end: CMTime(seconds: to, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: useFloat ? 32 : 16,
            AVLinearPCMIsFloatKey: useFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw NSError(domain: "prefetch", code: 3, userInfo: [
                NSLocalizedDescriptionKey:
                    "reader.canAdd(output)=false（\(useFloat ? "Float32" : "Int16") 输出设置被拒）"])
        }
        reader.add(output)
        guard reader.startReading() else {
            throw NSError(domain: "prefetch", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "reader.startReading()=false，reader.error=\(reader.error.map(errorDetail) ?? "nil")"])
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
                    if useFloat {
                        let count = length / MemoryLayout<Float>.size
                        pointer.withMemoryRebound(to: Float.self, capacity: count) { floats in
                            samples.append(contentsOf: UnsafeBufferPointer(start: floats, count: count))
                        }
                    } else {
                        let count = length / MemoryLayout<Int16>.size
                        pointer.withMemoryRebound(to: Int16.self, capacity: count) { ints in
                            for i in 0..<count { samples.append(Float(ints[i]) / 32768) }
                        }
                    }
                }
            }
        }
        if reader.status == .failed {
            throw NSError(domain: "prefetch", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "reader.status=.failed，reader.error=\(reader.error.map(errorDetail) ?? "nil")"])
        }
        return samples
    }

    /// 兜底：AVAssetExportSession 导出 [from,to] 音频为临时 m4a，再本地读取
    private nonisolated static func exportAndRead(asset: AVURLAsset,
                                                  from: Double, to: Double) async throws -> [Float] {
        guard let session = AVAssetExportSession(
            asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(domain: "prefetch", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "无法创建 AVAssetExportSession（AppleM4A 预设）"])
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("prefetch-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tmp) }
        session.outputURL = tmp
        session.outputFileType = .m4a
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: from, preferredTimescale: 600),
            end: CMTime(seconds: to, preferredTimescale: 600))
        if Task.isCancelled { throw CancellationError() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { cont.resume() }
        }
        if Task.isCancelled { throw CancellationError() }
        guard session.status == .completed else {
            throw NSError(domain: "prefetch", code: 21, userInfo: [
                NSLocalizedDescriptionKey: "导出 status=\(session.status.rawValue)，export.error=\(session.error.map(errorDetail) ?? "nil")"])
        }
        let local = AVURLAsset(url: tmp)
        let seconds = try await local.load(.duration).seconds
        return try await readWithReader(asset: local, from: 0,
                                        to: seconds.isFinite && seconds > 0 ? seconds : to - from)
    }

    /// 两段时间重叠占较短一段的比例（0~1）
    static func timeOverlapRatio(_ aStart: Double, _ aEnd: Double,
                                 _ bStart: Double, _ bEnd: Double) -> Double {
        let overlap = min(aEnd, bEnd) - max(aStart, bStart)
        guard overlap > 0 else { return 0 }
        let shorter = min(max(aEnd - aStart, 0.1), max(bEnd - bStart, 0.1))
        return overlap / shorter
    }

    /// 去标点空格后的文本长度，用于比较哪条变体更完整
    static func normalizedLength(_ text: String) -> Int {
        text.unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.symbols.contains($0)
        }.count
    }

    /// 时间段变体去重：新条目与已有条目时间重叠超过较短一条的一半，
    /// 视为同一句的不同识别版本，只保留一条——优先更长/更完整的
    /// （后到且更长的替换先到的，复用原条目 id，日志不重复记、
    /// 上屏不换 id）；正在显示的那条不替换，避免闪烁切换变体。
    /// 返回保留下来的条目；无重叠返回 nil（走正常合并/入队）。
    private func resolveTimelineVariant(_ entry: TimedCaption) -> TimedCaption? {
        let overlapping = timeline.indices.filter {
            Self.timeOverlapRatio(timeline[$0].start, timeline[$0].end,
                                  entry.start, entry.end) > 0.5
        }
        guard !overlapping.isEmpty else { return nil }
        // 正在显示的变体优先保留：新结果丢弃，其余重叠变体一并清掉，
        // 同一时间只显示一条、不闪烁切换
        if let shownIdx = overlapping.first(where: { timeline[$0].id == shownTimelineId }) {
            let kept = timeline[shownIdx]
            for idx in overlapping.reversed() where idx != shownIdx {
                timeline.remove(at: idx)
            }
            return kept
        }
        let longestExisting = overlapping.max {
            Self.completenessScore(timeline[$0].original)
                < Self.completenessScore(timeline[$1].original)
        }!
        if Self.completenessScore(entry.original)
            > Self.completenessScore(timeline[longestExisting].original) {
            // 后到且更完整：替换先到的（保留 id，时间取并集），删其余变体
            var replaced = timeline[overlapping[0]]
            replaced.start = min(replaced.start, entry.start)
            replaced.end = max(replaced.end, entry.end)
            replaced.original = entry.original
            replaced.translated = nil
            replaced.translatedSource = nil
            replaced.inferSeconds = entry.inferSeconds
            replaced.contextUsed = entry.contextUsed
            replaced.windowStart = entry.windowStart
            for idx in overlapping.reversed() {
                timeline.remove(at: idx)
            }
            timeline.append(replaced)
            timeline.sort { $0.start < $1.start }
            return replaced
        }
        // 已有条目更完整：丢弃新变体，清掉其余较短变体
        let kept = timeline[longestExisting]
        for idx in overlapping.reversed() where idx != longestExisting {
            timeline.remove(at: idx)
        }
        return kept
    }

    /// 时间线命中则直接上屏，返回 true 表示当前由预识别覆盖
    private func showFromTimeline() -> Bool {
        guard prefetchEnabled else { return false }
        let t = videoTimeProvider() + displayDelay
        // 暂缓碎片已到上屏时间还没等到续句（预识别落后时）：先入队
        if let held = heldPrefetch, t >= held.start {
            flushHeldPrefetch(reason: "已到上屏时间")
        }
        guard !timeline.isEmpty else { return false }
        guard let entry = timeline.last(
            where: { $0.start <= t
                && t < min($0.end, $0.start + Self.maxDisplaySeconds)
                    + Self.captionGraceSeconds }) else {
            // 当前无句：已显示的那句过了结束时间+宽限就淡出消失，
            // 不能一直挂着（旧实现这里直接 return，最后一句永不消失）；
            // 但最短显示 2 秒没满不淡出，防碎片一闪而过
            if shownTimelineId != nil,
               let shown = lines.first, t >= shown.endTime + Self.captionGraceSeconds,
               Date().timeIntervalSince(shown.shownAt) >= Self.minDisplaySeconds {
                lines = []
                shownTimelineId = nil
            }
            return coveredUntil > t + 3
        }
        if shownTimelineId != entry.id {
            // 换句等满最短显示：当前句刚上屏不满 2 秒时先留着，
            // 下一句稍后自然接上，不每 3 秒闪换
            if shownTimelineId != nil, let shown = lines.first,
               Date().timeIntervalSince(shown.shownAt) < Self.minDisplaySeconds {
                return true
            }
            shownTimelineId = entry.id
            // id 必须与时间线条目一致：否则译文回填按 id 找不到显示行，
            // 只能靠 shownTimelineId 兜底，换句间隙回填的译文会丢
            lines = [CaptionLine(id: entry.id,
                                 original: entry.original, translated: entry.translated,
                                 translatedSource: entry.translatedSource,
                                 videoTime: entry.start,
                                 endTime: min(entry.end, entry.start + Self.maxDisplaySeconds),
                                 inferSeconds: entry.inferSeconds)]
            if loggedTimelineIds.insert(entry.id).inserted {
                addDebug(DebugEntry(id: entry.id, videoTime: entry.start,
                                    original: entry.original,
                                    translated: entry.translated,
                                    translatedSource: entry.translatedSource,
                                    inferSeconds: entry.inferSeconds,
                                    displayLatencyMs: 0, source: "预识别",
                                    contextUsed: entry.contextUsed,
                                    sentenceEnd: entry.end,
                                    windowStart: entry.windowStart))
            }
        } else if let translated = entry.translated,
                  lines.first?.translated != translated {
            lines[0].translated = translated
            lines[0].translatedSource = entry.translatedSource
        }
        return true
    }

    /// 翻译回填时间线（提前翻译，播放到时译文已就绪）；
    /// 同步写字幕缓存，重播命中时译文一并上屏
    func noteTimelineTranslation(id: UUID, translated: String, source: String? = nil) {
        if let idx = timeline.firstIndex(where: { $0.id == id }) {
            timeline[idx].translated = translated
            timeline[idx].translatedSource = source
            if captionCacheEnabled, let url = prefetchURL,
               let model = cacheModel {
                CaptionCacheStore.shared.updateTranslation(
                    url: url, model: model.rawValue,
                    language: language.rawValue,
                    start: timeline[idx].start,
                    original: timeline[idx].original,
                    translated: translated, source: source)
            }
        }
        noteTranslation(lineId: id, translated: translated, source: source)
    }

    /// 统一回填译文：时间线 + 日志 + 当前显示行。
    /// 已有译文绝不二次替换（原文被合并改写时会先清译文，再走新一轮）。
    func applyTranslation(id: UUID, translated: String, source: String) {
        if let e = timeline.first(where: { $0.id == id }),
           e.translated != nil { return }
        if let d = debugLog.first(where: { $0.id == id }),
           d.translated != nil { return }
        noteTimelineTranslation(id: id, translated: translated, source: source)
        for idx in lines.indices
        where lines[idx].id == id || shownTimelineId == id {
            lines[idx].translated = translated
            lines[idx].translatedSource = source
            // 不重置 shownAt：最短显示从原文上屏起算，译文回填不拖延换句
        }
    }

    /// 暂缓碎片（预识别）入时间线：等满一窗/下一句无关/已到上屏时间时调用
    private func flushHeldPrefetch(reason: String) {
        guard let held = heldPrefetch else { return }
        heldPrefetch = nil
        let entry = TimedCaption(start: held.start, end: held.end,
                                 original: held.text, translated: nil,
                                 inferSeconds: held.infer, contextUsed: held.ctx,
                                 windowStart: held.windowStart)
        if resolveTimelineVariant(entry) == nil {
            timeline.append(entry)
            timeline.sort { $0.start < $1.start }
        }
        logTimelineDecision("碎片暂缓结束入队（\(reason)）「\(String(held.text.prefix(20)))」")
    }

    /// 暂缓碎片（实时）入待显示队列并记日志
    private func flushHeldRealtime(reason: String) {
        guard let held = heldRealtime else { return }
        heldRealtime = nil
        let line = CaptionLine(original: held.text, translated: nil,
                               videoTime: held.start, endTime: held.end,
                               inferSeconds: held.infer)
        pending.append((line, Date().addingTimeInterval(max(displayDelay, 0)),
                        held.chunkEndWall))
        addDebug(DebugEntry(id: line.id, videoTime: held.start,
                            original: held.text, translated: nil,
                            inferSeconds: held.infer, contextUsed: held.ctx,
                            sentenceEnd: held.end, windowStart: held.windowStart))
        _ = reason
    }

    private func flushPending() {
        let now = Date()
        // 暂缓碎片等满一窗（步进+余量）仍无续句：照常上屏，短应答不丢
        if let held = heldRealtime,
           now.timeIntervalSince(held.chunkEndWall) > stepSeconds + 1.5 {
            flushHeldRealtime(reason: "等满一窗无续句")
        }
        while let first = pending.first, first.release <= now {
            // 最短显示：上一句不满 2 秒不换句（保留 1 句模式），
            // 待显示的在队列里等，worker 每 100ms 再试
            if keepCount <= 1, let current = lines.last,
               current.id != first.line.id,
               now.timeIntervalSince(current.shownAt) < Self.minDisplaySeconds {
                break
            }
            // 队列积压时过期句直接丢，不追赶式连刷
            if pending.count > 1,
               videoTimeProvider() - first.line.videoTime > 8 {
                pending.removeFirst()
                continue
            }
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
        // 统一淡出规则（与预识别一致）：播放时间过了 segment 结束+宽限
        // 就消失（至少显示 1 秒防一闪而过）；墙钟停留超时兜底（暂停时）
        let vt = videoTimeProvider()
        lines.removeAll {
            now.timeIntervalSince($0.shownAt) >= Self.minDisplaySeconds
                && (vt >= $0.videoTime + Self.maxDisplaySeconds + Self.captionGraceSeconds
                    || now.timeIntervalSince($0.shownAt) > max(holdSeconds, Self.minDisplaySeconds)
                    || ($0.endTime > 0 && vt >= $0.endTime + Self.captionGraceSeconds))
        }
    }

    /// 翻译完成后回填日志
    func noteTranslation(lineId: UUID, translated: String, source: String? = nil) {
        if let idx = debugLog.firstIndex(where: { $0.id == lineId }) {
            debugLog[idx].translated = translated
            debugLog[idx].translatedSource = source
        }
    }

    func clearDebugLog() {
        debugLog = []
        systemLogKeys.removeAll()
    }

    /// 日志统一入口：相同/高度相似文本且时间接近（±4 秒）只留一条；
    /// 按视频时间排序插入，界面与导出顺序一致
    private func addDebug(_ entry: DebugEntry) {
        let dup = debugLog.contains {
            guard $0.source != "系统", entry.source != "系统" else { return false }
            if abs($0.videoTime - entry.videoTime) <= 4,
               Self.isSimilar($0.original, entry.original) { return true }
            // 时间段重叠超过一半即同一句变体（文本差异大时相似判定抓不住），
            // 日志只留先到的一条，不连刷变体
            if let end = $0.sentenceEnd, let newEnd = entry.sentenceEnd {
                return Self.timeOverlapRatio($0.videoTime, end,
                                             entry.videoTime, newEnd) > 0.5
            }
            return false
        }
        guard !dup else { return }
        let idx = debugLog.firstIndex { $0.videoTime > entry.videoTime } ?? debugLog.endIndex
        debugLog.insert(entry, at: idx)
        if debugLog.count > 500 { debugLog.removeFirst(debugLog.count - 500) }
    }

    /// 系统提示同类只记一次（换视频或清空日志后可再记）
    /// 音频捕获状态日志（播放器侧调用，同类只记一次）
    func logCapture(key: String, message: String) {
        addSystemLog(key: key, message: message)
    }

    private func addSystemLog(key: String, message: String) {
        guard systemLogKeys.insert(key).inserted else { return }
        addDebug(DebugEntry(id: UUID(), videoTime: videoTimeProvider(),
                            original: message, translated: nil,
                            inferSeconds: 0, source: "系统"))
    }

    /// 识别原始结果日志：前 10 次全记，之后只记异常（空/被过滤），定位无字幕原因
    private func logRawTranscribe(_ message: String, force: Bool = false) {
        rawTranscribeLogCount += 1
        guard force || rawTranscribeLogCount <= 10 else { return }
        addDebug(DebugEntry(id: UUID(), videoTime: videoTimeProvider(),
                            original: "[识别原始#\(rawTranscribeLogCount) \(message)]",
                            translated: nil, inferSeconds: 0, source: "系统"))
    }

    /// 预识别条目入队/丢弃决策日志：前 20 次全记。字幕「识别了却不上屏」
    /// 时靠它区分：入队了但插入时已过期 / 被去重合并丢弃 / epoch 丢弃
    private func logTimelineDecision(_ message: String) {
        timelineDecisionLogCount += 1
        guard timelineDecisionLogCount <= 20 else { return }
        addDebug(DebugEntry(id: UUID(), videoTime: videoTimeProvider(),
                            original: "[时间线#\(timelineDecisionLogCount) \(message)]",
                            translated: nil, inferSeconds: 0, source: "系统"))
    }

    /// kotoba 文件夹里的 config/generation_config 带 large-v3 的 alignment_heads，
    /// 蒸馏的 2 层解码器没有这些层，WhisperKit 读到可能导致时间戳对齐异常/空结果：
    /// 加载前剥掉该字段（只改本地副本）
    private static func sanitizeKotobaConfig(folder: URL) {
        for name in ["config.json", "generation_config.json"] {
            let url = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["alignment_heads"] != nil else { continue }
            obj.removeValue(forKey: "alignment_heads")
            if let out = try? JSONSerialization.data(withJSONObject: obj) {
                try? out.write(to: url)
            }
        }
    }

    /// 文本相似判定：去标点空格后相等/互含，或编辑距离相似度 > 0.8
    static func isSimilar(_ a: String, _ b: String) -> Bool {
        func norm(_ t: String) -> String {
            String(t.unicodeScalars.filter {
                !CharacterSet.punctuationCharacters.contains($0)
                    && !CharacterSet.whitespacesAndNewlines.contains($0)
                    && !CharacterSet.symbols.contains($0)
            })
        }
        let x = norm(a), y = norm(b)
        guard !x.isEmpty, !y.isEmpty else { return x == y }
        if x == y || x.contains(y) || y.contains(x) { return true }
        let longer = max(x.count, y.count)
        guard longer > 0 else { return true }
        // 长度差太大不可能高相似，省掉编辑距离计算
        guard Double(abs(x.count - y.count)) / Double(longer) < 0.25 else { return false }
        let dist = levenshtein(Array(x), Array(y))
        return 1 - Double(dist) / Double(longer) > 0.8
    }

    /// 幻听循环判定：与上一句相同/高度相似且长度接近。
    /// 长度差大的是碎片补全（如「別の人の人生の」→整句），不算循环。
    static func isRepeatLoop(_ a: String, _ b: String) -> Bool {
        let ratio = Double(min(a.count, b.count)) / Double(max(a.count, b.count, 1))
        guard ratio >= 0.75 else { return false }
        return isSimilar(a, b)
    }

    private static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1,
                             prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    var debugLogText: String {
        (["# LiveCaptionPlayer 调试日志（时间戳为语音在视频中的近似位置）",
          "# 环境：\(environmentLine)"]
            + debugLog.sorted { $0.videoTime < $1.videoTime }.map(\.text))
            .joined(separator: "\n")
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
        // 带 ♪/♫ 的是音乐/歌词段（如「♪~♪~ 遠目を澄ましたかい」），整句丢弃；
        // 残留的音乐符号与波浪线一并清掉
        if text.contains("♪") || text.contains("♫") || text.contains("♬") {
            return ""
        }
        text = text.replacingOccurrences(of: "♪", with: "")
            .replacingOccurrences(of: "♫", with: "")
            .replacingOccurrences(of: "♬", with: "")
        // 括号标注整体移除，如 (音楽)（エンディング）[Music]【拍手】
        let bracketPattern = "[\\(\\（\\[【][^\\)\\）\\]】]{0,20}[\\)\\）\\]】]"
        if let regex = try? NSRegularExpression(pattern: bracketPattern) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        }
        // 符号残留剥离：《〈〉》【】「」『』等成对符号只去符号留内容
        text = text.filter { !"《〈〉》【】「」『』〈〉«»‹›".contains($0) }
        // 音乐段典型幻听短语（Zipformer/Whisper 都会冒）
        let musicPhrases = ["目を澄ました", "目を覚ましたかい", "遠目を澄ま"]
        if musicPhrases.contains(where: { text.contains($0) }) { return "" }
        let blacklist = ["音楽", "エンディング", "オープニング", "BGM",
                         "ご視聴ありがとうございました", "チャンネル登録",
                         "字幕", "拍手", "笑い声", "Music", "music"]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if blacklist.contains(trimmed) { return "" }
        // 只剩标点/符号/波浪线（如「~♪~」清完的残渣）整句丢弃
        let meaningful = trimmed.unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.symbols.contains($0)
                && !CharacterSet.whitespacesAndNewlines.contains($0)
        }
        if meaningful.isEmpty { return "" }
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

    /// 预识别关且 tap 无 PCM（加密 HLS 常见：音频轨不暴露给 tap）时，
    /// 实时管线没有音频源 = 永远没字幕。此时用 HLS 分片管线跟随播放
    /// 位置喂音频（领先约 2 秒），draft/commit 照常走实时上屏。
    private func maybeStartHLSRealtimeFeeder() {
        guard hlsRealtimeTask == nil, !prefetchEnabled, enabled,
              hlsSource != nil, isReady else { return }
        if let last = lastTapPCMWall, Date().timeIntervalSince(last) < 3 {
            return  // tap 有 PCM，不需要分片喂
        }
        hlsRealtimeTask = Task { [weak self] in
            defer { self?.hlsRealtimeTask = nil }
            guard let self else { return }
            self.addSystemLog(
                key: "hls-realtime-feed-\(Int(Date().timeIntervalSince1970))",
                message: "[实时音频源：tap 无 PCM，改用 HLS 分片管线跟随播放位置喂实时识别]")
            var lastPlayhead = -1.0
            var stallTicks = 0
            while !Task.isCancelled, !self.prefetchEnabled, self.enabled,
                  let source = self.hlsSource {
                if let last = self.lastTapPCMWall,
                   Date().timeIntervalSince(last) < 3 { return }
                let playhead = self.videoTimeProvider()
                if abs(playhead - lastPlayhead) < 0.05 {
                    stallTicks += 1
                } else {
                    stallTicks = 0
                    lastPlayhead = playhead
                }
                // 暂停（播放位置不动）就不喂，避免把后面的音频提前识别完
                if stallTicks > 4 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                var from = self.hlsFedUntil ?? playhead
                if from < playhead - 2 || from > playhead + 6 {
                    from = playhead  // seek/落后太多：从当前播放处重喂
                }
                let target = playhead + 2
                if from >= target {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
                let to = min(from + 4, target + 2)
                do {
                    let samples = try await source.fetchSamples(from: from, to: to)
                    guard !samples.isEmpty else {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        continue
                    }
                    self.enqueueSegmentAudio(samples, startVideoTime: from)
                    self.hlsFedUntil = from + Double(samples.count) / Double(self.sampleRate)
                    self.hlsPipelineActive = true
                } catch {
                    self.addSystemLog(
                        key: "hls-realtime-feed-fail-\(Int(Date().timeIntervalSince1970 / 30))",
                        message: "[HLS 分片喂实时失败：\(error)，稍后重试]")
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.maybeStartHLSRealtimeFeeder()
                if !self.showFromTimeline() {
                    self.flushPending()
                    await self.processOnce()
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// 句尾标点完整句（。！？等收尾）
    static func hasSentenceFinalPunctuation(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last
        else { return false }
        return "。！？!?…」』）)".contains(last)
    }

    static func endsWithParticle(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let particles = ["の", "は", "が", "を", "に", "へ", "と", "で", "も",
                         "や", "な", "て", "し", "から", "けど", "ので", "、", "，"]
        return particles.contains { t.hasSuffix($0) }
    }

    /// 碎片短句：<4 字或未完句。先暂缓等下一窗口合并/补全，不单独闪现
    static func isFragment(_ text: String) -> Bool {
        normalizedLength(text) < 4 || isIncompleteSentence(text)
    }

    /// 完整度评分：变体只留最完整一条——句尾标点完整句优先，其次更长，
    /// 未完句扣分
    static func completenessScore(_ text: String) -> Int {
        var score = normalizedLength(text)
        if hasSentenceFinalPunctuation(text) { score += 8 }
        if isIncompleteSentence(text) { score -= 4 }
        return score
    }

    /// 前句是否未完结：无句末标点，或以助词/接续词结尾
    static func isIncompleteSentence(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = t.last else { return false }
        if "。！？!?…」』）)".contains(last) { return false }
        let particles = ["の", "は", "が", "を", "に", "へ", "と", "で", "も",
                         "や", "な", "て", "し", "から", "けど", "ので", "、", "，"]
        if particles.contains(where: { t.hasSuffix($0) }) { return true }
        // 无句末标点的短句多半是碎片
        return t.count <= 12
    }

    /// 相邻识别结果是否合并：前句未完结且下一句紧随其后。
    /// 滚动窗口重叠时续句 start 比前句 end 早一个步进（如 6s 窗/3s 步进
    /// gap=-3），旧的 gap>-2.5 把续句挡在外面、两条碎片轮流上屏；
    /// 放宽到 -8，但前句 <6 字不合并（「ごめん」类短幻听别粘上下一句）
    static func shouldMerge(prevText: String, prevEnd: Double, nextStart: Double,
                            maxNegativeGap: Double = 8) -> Bool {
        let gap = nextStart - prevEnd
        return gap < 1.5 && gap > -maxNegativeGap && normalizedLength(prevText) >= 6
            && isIncompleteSentence(prevText)
    }

    /// 单句显示时长上限（按发音权重估阅读/说话时长）：长句封顶 6s，
    /// 短句不因 phrase 跨度含静音被拉长挂屏
    static func sentenceDisplayCap(_ text: String) -> Double {
        let weight = text.reduce(0.0) { $0 + charSpeechWeight($1) }
        return min(max(1.2 + weight * 0.24, 2.0), maxDisplaySeconds)
    }

    /// 上下文复读去重：识别结果以 prompt（上一句）或其尾部片段开头时剥离，
    /// 如 prompt=「まるで夢の景色の」、结果=「まるで夢の景色のまるで夢の景色のように」
    /// →「まるで夢の景色のように」。只剥 ≥4 字的重叠，避免误删合法重复词。
    static func stripContextEcho(_ text: String, context: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ctx = context.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty, !ctx.isEmpty else { return result }
        if result.hasPrefix(ctx), result.count > ctx.count {
            // 只剥一次：剥完就是完整新句，再按尾部重叠剥会把新句本身吃掉
            // （「まるで夢の景色の」+「まるで夢の景色のように」剥一次正好）
            return String(result.dropFirst(ctx.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let maxOverlap = min(ctx.count, result.count)
        if maxOverlap >= 4 {
            for k in stride(from: maxOverlap, through: 4, by: -1) {
                let tail = String(ctx.suffix(k))
                if result.hasPrefix(tail), result.count > k {
                    // 剥离后剩余部分不能以同一片段再次开头到只剩残渣：
                    // 剩余长度至少 2 字才剥
                    if result.count - k >= 2 {
                        result = String(result.dropFirst(k))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    break
                }
            }
        }
        return result
    }

    /// 句内紧邻重复去重：如「私たちは私たちは会えば…」→「私たちは会えば…」，
    /// 「まるで夢の景色のまるで夢の景色のように」→「まるで夢の景色のように」。
    /// 找最长的「前缀在紧随其后位置再次出现」的重复，只剥一次。
    static func stripInternalRepeat(_ text: String) -> String {
        let chars = Array(text)
        guard chars.count >= 8 else { return text }
        // 句尾半句重复：子串（≥4字）在其后不远处再次出现且第二次之后只剩
        // 残渣，如「美しい眺めだったいい眺めだった」→「美しい眺めだった」
        for len in stride(from: min(12, chars.count / 2), through: 4, by: -1) {
            for i in 0...(chars.count - len) {
                let unit = Array(chars[i..<(i + len)])
                var j = i + len
                while j + len <= chars.count && j <= i + len + 3 {
                    if Array(chars[j..<(j + len)]) == unit,
                       chars.count - (j + len) <= 3 {
                        return String(chars[..<(i + len)])
                    }
                    j += 1
                }
            }
        }
        // 重复单元长度 4...16，且重复后剩余至少 2 字
        for len in stride(from: min(16, chars.count / 2), through: 4, by: -1) {
            let unit = Array(chars[0..<len])
            let next = Array(chars[len..<min(len * 2, chars.count)])
            if next.count == len, unit == next {
                return String(chars[len...])
            }
            // 前缀与后续片段大面积重叠（差 1-2 字，如 の/に 结尾差异）：
            // 前 len 字与从 len-2 处开始的 len 字有 ≥len-2 字相同则视为复读
            if len >= 6, chars.count > len + 4 {
                let shift = len - 2
                let candidate = Array(chars[shift..<min(shift + len, chars.count)])
                if candidate.count == len {
                    let same = zip(unit, candidate).filter { $0 == $1 }.count
                    if same >= len - 2 {
                        return String(chars[shift...])
                    }
                }
            }
        }
        return text
    }

    /// 识别一段音频（实时与预识别共用），返回 segment 列表（相对窗口起止）、推理耗时、是否带上下文。
    /// 上下文：上一句文本用 tokenizer 编码为 promptTokens 喂给解码器
    /// （WhisperKit 内部以 startOfPrevious 标记前置，等价 conditionOnPreviousText），
    /// 帮助专有名词与断句连贯；首句/seek 后无上下文。
    private func transcribeChunk(_ chunk: [Float],
                                 context: String?) async -> ([SegmentResult], Double, Bool)? {
        // Haas 官方 CoreML 流式：LiveSession(.stream, verbatim) 整段喂入，
        // committed phrases 自带起止时间；draft 在 flush 前为暂定文本，
        // 预识别段内直接定稿入时间线（实时路径见 processHaasStreamOnce）
        if loadedModel == .haasStream {
            guard let haas else { return nil }
            let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 }
                           / Float(max(chunk.count, 1)))
            guard rms > 0.005 else { return nil }
            await acquireHaas()
            defer { haasBusy = false }
            let start = Date()
            do {
                // 短 phrase 定稿：停顿 0.5s 或最长 8s 就断，phrase 起止即
                // 真实说话起止。默认配置(停顿1s/最长30s)整窗只出一句、
                // 跨度含静音/长音，断句只能按字数摊，一句挂 12-20s
                let live = try LiveSession(
                    transcriber: haas, method: .stream, mode: "verbatim",
                    phrases: PhraseConfig(pauseSeconds: 0.5, maxSeconds: 8,
                                          cutSearchSeconds: 0))
                // 分小块喂入模拟流式到达，step 增量解码
                let stepSamples = sampleRate / 4
                var idx = 0
                while idx < chunk.count {
                    let end = min(idx + stepSamples, chunk.count)
                    try live.push(Array(chunk[idx..<end]))
                    while try await live.step() {}
                    idx = end
                }
                _ = try await live.flush()
                let infer = Date().timeIntervalSince(start)
                // phrases 常整段一句：拆句 + 时间分配（与实时共用）
                var segments: [SegmentResult] = live.phrases.flatMap { phrase in
                    var text = (hallucinationFilter
                                ? Self.stripHallucination(phrase.text)
                                : Self.stripSpecialTokens(phrase.text))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    text = Self.stripInternalRepeat(text)
                    guard !text.isEmpty else { return [SegmentResult]() }
                    return Self.splitPhrase(text: text, start: phrase.startSeconds,
                                            end: max(phrase.endSeconds, phrase.startSeconds))
                }
                if segments.isEmpty {
                    let whole = Self.stripHallucination(live.text)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !whole.isEmpty else { return nil }
                    segments = [SegmentResult(
                        text: whole, start: 0,
                        end: Double(chunk.count) / Double(sampleRate))]
                }
                // 断句整理：按起始时间排序，时间戳夹回窗口范围，
                // 到点由时间线按 start 上屏（大窗口不整段挂屏）
                let chunkSeconds = Double(chunk.count) / Double(sampleRate)
                segments = segments
                    .map { seg in
                        var seg = seg
                        seg.start = min(max(seg.start, 0), chunkSeconds)
                        seg.end = min(max(seg.end, seg.start), chunkSeconds)
                        return seg
                    }
                    .sorted { $0.start < $1.start }
                logRawTranscribe("Haas流式 窗口=\(String(format: "%.0f", chunkSeconds))s phrases=\(live.phrases.count) 断句=\(segments.count) 文本=「\(String(live.text.prefix(60)))」 infer=\(String(format: "%.2f", infer))s")
                // 整批连续解码自带上下文（大窗口尤其），日志如实标注
                return (segments, infer, chunkSeconds > 10.5)
            } catch {
                logRawTranscribe("Haas流式识别抛错：\(error)", force: true)
                return nil
            }
        }
        // Qwen3-ASR（sherpa-onnx）：无 segment 时间戳，用窗口起止推算；
        // 无 prompt 上下文，靠现有去重/合并逻辑
        if loadedModel?.isSherpa ?? false {
            guard let sherpa else { return nil }
            let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 }
                           / Float(max(chunk.count, 1)))
            guard rms > 0.005 else { return nil }
            // VAD/能量门限：50ms 帧分析。活跃帧占比太低（大段静音里一点响动）
            // 或能量恒定无停顿（纯音乐/BGM 段，语音必有停顿与起伏）时跳过，
            // 压音乐段幻听。仅幻听过滤开时生效。
            if hallucinationFilter {
                let frame = sampleRate / 20
                var frameRMS: [Float] = []
                var idx = 0
                while idx + frame <= chunk.count {
                    let seg = chunk[idx..<(idx + frame)]
                    frameRMS.append(sqrt(seg.reduce(Float(0)) { $0 + $1 * $1 }
                                         / Float(frame)))
                    idx += frame
                }
                if frameRMS.count >= 20 {
                    let active = frameRMS.filter { $0 > 0.01 }.count
                    let activeRatio = Double(active) / Double(frameRMS.count)
                    let peak = frameRMS.max() ?? 0
                    let crest = rms > 0 ? peak / rms : 0
                    if activeRatio < 0.15 { return nil }
                    if activeRatio > 0.97 && crest < 1.8 && rms > 0.03 {
                        return nil
                    }
                }
            }
            let start = Date()
            let text = await Task.detached(priority: .userInitiated) {
                sherpa.decode(samples: chunk, sampleRate: 16000).text
            }.value
            let infer = Date().timeIntervalSince(start)
            var cleaned = (hallucinationFilter
                           ? Self.stripHallucination(text)
                           : Self.stripSpecialTokens(text))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let context { cleaned = Self.stripContextEcho(cleaned, context: context) }
            cleaned = Self.stripInternalRepeat(cleaned)
            guard !cleaned.isEmpty else { return nil }
            let chunkSeconds = Double(chunk.count) / Double(sampleRate)
            return ([SegmentResult(text: cleaned, start: 0, end: chunkSeconds)],
                    infer, false)
        }
        guard let whisper else { return nil }
        // 窗口能量过低（静音）直接跳过识别，不给幻听留机会
        let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(chunk.count, 1)))
        guard rms > 0.005 else { return nil }
        // prompt 只传上一句尾部（约 40 字）：传整句容易让模型复读前文
        // （如「まるで夢の景色のまるで夢の景色のように」）
        // kotoba 蒸馏模型（2 层解码器）对 prompt 上下文兼容性差，可能直接返回空：禁用
        let isKotoba = loadedModel?.isKotoba ?? false
        let promptText = isKotoba ? nil : context.map { String($0.suffix(40)) }
        var promptTokens: [Int]?
        if let promptText, !promptText.isEmpty, let tokenizer = whisper.tokenizer {
            promptTokens = Array(tokenizer.encode(text: promptText).suffix(60))
            if promptTokens?.isEmpty == true { promptTokens = nil }
        }
        let options = DecodingOptions(
            task: .transcribe,
            language: isKotoba ? "ja" : language.code,
            temperatureFallbackCount: 0,
            detectLanguage: !isKotoba && language == .auto,
            skipSpecialTokens: true,
            // kotoba 蒸馏模型不支持时间戳 token（alignment heads 不兼容），
            // 强制 withoutTimestamps，句子时间用窗口推算；其它模型需要 segment 时间戳
            withoutTimestamps: isKotoba,
            promptTokens: promptTokens
        )
        // 注意：不要收紧 noSpeech/logProb/compression 阈值——会触发
        // temperature fallback 多轮重试解码，字幕明显变慢（v0.1.3 教训）。
        // 幻听过滤按 segment 字段后处理，不影响解码轮次。
        let start = Date()
        let results: [TranscriptionResult]
        do {
            results = try await whisper.transcribe(audioArray: chunk, decodeOptions: options)
        } catch {
            logRawTranscribe("transcribe 抛错：\(error)")
            return nil
        }
        let infer = Date().timeIntervalSince(start)
        var segments = results.flatMap(\.segments)
        logRawTranscribe("segments=\(segments.count) 原始文本=「\(String(results.map(\.text).joined().prefix(60)))」"
            + segments.prefix(2).map { " [noSpeech=\(String(format: "%.2f", $0.noSpeechProb)) avgLogprob=\(String(format: "%.2f", $0.avgLogprob)) \($0.start)-\($0.end)s]" }.joined()
            + " rms=\(String(format: "%.4f", rms)) infer=\(String(format: "%.1f", infer))s model=\(loadedModel?.shortName ?? "?")")
        if hallucinationFilter {
            let before = segments.count
            segments = segments.filter { segment in
                !(segment.noSpeechProb > 0.6 && segment.avgLogprob > -0.5)
                    && segment.noSpeechProb <= 0.85
            }
            if segments.count < before {
                logRawTranscribe("幻听过滤丢弃 \(before - segments.count)/\(before) 段", force: segments.isEmpty)
            }
        }
        var droppedForSilence = false
        var cleaned: [SegmentResult] = segments.compactMap { segment in
            // segment 级能量：该句时间段内几乎无声的识别结果是幻听，丢弃
            let sIdx = max(Int(Double(segment.start) * Double(sampleRate)), 0)
            let eIdx = min(Int(Double(segment.end) * Double(sampleRate)), chunk.count)
            if eIdx > sIdx {
                let slice = chunk[sIdx..<eIdx]
                let segRms = sqrt(slice.reduce(Float(0)) { $0 + $1 * $1 }
                                  / Float(slice.count))
                if segRms < 0.003 {
                    droppedForSilence = true
                    return nil
                }
            }
            var text = (hallucinationFilter
                        ? Self.stripHallucination(segment.text)
                        : Self.stripSpecialTokens(segment.text))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // 上下文复读去重：结果以 prompt/上一句的尾部片段开头则剥离
            if let context {
                text = Self.stripContextEcho(text, context: context)
            }
            text = Self.stripInternalRepeat(text)
            guard !text.isEmpty, !text.contains("[BLANK_AUDIO]") else { return nil }
            // kotoba 等蒸馏模型无词级/segment 时间戳（起止为 0 或无效）：
            // 用窗口起止推算，保证上屏/淡出逻辑不坏
            let segStart = Double(segment.start), segEnd = Double(segment.end)
            let chunkSeconds = Double(chunk.count) / Double(sampleRate)
            if segEnd > segStart, segStart >= 0, segEnd <= chunkSeconds + 1 {
                return SegmentResult(text: text, start: segStart, end: segEnd)
            }
            return SegmentResult(text: text, start: 0, end: chunkSeconds)
        }
        if cleaned.isEmpty {
            // 因静音被丢弃的不走整段兜底，否则幻听又被捞回来
            if droppedForSilence { logRawTranscribe("segment 能量过滤全丢弃", force: true); return nil }
            // segment 全被过滤但整段文本可用时兜底一条（时间用整窗）
            var whole = Self.stripHallucination(results.map(\.text).joined())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let context { whole = Self.stripContextEcho(whole, context: context) }
            whole = Self.stripInternalRepeat(whole)
            guard !whole.isEmpty, !whole.contains("[BLANK_AUDIO]") else {
                logRawTranscribe("整段文本为空/BLANK_AUDIO，无字幕输出", force: true); return nil
            }
            cleaned = [SegmentResult(text: whole, start: 0, end: effectiveWindowSeconds)]
        }
        return (cleaned, infer, promptTokens != nil)
    }


    /// 整段一句拆成多句并分配时间：句末标点断句，过长句在读点
    /// （、）处再断；时长按字数加权（标点停顿加权），每句最短
    /// 0.9 秒、超限部分从长句回收，保证总时长不超 phrase 范围，
    /// 上屏节奏接近真实说话停顿而非整段一句挂 10 秒。
    /// 单字发音时长权重（拍）：汉字读音长、假名一拍、拉丁/数字短
    static func charSpeechWeight(_ ch: Character) -> Double {
        guard let scalar = ch.unicodeScalars.first else { return 1 }
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF: return 1.6  // 汉字
        case 0x3040...0x30FF: return 1.0                   // 假名
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return 0.6
        default: return 0.3                                // 标点/空格
        }
    }

    static func splitPhrase(text: String, start: Double, end: Double)
        -> [SegmentResult] {
        var parts: [String] = []
        var cur = ""
        for ch in text {
            cur.append(ch)
            if "。！？!?…".contains(ch) { parts.append(cur); cur = "" }
        }
        if !cur.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(cur) }
        // 过长单句在读点/助词后拆，避免一行挂太久读不完
        parts = parts.flatMap { part -> [String] in
            guard part.count > 16 else { return [part] }
            var out: [String] = []
            var c = ""
            for ch in part {
                c.append(ch)
                let breakable = ch == "、" || ch == "，"
                    || "はがをにへとてで".contains(ch)
                // 读点/助词后断；无可断处时 20 字硬断，防一句挂满整窗
                if (breakable && c.count >= 7) || c.count >= 20 {
                    out.append(c); c = ""
                }
            }
            if !c.isEmpty {
                if out.isEmpty || c.count >= 5 { out.append(c) }
                else { out[out.count - 1] += c }
            }
            return out
        }
        let span = max(end - start, 0)
        guard parts.count > 1, span > 0 else {
            // 单句也不占满 phrase 跨度（含静音/长音）：按字数封顶
            return [SegmentResult(text: text, start: start,
                                  end: min(end, start + sentenceDisplayCap(text)))]
        }
        // 权重按发音时长估：汉字约 1.6 拍、假名 1 拍、拉丁/数字
        // 0.6 拍，句末停顿加 3 拍；最短 0.9s 后按比例回收
        let weights = parts.map { part -> Double in
            part.reduce(0.0) { sum, ch in
                sum + Self.charSpeechWeight(ch)
            } + (hasSentenceFinalPunctuation(part) ? 3 : 1)
        }
        let totalWeight = weights.reduce(0, +)
        var durations = weights.map { span * $0 / totalWeight }
        let minDur = min(0.9, span / Double(parts.count))
        var deficit = 0.0
        for i in durations.indices where durations[i] < minDur {
            deficit += minDur - durations[i]
            durations[i] = minDur
        }
        if deficit > 0 {
            let donors = durations.indices.filter { durations[$0] > minDur }
            let donorTotal = donors.reduce(0) { $0 + durations[$1] - minDur }
            if donorTotal > 0 {
                for i in donors {
                    durations[i] -= deficit * (durations[i] - minDur) / donorTotal
                }
            }
        }
        // 起始按比例摊（近似真实说话点），结束按字数封顶：
        // phrase 跨度里的静音不算进句子显示时长，句间留自然空白，
        // 不再一句挂 12-20s、最后一句拉满到段尾
        var result: [SegmentResult] = []
        var t = start
        for (part, dur) in zip(parts, durations) {
            let cappedEnd = min(t + dur, t + sentenceDisplayCap(part), end)
            result.append(SegmentResult(text: part, start: t,
                                        end: max(cappedEnd, t + 0.6)))
            t += dur
        }
        return result
    }

    /// Haas 流式实时路径：持久 LiveSession 增量喂 PCM（约 0.8s 延迟），
    /// committed phrases 走正常待显示队列+正式翻译；openText 为 draft
    /// 暂定文本，小字预览并增量翻译（Google/苹果），定稿后替换。
    private func processHaasStreamOnce() async {
        guard let haas else { return }
        lock.lock()
        // 攒够约 0.25s 再喂，减少 step 调用；缓冲上限已在 enqueue 控制
        guard buffer.count >= sampleRate / 4 else { lock.unlock(); return }
        var samples = buffer
        var startTime = bufferStartVideoTime ?? videoTimeProvider()
        buffer.removeAll()
        bufferStartVideoTime = startTime + Double(samples.count) / Double(sampleRate)
        lock.unlock()
        // 积压丢弃：预识别开着时 worker 不跑实时、缓冲攒到 30s，
        // 关掉预识别后整段喂入只会识别出过期字幕被队列丢弃、长时间
        // 没字幕。落后播放位置 >6s 就只留最后约 4s 并重建会话。
        let playhead = videoTimeProvider()
        let audioEnd = startTime + Double(samples.count) / Double(sampleRate)
        if audioEnd < playhead - 6 || samples.count > sampleRate * 8 {
            let keep = min(samples.count, sampleRate * 4)
            let drop = samples.count - keep
            if drop > 0 {
                samples = Array(samples.suffix(keep))
                startTime += Double(drop) / Double(sampleRate)
                resetHaasLive()
                haasFedSamples = 0
                logRawTranscribe("Haas流式实时积压丢弃 \(String(format: "%.1f", Double(drop) / Double(sampleRate)))s 过期音频，从 \(String(format: "%.1f", startTime))s 继续", force: true)
            }
        }
        // seek 跳变（喂入位置与会话预期差 >2s）：重建会话防时间轴错位
        if haasLive != nil,
           abs(startTime - (haasLiveStartVideoTime
               + Double(haasFedSamples) / Double(sampleRate))) > 2 {
            resetHaasLive()
            haasFedSamples = 0
        }
        if haasLive == nil {
            do {
                // 短 phrase：停顿 0.6s 或最长 8s 就定稿（默认 1s/30s，
                // 连续对白+BGM 时几十秒不定稿、只有 draft 没正式字幕）
                haasLive = try LiveSession(
                    transcriber: haas, method: .stream, mode: "verbatim",
                    phrases: PhraseConfig(pauseSeconds: 0.6, maxSeconds: 8,
                                          cutSearchSeconds: 0))
                logRawTranscribe("Haas流式实时会话已创建 @\(String(format: "%.1f", startTime))s", force: true)
                haasLiveStartVideoTime = startTime
                haasFedSamples = 0
                haasCommittedCount = 0
            } catch {
                logRawTranscribe("Haas流式会话创建失败：\(error)", force: true)
                return
            }
        }
        guard let live = haasLive else { return }
        await acquireHaas()
        let inferStart = Date()
        do {
            try live.push(samples)
            haasFedSamples += samples.count
            while try await live.step() {}
        } catch {
            haasBusy = false
            logRawTranscribe("Haas流式 step 抛错：\(error)", force: true)
            resetHaasLive()
            haasFedSamples = 0
            return
        }
        haasBusy = false
        let infer = Date().timeIntervalSince(inferStart)
        // 新定稿句入队（整段一句先拆句，时间按停顿加权分配）
        let hadNewCommit = haasCommittedCount < live.phrases.count
        while haasCommittedCount < live.phrases.count {
            let phrase = live.phrases[haasCommittedCount]
            haasCommittedCount += 1
            var text = (hallucinationFilter
                        ? Self.stripHallucination(phrase.text)
                        : Self.stripSpecialTokens(phrase.text))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            text = Self.stripInternalRepeat(text)
            guard !text.isEmpty else { continue }
            let phraseStart = haasLiveStartVideoTime + phrase.startSeconds
            let phraseEnd = haasLiveStartVideoTime
                + max(phrase.endSeconds, phrase.startSeconds)
            if let accepted = lastRealtimeAccepted,
               phraseStart - accepted.start <= 15,
               Self.isRepeatLoop(accepted.text, text) { continue }
            lastRealtimeText = text
            lastRealtimeAccepted = (text, phraseStart)
            logRawTranscribe("Haas流式实时定稿「\(String(text.prefix(40)))」@\(String(format: "%.1f", phraseStart))-\(String(format: "%.1f", phraseEnd))s")
            for seg in Self.splitPhrase(text: text, start: phraseStart, end: phraseEnd) {
                let line = CaptionLine(original: seg.text, translated: nil,
                                       videoTime: seg.start,
                                       endTime: seg.end,
                                       inferSeconds: infer)
                // 分片喂实时领先播放约 2s：按句首视频时间定时上屏，
                // 不提前剧透；tap 实时句首已过则立即上屏
                let ahead = seg.start - videoTimeProvider()
                let release = Date().addingTimeInterval(
                    max(displayDelay, 0) + min(max(ahead, 0), 4))
                pending.append((line, release, Date()))
                addDebug(DebugEntry(id: line.id, videoTime: seg.start,
                                    original: seg.text, translated: nil,
                                    inferSeconds: infer, contextUsed: false,
                                    sentenceEnd: seg.end,
                                    windowStart: haasLiveStartVideoTime))
            }
        }
        // draft 预览（未定稿部分）
        var draft = live.openText.trimmingCharacters(in: .whitespacesAndNewlines)
        // 刚定稿且 draft 未变化（残留旧暂定文本）则清除，等新 draft
        if hadNewCommit, draft == streamDraft { draft = "" }
        setStreamDraft(draft)
        flushPending()
    }

    private func processOnce() async {
        guard enabled, whisper != nil || sherpa != nil || haas != nil else { return }
        if loadedModel == .haasStream {
            await processHaasStreamOnce()
            return
        }
        lock.lock()
        guard buffer.count >= windowSamples else { lock.unlock(); return }
        let chunk = Array(buffer.prefix(windowSamples))
        // 窗口在视频中的起始时间：缓冲首采样位置（无记录时用播放位置回推）
        let windowStart = bufferStartVideoTime
            ?? max(videoTimeProvider() - effectiveWindowSeconds, 0)
        buffer.removeFirst(windowSamples - overlapSamples)
        if let start = bufferStartVideoTime {
            bufferStartVideoTime = start + stepSeconds
        }
        let extraSeconds = Double(max(buffer.count - overlapSamples, 0)) / Double(sampleRate)
        let chunkEndWall = Date().addingTimeInterval(-extraSeconds)
        lock.unlock()

        guard let (segments, infer, ctx) = await transcribeChunk(
            chunk, context: contextEnabled ? lastRealtimeText : nil) else {
            // 静音窗：暂缓碎片后面没续句，等满一窗照常上屏
            if heldRealtime != nil { flushHeldRealtime(reason: "后续静音") }
            flushPending()
            return
        }
        for seg in segments {
            var segText = seg.text
            // 句子真实起止 = 窗口起始 + segment 相对时间
            var sentenceStart = max(windowStart + seg.start, 0)
            let sentenceEnd = max(windowStart + max(seg.end, seg.start), sentenceStart)
            // 暂缓碎片与本句的关系（与预识别同一策略）：本句包含碎片
            // 则只留更完整的一条；续句则合并后上屏；无关先放行碎片
            if let held = heldRealtime {
                if Self.isSimilar(held.text, segText) || segText.contains(held.text) {
                    heldRealtime = nil
                } else if Self.shouldMerge(prevText: held.text, prevEnd: held.end,
                                           nextStart: sentenceStart)
                            || (Self.endsWithParticle(held.text)
                                && sentenceStart - held.end < stepSeconds + 1.5) {
                    segText = held.text + segText
                    sentenceStart = held.start
                    heldRealtime = nil
                } else {
                    flushHeldRealtime(reason: "下一句无关")
                }
            }
            // 幻听循环：与上一句已接受文本相同/高度相似只保留第一条，
            // 后续丢弃；连续重复清上下文 prompt 防循环（与预识别同一规则）
            if let accepted = lastRealtimeAccepted,
               sentenceStart - accepted.start <= 15,
               Self.isRepeatLoop(accepted.text, segText) {
                realtimeDupStreak += 1
                if realtimeDupStreak >= 2 { lastRealtimeText = nil }
                continue
            }
            // 能并入待显示的上一句就合并（还没上屏，合并无闪烁）；
            // 已上屏的那条绝不改写，续句走暂缓/排队自然换句
            if mergeIntoPrevious(text: segText, start: sentenceStart, end: sentenceEnd) {
                realtimeDupStreak = 0
                let merged = pending.last?.line.original ?? segText
                lastRealtimeText = merged
                lastRealtimeAccepted = (merged, sentenceStart)
                continue
            }
            // 变体：与已上屏/待显示同句不同版本只留最完整一条——
            // 已上屏的不替换（只延长停留），待显示的可用更完整版替换
            if let shown = lines.last, Self.isSimilar(shown.original, segText) {
                if sentenceEnd > shown.endTime {
                    lines[lines.count - 1].endTime = sentenceEnd
                }
                realtimeDupStreak += 1
                if realtimeDupStreak >= 2 { lastRealtimeText = nil }
                continue
            }
            if let idx = pending.indices.last(where: {
                Self.isSimilar(pending[$0].line.original, segText)
            }) {
                if Self.completenessScore(segText)
                    > Self.completenessScore(pending[idx].line.original) {
                    pending[idx].line.original = segText
                    pending[idx].line.endTime = max(pending[idx].line.endTime, sentenceEnd)
                    pending[idx].line.translated = nil
                    pending[idx].line.translatedSource = nil
                    if let d = debugLog.firstIndex(where: { $0.id == pending[idx].line.id }) {
                        debugLog[d].original = segText
                        debugLog[d].translated = nil
                        debugLog[d].translatedSource = nil
                        debugLog[d].sentenceEnd = pending[idx].line.endTime
                    }
                }
                realtimeDupStreak += 1
                if realtimeDupStreak >= 2 { lastRealtimeText = nil }
                continue
            }
            realtimeDupStreak = 0
            lastRealtimeText = segText
            lastRealtimeAccepted = (segText, sentenceStart)
            // 碎片短句暂缓：等下一窗口合并/补全后再上屏，不单独闪现
            if Self.isFragment(segText) {
                heldRealtime = HeldCaption(text: segText, start: sentenceStart,
                                           end: sentenceEnd, infer: infer, ctx: ctx,
                                           windowStart: windowStart,
                                           chunkEndWall: chunkEndWall)
                continue
            }
            let line = CaptionLine(original: segText, translated: nil,
                                   videoTime: sentenceStart, endTime: sentenceEnd,
                                   inferSeconds: infer)
            pending.append((line, Date().addingTimeInterval(max(displayDelay, 0)), chunkEndWall))
            addDebug(DebugEntry(id: line.id, videoTime: sentenceStart,
                                original: segText, translated: nil,
                                inferSeconds: infer, contextUsed: ctx,
                                sentenceEnd: sentenceEnd, windowStart: windowStart))
        }
        flushPending()
    }

    /// 把碎片并入上一句（pending 或已上屏 lines + 对应日志），译文清空待重译。
    /// 返回 true 表示已合并，不再单独上屏。
    private func mergeIntoPrevious(text: String, start: Double, end: Double) -> Bool {
        func apply(id: UUID, mergedText: String) {
            if let idx = debugLog.firstIndex(where: { $0.id == id }) {
                debugLog[idx].original = mergedText
                debugLog[idx].translated = nil
                debugLog[idx].translatedSource = nil
                debugLog[idx].sentenceEnd = end
            }
        }
        if let last = pending.last,
           Self.shouldMerge(prevText: last.line.original, prevEnd: last.line.endTime,
                            nextStart: start) {
            let merged = last.line.original + text
            pending[pending.count - 1].line.original = merged
            pending[pending.count - 1].line.endTime = end
            pending[pending.count - 1].line.translated = nil
            pending[pending.count - 1].line.translatedSource = nil
            apply(id: last.line.id, mergedText: merged)
            return true
        }
        // 已上屏的那条不合并改写（观感：变体/续句不上屏替换），
        // 续句由调用方暂缓或排队，显示满最短时长后自然换句
        return false
    }
}

/// URLSession 下载代理：报已写字节，完成后把临时文件挪到稳定位置再回调
private final class FileDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    var session: URLSession?
    private let onProgress: @Sendable (Int64) -> Void
    private let completion: @Sendable (Result<URL, Error>) -> Void
    private var finished = false
    init(onProgress: @escaping @Sendable (Int64) -> Void,
         completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        self.onProgress = onProgress
        self.completion = completion
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            finish(.failure(NSError(domain: "kotoba-download", code: http.statusCode)))
            return
        }
        let stable = FileManager.default.temporaryDirectory
            .appendingPathComponent("kotoba-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: stable)
            finish(.success(stable))
        } catch { finish(.failure(error)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        session?.finishTasksAndInvalidate()
        completion(result)
    }
}

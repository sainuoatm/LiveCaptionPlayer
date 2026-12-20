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
}

enum CaptionDisplayMode: String, CaseIterable, Identifiable {
    case bilingual = "双语", chineseOnly = "仅中文", originalOnly = "仅原文"
    var id: String { rawValue }
}

enum WhisperModel: String, CaseIterable, Identifiable {
    case tiny = "openai_whisper-tiny"
    case base = "openai_whisper-base"
    case small = "openai_whisper-small"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .tiny: return "tiny（最快，约75MB）"
        case .base: return "base（均衡，约145MB）"
        case .small: return "small（中文较好，约465MB）"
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
    var displayDelay: Double = 0
    private var pending: [(line: CaptionLine, release: Date)] = []

    private let sampleRate = 16000
    private var windowSamples: Int { sampleRate * 4 }      // 4 秒窗口
    private var overlapSamples: Int { sampleRate * 4 / 5 } // 0.8 秒重叠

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
            lines.append(first.line)
            pending.removeFirst()
        }
        if lines.count > 2 { lines.removeFirst(lines.count - 2) }
    }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.flushPending()
                await self.processOnce()
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    private func processOnce() async {
        guard enabled, let whisper else { return }
        lock.lock()
        guard buffer.count >= windowSamples else { lock.unlock(); return }
        let chunk = Array(buffer.prefix(windowSamples))
        buffer.removeFirst(windowSamples - overlapSamples)
        lock.unlock()

        // 简单能量 VAD：太安静跳过，避免幻听字幕
        let rms = sqrt(chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(chunk.count))
        guard rms > 0.005 else { return }

        let options = DecodingOptions(
            task: .transcribe,
            language: language.code,
            detectLanguage: language == .auto
        )
        guard let results = try? await whisper.transcribe(audioArray: chunk, decodeOptions: options) else { return }
        let text = results.map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("[BLANK_AUDIO]") else { return }
        if lines.last?.original != text, pending.last?.line.original != text {
            pending.append((CaptionLine(original: text, translated: nil),
                            Date().addingTimeInterval(max(displayDelay, 0))))
        }
        flushPending()
    }
}

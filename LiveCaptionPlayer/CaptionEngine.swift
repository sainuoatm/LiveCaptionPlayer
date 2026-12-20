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

@MainActor
final class CaptionEngine: ObservableObject {
    @Published var lines: [CaptionLine] = []
    @Published var status: String = "模型未加载"
    @Published var isReady = false

    private var whisper: WhisperKit?
    private var loadedModel: WhisperModel?
    private var buffer: [Float] = []
    private let lock = NSLock()
    private var worker: Task<Void, Never>?
    var language: CaptionLanguage = .japanese
    var enabled = true

    private let sampleRate = 16000
    private var windowSamples: Int { sampleRate * 4 }      // 4 秒窗口
    private var overlapSamples: Int { sampleRate * 4 / 5 } // 0.8 秒重叠

    func loadModel(_ model: WhisperModel) async {
        guard loadedModel != model || whisper == nil else { return }
        status = "正在下载/加载模型 \(model.rawValue)…（首次需联网）"
        isReady = false
        do {
            whisper = try await WhisperKit(WhisperKitConfig(model: model.rawValue))
            loadedModel = model
            isReady = true
            status = "模型就绪"
            startWorkerIfNeeded()
        } catch {
            status = "模型加载失败：\(error.localizedDescription)"
        }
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
    }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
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
        if lines.last?.original != text {
            lines.append(CaptionLine(original: text, translated: nil))
            if lines.count > 2 { lines.removeFirst(lines.count - 2) }
        }
    }
}

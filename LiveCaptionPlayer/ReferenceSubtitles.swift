import Foundation

struct SRTEntry: Identifiable, Equatable {
    let id = UUID()
    var start: Double
    var end: Double
    var text: String
}

enum SRTParser {
    static func parse(_ content: String) -> [SRTEntry] {
        var entries: [SRTEntry] = []
        let blocks = content.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n").map(String.init)
            guard let timeIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timeIdx].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = seconds(parts[0]), let end = seconds(parts[1]) else { continue }
            let text = lines[(timeIdx + 1)...].joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            if !text.isEmpty {
                entries.append(SRTEntry(start: start, end: end, text: text))
            }
        }
        return entries.sorted { $0.start < $1.start }
    }

    private static func seconds(_ raw: String) -> Double? {
        // 00:01:11,200 或 00:01:11.200
        let s = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":").map(String.init)
        guard parts.count == 3,
              let h = Double(parts[0]), let m = Double(parts[1]),
              let sec = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + sec
    }
}

/// 参考字幕（官方 SRT），调试时与识别结果对照
@MainActor
final class ReferenceSubtitles: ObservableObject {
    @Published var original: [SRTEntry] = []
    @Published var translated: [SRTEntry] = []
    @Published var status: String = "未加载"
    @Published var isLoading = false

    static let artplayerOriginalURL = "https://artplayer.org/assets/sample/subtitle.jp.srt"
    static let artplayerTranslatedURL = "https://artplayer.org/assets/sample/subtitle.cn.srt"
    static let artplayerVideoURL = "https://artplayer.org/assets/sample/video.mp4"

    var isLoaded: Bool { !original.isEmpty || !translated.isEmpty }

    func load(originalURL: String, translatedURL: String) async {
        isLoading = true
        defer { isLoading = false }
        do {
            if !originalURL.isEmpty {
                original = SRTParser.parse(try await fetch(originalURL))
            }
            if !translatedURL.isEmpty {
                translated = SRTParser.parse(try await fetch(translatedURL))
            }
            status = "已加载：原文 \(original.count) 条 / 译文 \(translated.count) 条"
        } catch {
            status = "加载失败：\(error.localizedDescription)"
        }
    }

    func loadArtplayerSample() async {
        await load(originalURL: Self.artplayerOriginalURL,
                   translatedURL: Self.artplayerTranslatedURL)
    }

    func clear() {
        original = []; translated = []; status = "未加载"
    }

    private func fetch(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespaces)) else {
            throw URLError(.badURL)
        }
        let (data, _) = try await URLSession.shared.data(from: url)
        return String(decoding: data, as: UTF8.self)
    }

    func currentOriginal(at time: Double) -> String? {
        original.first { time >= $0.start && time <= $0.end }?.text
    }

    func currentTranslated(at time: Double) -> String? {
        translated.first { time >= $0.start && time <= $0.end }?.text
    }
}

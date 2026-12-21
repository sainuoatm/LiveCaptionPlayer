import Foundation

/// Google 网页版翻译（非官方接口）：日→中。
/// 带结果缓存、同句并发合并、并发上限与失败冷却；
/// 失败/超时/限流返回 nil，调用方自动切苹果翻译兜底。
actor GoogleTranslator {
    static let shared = GoogleTranslator()

    private var cache: [String: String] = [:]
    private var inFlight: [String: Task<String?, Never>] = [:]
    /// 限流/连续失败后的冷却截止时间，冷却期内直接返回 nil 走苹果
    private var cooldownUntil: Date?
    private var consecutiveFailures = 0
    /// 并发上限信号量（简单计数 + 等待队列）
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let maxConcurrent = 3

    /// 返回译文与失败原因（冷却/请求失败），调用方日志注明兜底原因
    func translate(_ text: String) async -> (text: String?, failure: String?) {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return (nil, "空文本") }
        if let hit = cache[key] { return (hit, nil) }
        if let cooldownUntil, Date() < cooldownUntil {
            let remain = Int(cooldownUntil.timeIntervalSinceNow)
            return (nil, "Google冷却中（连续失败限流，剩余\(remain)s）")
        }
        if let task = inFlight[key] {
            let v = await task.value
            return (v, v == nil ? "Google请求失败/超时" : nil)
        }

        let task = Task<String?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.perform(key)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        if let result {
            cache[key] = result
            if cache.count > 500 { cache.removeAll() }
            consecutiveFailures = 0
        } else {
            consecutiveFailures += 1
            // 连续失败 3 次冷却 60 秒，避免被限流时反复打接口
            if consecutiveFailures >= 3 {
                cooldownUntil = Date().addingTimeInterval(60)
                consecutiveFailures = 0
            }
        }
        return (result, result == nil ? "Google请求失败/超时" : nil)
    }

    private func acquire() async {
        if running < maxConcurrent {
            running += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
        running += 1
    }

    private func release() {
        running -= 1
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        }
    }

    private func perform(_ text: String) async -> String? {
        await acquire()
        defer { release() }

        var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        comps.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "ja"),
            URLQueryItem(name: "tl", value: "zh-CN"),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text),
        ]
        guard let url = comps.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
                         + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            // 返回形如 [[["译文","原文",...],...],...]，拼接所有分段译文
            guard let root = try JSONSerialization.jsonObject(with: data) as? [Any],
                  let segments = root.first as? [Any] else { return nil }
            var out = ""
            for seg in segments {
                if let pair = seg as? [Any], let piece = pair.first as? String {
                    out += piece
                }
            }
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            return nil
        }
    }
}

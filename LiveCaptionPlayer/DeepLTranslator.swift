import Foundation
import Security

/// DeepL API 翻译：日→中。key 存 Keychain，不进日志。
/// Free key 以 :fx 结尾走 api-free.deepl.com，Pro 走 api.deepl.com。
/// 无 key / 失败 / 超时返回 nil，调用方走 Google、苹果兜底。
actor DeepLTranslator {
    static let shared = DeepLTranslator()

    private var cache: [String: String] = [:]
    private var cooldownUntil: Date?
    private var consecutiveFailures = 0

    /// context：前文原文（不翻译、只供参考消歧），走 DeepL
    /// 官方 context 参数；无前文时与旧请求完全一致
    func translate(_ text: String,
                   context: String? = nil) async -> (text: String?, failure: String?) {
        let trimmedContext = context?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let textKey = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = textKey + "\u{1}" + (trimmedContext ?? "")
        guard !textKey.isEmpty else { return (nil, "空文本") }
        guard let apiKey = DeepLKeychain.load(), !apiKey.isEmpty else {
            return (nil, "DeepL未填key")
        }
        if let hit = cache[key] { return (hit, nil) }
        if let cooldownUntil, Date() < cooldownUntil {
            let remain = Int(cooldownUntil.timeIntervalSinceNow)
            return (nil, "DeepL冷却中（剩余\(remain)s）")
        }
        let host = apiKey.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
        var req = URLRequest(url: URL(string: "https://\(host)/v2/translate")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "text": [textKey],
            "source_lang": "JA",
            "target_lang": "ZH-HANS",
        ]
        if let trimmedContext, !trimmedContext.isEmpty {
            body["context"] = trimmedContext
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                registerFailure()
                return (nil, "DeepL HTTP \(code)")
            }
            struct Resp: Decodable {
                struct T: Decodable { let text: String }
                let translations: [T]
            }
            let decoded = try JSONDecoder().decode(Resp.self, from: data)
            guard let text = decoded.translations.first?.text, !text.isEmpty else {
                registerFailure()
                return (nil, "DeepL返回为空")
            }
            cache[key] = text
            if cache.count > 500 { cache.removeAll() }
            consecutiveFailures = 0
            return (text, nil)
        } catch {
            registerFailure()
            return (nil, "DeepL请求失败/超时")
        }
    }


    /// 批量翻译：一窗预识别可一次产出十几句，逐句串行请求译文必然
    /// 跟不上上屏（日志译文最终都有、画面却只有日语）。DeepL text
    /// 数组一次请求整批返回；context 用整批共同前文。
    /// 返回与输入等长的数组，失败项为 nil（调用方逐句兜底）。
    func translateBatch(_ texts: [String],
                        context: String? = nil) async -> [String?] {
        guard texts.count > 1 else {
            if let t = texts.first {
                return [await translate(t, context: context).text]
            }
            return []
        }
        let trimmedContext = context?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var results: [String?] = Array(repeating: nil, count: texts.count)
        var missIdx: [Int] = []
        var missTexts: [String] = []
        for (i, t) in texts.enumerated() {
            let k = t.trimmingCharacters(in: .whitespacesAndNewlines)
                + "\u{1}" + (trimmedContext ?? "")
            if let hit = cache[k] { results[i] = hit }
            else { missIdx.append(i); missTexts.append(t) }
        }
        guard !missTexts.isEmpty else { return results }
        guard let apiKey = DeepLKeychain.load(), !apiKey.isEmpty else {
            return results
        }
        if let cooldownUntil, Date() < cooldownUntil { return results }
        let host = apiKey.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
        var req = URLRequest(url: URL(string: "https://\(host)/v2/translate")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "text": missTexts,
            "source_lang": "JA",
            "target_lang": "ZH-HANS",
        ]
        if let trimmedContext, !trimmedContext.isEmpty {
            body["context"] = trimmedContext
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { registerFailure(); return results }
            struct Resp: Decodable {
                struct T: Decodable { let text: String }
                let translations: [T]
            }
            let decoded = try JSONDecoder().decode(Resp.self, from: data)
            for (j, idx) in missIdx.enumerated()
            where j < decoded.translations.count {
                let text = decoded.translations[j].text
                guard !text.isEmpty else { continue }
                results[idx] = text
                let k = missTexts[j]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    + "\u{1}" + (trimmedContext ?? "")
                cache[k] = text
            }
            if cache.count > 500 { cache.removeAll() }
            consecutiveFailures = 0
        } catch {
            registerFailure()
        }
        return results
    }

    private func registerFailure() {
        consecutiveFailures += 1
        if consecutiveFailures >= 3 {
            cooldownUntil = Date().addingTimeInterval(60)
            consecutiveFailures = 0
        }
    }
}

/// DeepL API key 的 Keychain 存取（不进 UserDefaults/日志）
enum DeepLKeychain {
    private static let service = "com.huahua.LiveCaptionPlayer.deepl"
    private static let account = "apiKey"

    static func save(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        delete()
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

extension DeepLTranslator {
    /// 测试 key：发一句测试翻译 + 查 usage 额度，返回可读结果（不含 key）
    func testKey() async -> String {
        guard let apiKey = DeepLKeychain.load(), !apiKey.isEmpty else {
            return "未保存 key，请先填入并保存"
        }
        let host = apiKey.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
        let result = await translate("こんにちは、テストです")
        var lines: [String] = []
        if let text = result.text {
            lines.append("✓ 可用，测试译文：\(text)")
        } else {
            lines.append("✗ 失败：\(result.failure ?? "未知原因")")
        }
        var req = URLRequest(url: URL(string: "https://\(host)/v2/usage")!)
        req.timeoutInterval = 5
        req.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
        if let (data, response) = try? await URLSession.shared.data(for: req),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let used = obj["character_count"] as? Int,
           let limit = obj["character_limit"] as? Int {
            lines.append("额度已用 \(used) / \(limit) 字符")
        }
        return lines.joined(separator: "\n")
    }
}

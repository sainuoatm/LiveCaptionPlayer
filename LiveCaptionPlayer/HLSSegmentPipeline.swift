import AudioToolbox
import CommonCrypto
import Foundation

/// HLS 分片音频管线：加密 HLS 在 AVPlayerItem 里不暴露音频轨
/// （真机日志：音频轨数=0、tap 挂不上、实时捕获拿不到 PCM），
/// 预识别的 AVAssetReader 对 HLS 也 isReadable=false。
/// 这里绕开 AVPlayer，自己解析 m3u8、下载分片、AES-128 解密、
/// 从 TS 里提取 AAC ADTS 帧并解码成 16kHz 单声道 PCM，
/// 喂给现有预识别管线（时间线按分片累计时长对齐）。
///
/// 只提前下载提前量范围内的分片（并发上限 3），解码后缓存少量
/// 分片 PCM（上限约 16 个），识别完随播放推进淘汰，控制流量与内存。

struct HLSError: Error, CustomStringConvertible {
    var code: Int
    var message: String
    /// 可重试的瞬时错误（分片/密钥下载失败等）
    var transient: Bool = false
    var description: String { "HLS code=\(code) \(message)" }
}

private struct HLSKey {
    var uri: URL
    /// 显式 IV（16 字节）；nil 时用分片 media sequence 拼 IV
    var iv: Data?
}

private struct HLSSegment {
    var index: Int            // 在播放列表中的序号（0 起）
    var sequence: Int         // media sequence（算 IV 用）
    var uri: URL
    var duration: Double
    var startTime: Double     // 累计起始时间（秒）
    var key: HLSKey?
    var byteRange: (offset: Int64, length: Int64)?
}

final class HLSAudioSource: @unchecked Sendable {
    private let playlistURL: URL
    private let headers: [String: String]
    private let session: URLSession

    private var segments: [HLSSegment] = []
    private var totalDuration: Double = 0
    private var isLive = false
    private var playlistLoaded = false
    private var keyCache: [String: Data] = [:]
    /// 已解码分片 PCM 缓存（index -> 16kHz mono Float32），上限淘汰
    private var pcmCache: [Int: [Float]] = [:]
    private let sampleRate = 16000
    /// fetchSamples 串行门：预识别下一段音频并行预取/seek 重取/
    /// 实时分片喂音频可能并发调用，内部缓存字典非线程安全，必须串行
    private let gateLock = NSLock()
    private var gateBusy = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireGate() async {
        await withCheckedContinuation { cont in
            gateLock.lock()
            if !gateBusy {
                gateBusy = true
                gateLock.unlock()
                cont.resume()
            } else {
                gateWaiters.append(cont)
                gateLock.unlock()
            }
        }
    }

    private func releaseGate() {
        gateLock.lock()
        if gateWaiters.isEmpty {
            gateBusy = false
            gateLock.unlock()
        } else {
            let next = gateWaiters.removeFirst()
            gateLock.unlock()
            next.resume()
        }
    }

    init(url: URL, headers: [String: String]) {
        self.playlistURL = url
        self.headers = headers
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: config)
    }

    static func isHLS(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "m3u8"
            || url.absoluteString.lowercased().contains(".m3u8")
    }

    // MARK: - 对外入口

    /// 取 [from, to] 时间范围的 16kHz 单声道 PCM。
    /// 到片尾时返回较短数组；from 超出总时长返回空数组。
    func fetchSamples(from: Double, to: Double) async throws -> [Float] {
        await acquireGate()
        defer { releaseGate() }
        try await ensurePlaylist(covering: to)
        guard !segments.isEmpty else {
            throw HLSError(code: 1, message: "媒体播放列表没有分片")
        }
        if !isLive, from >= totalDuration { return [] }
        let wanted = segments.filter {
            $0.startTime + $0.duration > from && $0.startTime < to
        }
        guard let first = wanted.first else {
            if isLive {
                throw HLSError(code: 2, message: "直播流分片尚未生成（目标 \(Int(from))s）",
                               transient: true)
            }
            return []
        }
        // 并发下载+解码缺失分片，上限 3
        let missing = wanted.filter { pcmCache[$0.index] == nil }
        if !missing.isEmpty {
            let decoded = try await decodeSegments(missing)
            for (index, pcm) in decoded { pcmCache[index] = pcm }
            trimCache(keepingFrom: first.index)
        }
        // 拼接并按 [from, to] 裁剪（首分片内偏移按累计时长换算）
        var samples: [Float] = []
        for segment in wanted {
            guard let pcm = pcmCache[segment.index] else { continue }
            samples.append(contentsOf: pcm)
        }
        let headTrim = max(Int((from - first.startTime) * Double(sampleRate)), 0)
        if headTrim > 0 {
            samples = headTrim < samples.count ? Array(samples.dropFirst(headTrim)) : []
        }
        let maxCount = Int(max(to - from, 0) * Double(sampleRate))
        if samples.count > maxCount { samples = Array(samples.prefix(maxCount)) }
        return samples
    }

    private func trimCache(keepingFrom index: Int) {
        // 只保留当前分片起约 16 个（提前量 60s 也够），其余释放
        let keep = Set(index..<(index + 16))
        pcmCache = pcmCache.filter { keep.contains($0.key) }
    }

    // MARK: - 播放列表解析

    private func ensurePlaylist(covering time: Double) async throws {
        if playlistLoaded {
            // 直播流：目标超出已解析范围时重新拉播放列表
            if isLive, time > totalDuration {
                try await loadPlaylist()
            }
            return
        }
        try await loadPlaylist()
        playlistLoaded = true
    }

    private func loadPlaylist() async throws {
        var url = playlistURL
        var text = try await fetchText(url, what: "播放列表")
        guard text.contains("#EXTM3U") else {
            // 200 但不是播放列表：多半是登录页/反代错误页，
            // 把开头片段记进日志（脱敏 URL + 片段）方便定位
            let snippet = String(text.prefix(120))
                .replacingOccurrences(of: "\n", with: " ")
            throw HLSError(code: 23,
                           message: "播放列表内容不是 m3u8 url=\(PlaybackURLSanitizer.describe(url)) 开头=\(snippet)")
        }
        // 主播放列表：优先独立音频 rendition（流量小），否则最高码率变体
        if text.contains("#EXT-X-STREAM-INF") || text.contains("#EXT-X-MEDIA:") {
            guard let variant = Self.pickVariant(text, base: url) else {
                throw HLSError(code: 3, message: "主播放列表里没有可用的变体流")
            }
            url = variant
            text = try await fetchText(url, what: "媒体播放列表")
            if text.contains("#EXT-X-STREAM-INF") {
                // 极少数嵌套主列表，再选一层
                guard let inner = Self.pickVariant(text, base: url) else {
                    throw HLSError(code: 3, message: "嵌套主播放列表里没有可用的变体流")
                }
                url = inner
                text = try await fetchText(url, what: "媒体播放列表")
            }
        }
        if text.contains("#EXT-X-MAP") {
            throw HLSError(code: 4, message: "fMP4（EXT-X-MAP）分片暂不支持，只支持 TS 分片")
        }
        let parsed = try Self.parseMediaPlaylist(text, base: url)
        segments = parsed.segments
        totalDuration = parsed.totalDuration
        isLive = parsed.isLive
        // 直播流刷新后旧分片序号会变，缓存整体失效
        if isLive { pcmCache.removeAll() }
    }

    /// 主播放列表选流：有独立音频 rendition 用音频，否则最高 BANDWIDTH 变体
    private static func pickVariant(_ text: String, base: URL) -> URL? {
        var audioURI: URL?
        var best: (bandwidth: Int, uri: URL)?
        var pendingBandwidth: Int?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                if attrs["TYPE"] == "AUDIO", let uri = attrs["URI"],
                   let resolved = URL(string: uri, relativeTo: base)?.absoluteURL {
                    audioURI = resolved
                }
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                pendingBandwidth = Int(attrs["BANDWIDTH"] ?? "") ?? 0
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let bandwidth = pendingBandwidth,
                   let resolved = URL(string: line, relativeTo: base)?.absoluteURL {
                    if best == nil || bandwidth > best!.bandwidth {
                        best = (bandwidth, resolved)
                    }
                }
                pendingBandwidth = nil
            }
        }
        return audioURI ?? best?.uri
    }

    private static func parseMediaPlaylist(_ text: String, base: URL) throws
        -> (segments: [HLSSegment], totalDuration: Double, isLive: Bool) {
        var result: [HLSSegment] = []
        var sequence = 0
        var currentKey: HLSKey?
        var pendingDuration: Double?
        var pendingByteRange: (offset: Int64, length: Int64)?
        var lastByteRangeEnd: Int64 = 0
        var startTime = 0.0
        var sawEndList = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = attrs["METHOD"] ?? "NONE"
                if method == "NONE" {
                    currentKey = nil
                } else if method == "AES-128" {
                    guard let uriString = attrs["URI"],
                          let uri = URL(string: uriString, relativeTo: base)?.absoluteURL else {
                        throw HLSError(code: 5, message: "EXT-X-KEY 缺少密钥 URI")
                    }
                    var iv: Data?
                    if let ivString = attrs["IV"] {
                        iv = parseHexIV(ivString)
                        if iv == nil {
                            throw HLSError(code: 6, message: "EXT-X-KEY 的 IV 无法解析：\(ivString)")
                        }
                    }
                    currentKey = HLSKey(uri: uri, iv: iv)
                } else {
                    throw HLSError(code: 7, message: "不支持的加密方式 \(method)（只支持 AES-128）")
                }
            } else if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count)
                    .split(separator: ",").first.map(String.init) ?? ""
                pendingDuration = Double(value)
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let value = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                let parts = value.split(separator: "@")
                if let length = Int64(parts.first ?? "") {
                    let offset = parts.count > 1 ? (Int64(parts[1]) ?? lastByteRangeEnd)
                        : lastByteRangeEnd
                    pendingByteRange = (offset: offset, length: length)
                    lastByteRangeEnd = offset + length
                }
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                sawEndList = true
            } else if !line.isEmpty, !line.hasPrefix("#") {
                guard let duration = pendingDuration else { continue }
                guard let uri = URL(string: line, relativeTo: base)?.absoluteURL else {
                    throw HLSError(code: 8, message: "分片 URI 无法解析：\(line)")
                }
                result.append(HLSSegment(
                    index: result.count,
                    sequence: sequence + result.count,
                    uri: uri,
                    duration: duration,
                    startTime: startTime,
                    key: currentKey,
                    byteRange: pendingByteRange))
                startTime += duration
                pendingDuration = nil
                pendingByteRange = nil
            }
        }
        guard !result.isEmpty else {
            throw HLSError(code: 9, message: "媒体播放列表解析不到分片（可能不是 HLS 或需要登录）")
        }
        return (result, startTime, !sawEndList)
    }

    /// 解析 m3u8 属性串：KEY=value,KEY="带逗号的值"（引号内逗号不切分）
    private static func parseAttributes(_ string: String) -> [String: String] {
        var attrs: [String: String] = [:]
        var current = ""
        var inQuotes = false
        var parts: [String] = []
        for ch in string {
            if ch == "\"" { inQuotes.toggle() }
            if ch == ",", !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        for part in parts {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(part[part.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            attrs[key] = value
        }
        return attrs
    }

    private static func parseHexIV(_ string: String) -> Data? {
        var hex = string.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") { hex = String(hex.dropFirst(2)) }
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var data = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        // IV 不足 16 字节时左补零（规范要求 128 位）
        if data.count < 16 {
            data = Data(repeating: 0, count: 16 - data.count) + data
        }
        return Data(data.suffix(16))
    }

    // MARK: - 下载

    private func fetchData(_ url: URL, what: String,
                           byteRange: (offset: Int64, length: Int64)? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        // 带播放器的请求头（Referer/Cookie/UA），避免防盗链 403
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        if let byteRange {
            let end = byteRange.offset + byteRange.length - 1
            request.setValue("bytes=\(byteRange.offset)-\(end)", forHTTPHeaderField: "Range")
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw HLSError(code: 10,
                           message: "\(what)下载失败 url=\(PlaybackURLSanitizer.describe(url)) 错误=\(PlaybackURLSanitizer.describe(error))",
                           transient: true)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw HLSError(code: 11,
                           message: "\(what)下载失败 HTTP \(http.statusCode) url=\(PlaybackURLSanitizer.describe(url))",
                           transient: http.statusCode >= 500)
        }
        return data
    }

    private func fetchText(_ url: URL, what: String) async throws -> String {
        let data = try await fetchData(url, what: what)
        guard let text = String(data: data, encoding: .utf8) else {
            throw HLSError(code: 12, message: "\(what)不是 UTF-8 文本（可能被防盗链拦截）")
        }
        return text
    }

    private func fetchKey(_ key: HLSKey) async throws -> Data {
        if let cached = keyCache[key.uri.absoluteString] { return cached }
        let data: Data
        do {
            data = try await fetchData(key.uri, what: "AES-128 密钥")
        } catch let error as HLSError {
            throw HLSError(code: 13, message: "密钥获取失败：\(error.message)",
                           transient: error.transient)
        }
        guard data.count == 16 else {
            throw HLSError(code: 14, message: "密钥长度异常（\(data.count) 字节，应为 16）")
        }
        keyCache[key.uri.absoluteString] = data
        return data
    }

    // MARK: - 分片解码（并发上限 3）

    private func decodeSegments(_ list: [HLSSegment]) async throws -> [(Int, [Float])] {
        var results: [(Int, [Float])] = []
        var cursor = 0
        while cursor < list.count {
            let batch = Array(list[cursor..<min(cursor + 3, list.count)])
            cursor += batch.count
            let batchResults = try await withThrowingTaskGroup(
                of: (Int, [Float]).self) { group in
                for segment in batch {
                    group.addTask { [self] in
                        (segment.index, try await decodeSegment(segment))
                    }
                }
                var collected: [(Int, [Float])] = []
                for try await item in group { collected.append(item) }
                return collected
            }
            results.append(contentsOf: batchResults)
        }
        return results
    }

    private func decodeSegment(_ segment: HLSSegment) async throws -> [Float] {
        var data = try await fetchData(segment.uri, what: "分片#\(segment.index)",
                                       byteRange: segment.byteRange)
        if let key = segment.key {
            let keyData = try await fetchKey(key)
            let iv = key.iv ?? Self.sequenceIV(segment.sequence)
            data = try Self.decryptAES128CBC(data, key: keyData, iv: iv)
        }
        let frames = try Self.extractAACFrames(data)
        guard !frames.isEmpty else {
            throw HLSError(code: 15, message: "分片#\(segment.index) 里没有 AAC 音频帧")
        }
        return try AACDecoder.decode(frames: frames)
    }

    /// 无显式 IV 时：media sequence 作为 128 位大端整数
    private static func sequenceIV(_ sequence: Int) -> Data {
        var iv = Data(repeating: 0, count: 16)
        var value = UInt64(max(sequence, 0)).bigEndian
        withUnsafeBytes(of: &value) { bytes in
            iv.replaceSubrange(8..<16, with: bytes)
        }
        return iv
    }

    private static func decryptAES128CBC(_ data: Data, key: Data, iv: Data) throws -> Data {
        let capacity = data.count + kCCBlockSizeAES128
        var out = [UInt8](repeating: 0, count: capacity)
        var outLength = 0
        let status = out.withUnsafeMutableBufferPointer { outBytes in
            data.withUnsafeBytes { dataBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, kCCKeySizeAES128,
                                ivBytes.baseAddress,
                                dataBytes.baseAddress, data.count,
                                outBytes.baseAddress, capacity, &outLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw HLSError(code: 16,
                           message: "AES-128 解密失败（CCCrypt status=\(status)，密钥或 IV 可能不对）")
        }
        return Data(out.prefix(outLength))
    }

    // MARK: - TS / ADTS 解析

    struct AACFrame {
        var data: Data          // 去掉 ADTS 头的 AAC 原始帧
        var sampleRate: Int
        var channels: Int
        var profile: Int        // AAC profile（1=LC）
        var sampleRateIndex: Int
    }

    /// 从分片数据提取 AAC 帧：支持 MPEG-TS（PES 重组）与裸 ADTS
    static func extractAACFrames(_ data: Data) throws -> [AACFrame] {
        let bytes = [UInt8](data)
        if bytes.count >= 2, bytes[0] == 0x47, bytes.count % 188 == 0 {
            return try extractFromTS(bytes)
        }
        // 裸 ADTS 流
        let frames = parseADTS(bytes)
        if frames.isEmpty {
            throw HLSError(code: 17,
                           message: "分片既不是 MPEG-TS 也不是 ADTS（前两字节 \(bytes.prefix(2).map { String(format: "%02x", $0) }.joined())）")
        }
        return frames
    }

    private static func extractFromTS(_ bytes: [UInt8]) throws -> [AACFrame] {
        var pmtPID: Int?
        var audioPID: Int?
        var audioStreamType: Int?
        var seenStreamTypes: [Int] = []
        var pesPayload = Data()
        var inAudioPES = false

        func flushPES() -> [AACFrame] {
            defer { pesPayload.removeAll() }
            return parseADTS([UInt8](pesPayload))
        }
        var frames: [AACFrame] = []

        var offset = 0
        while offset + 188 <= bytes.count {
            defer { offset += 188 }
            guard bytes[offset] == 0x47 else { continue }
            let payloadStart = bytes[offset + 1] & 0x40 != 0
            let pid = (Int(bytes[offset + 1] & 0x1F) << 8) | Int(bytes[offset + 2])
            let adaptationControl = (bytes[offset + 3] >> 4) & 0x3
            var payloadOffset = offset + 4
            if adaptationControl == 2 || adaptationControl == 3 {
                // 跳过 adaptation field
                payloadOffset += 1 + Int(bytes[offset + 4])
            }
            guard adaptationControl != 2, payloadOffset < offset + 188 else { continue }
            let payload = Array(bytes[payloadOffset..<(offset + 188)])

            if pid == 0 {
                // PAT：找 PMT PID
                var p = payloadStart ? 1 + Int(payload.first ?? 0) : 0
                guard p + 12 <= payload.count, payload[p] == 0x00 else { continue }
                let sectionLength = (Int(payload[p + 1] & 0x0F) << 8) | Int(payload[p + 2])
                let sectionEnd = min(p + 3 + sectionLength - 4, payload.count)
                p += 8
                while p + 4 <= sectionEnd {
                    let programNumber = (Int(payload[p]) << 8) | Int(payload[p + 1])
                    let entryPID = (Int(payload[p + 2] & 0x1F) << 8) | Int(payload[p + 3])
                    if programNumber != 0 { pmtPID = entryPID }
                    p += 4
                }
            } else if let pmt = pmtPID, pid == pmt {
                // PMT：找音频流（0x0F=AAC ADTS，0x11=AAC LATM 暂不支持）
                var p = payloadStart ? 1 + Int(payload.first ?? 0) : 0
                guard p + 12 <= payload.count, payload[p] == 0x02 else { continue }
                let sectionLength = (Int(payload[p + 1] & 0x0F) << 8) | Int(payload[p + 2])
                let sectionEnd = min(p + 3 + sectionLength - 4, payload.count)
                let programInfoLength = (Int(payload[p + 10] & 0x0F) << 8) | Int(payload[p + 11])
                p += 12 + programInfoLength
                while p + 5 <= sectionEnd {
                    let streamType = Int(payload[p])
                    let elementaryPID = (Int(payload[p + 1] & 0x1F) << 8) | Int(payload[p + 2])
                    let esInfoLength = (Int(payload[p + 3] & 0x0F) << 8) | Int(payload[p + 4])
                    seenStreamTypes.append(streamType)
                    if streamType == 0x0F {
                        audioPID = elementaryPID
                        audioStreamType = streamType
                    } else if streamType == 0x11, audioPID == nil {
                        audioStreamType = streamType
                    }
                    p += 5 + esInfoLength
                }
            } else if let audio = audioPID, pid == audio {
                if payloadStart {
                    // 新 PES 开始：先把上一个 PES 的帧收掉
                    if inAudioPES { frames.append(contentsOf: flushPES()) }
                    inAudioPES = true
                    // PES 头：00 00 01 stream_id(1) length(2) [flags...]
                    guard payload.count >= 9,
                          payload[0] == 0, payload[1] == 0, payload[2] == 1 else {
                        inAudioPES = false
                        continue
                    }
                    let streamID = payload[3]
                    if (0xC0...0xDF).contains(streamID) {
                        // 音频 PES：跳过可选头（3 字节 flags + header data）
                        let headerDataLength = Int(payload[8])
                        let dataStart = 9 + headerDataLength
                        if dataStart < payload.count {
                            pesPayload.append(contentsOf: payload[dataStart...])
                        }
                    } else {
                        inAudioPES = false
                    }
                } else if inAudioPES {
                    pesPayload.append(contentsOf: payload)
                }
            }
        }
        if inAudioPES { frames.append(contentsOf: flushPES()) }
        if audioPID == nil {
            if audioStreamType == 0x11 {
                throw HLSError(code: 18, message: "音频是 AAC LATM（stream_type 0x11），暂不支持，只支持 ADTS（0x0F）")
            }
            let types = seenStreamTypes.map { String(format: "0x%02x", $0) }.joined(separator: "/")
            throw HLSError(code: 19,
                           message: "TS 里没有 AAC 音轨（stream_type: \(types.isEmpty ? "未解析到 PMT" : types)）")
        }
        return frames
    }

    private static let sampleRates = [96000, 88200, 64000, 48000, 44100, 32000,
                                      24000, 22050, 16000, 12000, 11025, 8000, 7350]

    /// 解析 ADTS 帧序列，返回去掉帧头的 AAC 原始帧
    static func parseADTS(_ bytes: [UInt8]) -> [AACFrame] {
        var frames: [AACFrame] = []
        var i = 0
        while i + 7 <= bytes.count {
            // 同步字 0xFFF
            guard bytes[i] == 0xFF, bytes[i + 1] & 0xF0 == 0xF0 else {
                i += 1
                continue
            }
            let protectionAbsent = bytes[i + 1] & 0x01 != 0
            let profile = Int(bytes[i + 2] >> 6) + 1
            let sampleRateIndex = Int((bytes[i + 2] >> 2) & 0x0F)
            let channels = (Int(bytes[i + 2] & 0x01) << 2) | Int(bytes[i + 3] >> 6)
            let frameLength = (Int(bytes[i + 3] & 0x03) << 11)
                | (Int(bytes[i + 4]) << 3) | Int(bytes[i + 5] >> 5)
            let headerLength = protectionAbsent ? 7 : 9
            guard sampleRateIndex < sampleRates.count, frameLength > headerLength,
                  i + frameLength <= bytes.count else {
                i += 1
                continue
            }
            frames.append(AACFrame(
                data: Data(bytes[(i + headerLength)..<(i + frameLength)]),
                sampleRate: sampleRates[sampleRateIndex],
                channels: max(channels, 1),
                profile: profile,
                sampleRateIndex: sampleRateIndex))
            i += frameLength
        }
        return frames
    }
}

/// AAC 原始帧 -> 16kHz 单声道 Float32 PCM（AudioConverter，含重采样）
enum AACDecoder {
    static func decode(frames: [HLSAudioSource.AACFrame]) throws -> [Float] {
        guard let first = frames.first else { return [] }
        var source = AudioStreamBasicDescription(
            mSampleRate: Double(first.sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(first.channels),
            mBitsPerChannel: 0,
            mReserved: 0)
        var destination = AudioStreamBasicDescription(
            mSampleRate: 16000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0)
        var converter: AudioConverterRef?
        var status = AudioConverterNew(&source, &destination, &converter)
        guard status == noErr, let converter else {
            throw HLSError(code: 20, message: "AudioConverter 创建失败（status=\(status)）")
        }
        defer { AudioConverterDispose(converter) }
        // magic cookie = AudioSpecificConfig（profile/采样率索引/声道）
        var cookie: [UInt8] = [
            UInt8((first.profile << 3) | (first.sampleRateIndex >> 1)),
            UInt8(((first.sampleRateIndex & 1) << 7) | (first.channels << 3)),
        ]
        status = AudioConverterSetProperty(
            converter, kAudioConverterDecompressionMagicCookie,
            UInt32(cookie.count), &cookie)
        // 部分系统版本不接受 cookie 也不影响解码，失败不中断

        var feeder = FrameFeeder(frames: frames)
        var output: [Float] = []
        // 预估输出采样数：帧数 * 1024 * 16000/源采样率，留余量
        let estimated = Int(Double(frames.count * 1024) * 16000.0
                            / Double(first.sampleRate)) + 4096
        output.reserveCapacity(estimated)
        let chunkFrames: UInt32 = 8192
        var chunk = [Float](repeating: 0, count: Int(chunkFrames))
        while true {
            var ioFrames = chunkFrames
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: chunkFrames * 4,
                    mData: nil))
            let fillStatus = chunk.withUnsafeMutableBufferPointer { pointer -> OSStatus in
                bufferList.mBuffers.mData = UnsafeMutableRawPointer(pointer.baseAddress)
                return withUnsafeMutablePointer(to: &feeder) { feederPointer in
                    AudioConverterFillComplexBuffer(
                        converter, feederCallback, feederPointer,
                        &ioFrames, &bufferList, nil)
                }
            }
            if ioFrames > 0 {
                output.append(contentsOf: chunk.prefix(Int(ioFrames)))
            }
            if fillStatus == feederDoneStatus || ioFrames == 0 {
                break
            }
            guard fillStatus == noErr else {
                throw HLSError(code: 21, message: "AAC 解码失败（AudioConverter status=\(fillStatus)）")
            }
        }
        guard !output.isEmpty else {
            throw HLSError(code: 22, message: "AAC 解码输出为空（帧数 \(frames.count)）")
        }
        return output
    }

    /// 输入回调返回的「帧已喂完」标记（自定义 OSStatus）
    fileprivate static let feederDoneStatus: OSStatus = 0x4C43_5044 // "LCPD"

    fileprivate struct FrameFeeder {
        var frames: [HLSAudioSource.AACFrame]
        var nextIndex = 0
        /// 当前帧数据需在回调返回后仍有效，持有引用防释放
        var currentData: Data?
        var packetDescription = AudioStreamPacketDescription()
    }

    private static let feederCallback: AudioConverterComplexInputDataProc = {
        _, ioNumberDataPackets, ioData, outPacketDescription, userData in
        guard let userData else {
            ioNumberDataPackets.pointee = 0
            return feederDoneStatus
        }
        let feeder = userData.assumingMemoryBound(to: FrameFeeder.self)
        guard feeder.pointee.nextIndex < feeder.pointee.frames.count else {
            ioNumberDataPackets.pointee = 0
            return feederDoneStatus
        }
        let frame = feeder.pointee.frames[feeder.pointee.nextIndex]
        feeder.pointee.nextIndex += 1
        feeder.pointee.currentData = frame.data
        feeder.pointee.packetDescription = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 1024,
            mDataByteSize: UInt32(frame.data.count))
        ioNumberDataPackets.pointee = 1
        ioData.pointee.mNumberBuffers = 1
        frame.data.withUnsafeBytes { bytes in
            ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(
                mutating: bytes.baseAddress)
        }
        ioData.pointee.mBuffers.mDataByteSize = UInt32(frame.data.count)
        ioData.pointee.mBuffers.mNumberChannels = UInt32(frame.channels)
        outPacketDescription?.pointee = withUnsafeMutablePointer(
            to: &feeder.pointee.packetDescription) { $0 }
        return noErr
    }
}

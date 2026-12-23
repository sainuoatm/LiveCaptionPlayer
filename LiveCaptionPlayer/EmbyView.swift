import SwiftUI
import UIKit
import Security

/// Emby 支持：多服务器配置（名称/地址/账号，token 按服务器存 Keychain）、
/// 海报墙媒体库、影视详情页（简介/季集/播放），播放走现有播放器+字幕
/// 管线（PlaybackInfo 协商直链或 HLS 转码）。旧单服务器配置
/// （embyServer/embyUsername + Keychain token/userId）首次启动自动迁移
/// 为服务器列表第一项并保持登录，不用重新登录。token 不进日志/缓存键/历史。
struct EmbyServerConfig: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var url: String
    var username: String
}

@MainActor
final class EmbyClient: ObservableObject {
    @Published var servers: [EmbyServerConfig] = []
    @Published var activeServerId: String?
    /// 当前服务器地址/账号（与 active 配置同步，登录表单与内部 base 共用）
    @Published var server = ""
    @Published var username = ""
    @Published var isLoggedIn = false
    @Published var busy = false
    @Published var error: String?

    private var token: String?
    private var userId: String?
    private var deviceId: String {
        if let id = UserDefaults.standard.string(forKey: "embyDeviceId") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "embyDeviceId")
        return id
    }
    var activeServer: EmbyServerConfig? {
        servers.first { $0.id == activeServerId } ?? servers.first
    }
    private func normalizedBase(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        for suffix in ["/web/index.html", "/web", "/index.html"] where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
        }
        while s.hasSuffix("/") { s.removeLast() }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") { s = "http://" + s }
        return s
    }
    private var base: String { normalizedBase(server) }
    private var authHeader: String {
        "MediaBrowser Client=\"Subly\", Device=\"iPhone\", DeviceId=\"\(deviceId)\", Version=\"1.0\""
    }

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "embyServers"),
           let saved = try? JSONDecoder().decode([EmbyServerConfig].self, from: data) {
            servers = saved
            activeServerId = defaults.string(forKey: "embyActiveServerId")
                ?? saved.first?.id
        } else if let legacyURL = defaults.string(forKey: "embyServer"),
                  !legacyURL.isEmpty {
            // 平滑迁移：旧单服务器成为列表第一项，旧 token/userId 复制到
            // 按服务器的 Keychain 键（旧键保留，可回滚），保持登录态
            let legacyUser = defaults.string(forKey: "embyUsername") ?? ""
            let migrated = EmbyServerConfig(
                id: "migrated-1",
                name: Self.displayName(for: legacyURL),
                url: legacyURL, username: legacyUser)
            servers = [migrated]
            activeServerId = migrated.id
            if let t = EmbyKeychain.load("token") {
                EmbyKeychain.save("token-\(migrated.id)", t)
            }
            if let u = EmbyKeychain.load("userId") {
                EmbyKeychain.save("userId-\(migrated.id)", u)
            }
            persistServers()
        }
        if let active = activeServer {
            activeServerId = active.id
            applyActive(active)
        }
    }

    static func displayName(for url: String) -> String {
        var s = url
        for prefix in ["http://", "https://"] where s.hasPrefix(prefix) {
            s = String(s.dropFirst(prefix.count))
        }
        let host = s.split(separator: "/").first.map(String.init) ?? s
        return host.isEmpty ? "Emby 服务器" : "Emby · \(host)"
    }

    private func persistServers() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: "embyServers")
        }
        UserDefaults.standard.set(activeServerId, forKey: "embyActiveServerId")
    }

    /// 把某台服务器设为当前：同步地址/账号，载入它的 token/userId
    private func applyActive(_ config: EmbyServerConfig) {
        server = config.url
        username = config.username
        token = EmbyKeychain.load("token-\(config.id)")
        userId = EmbyKeychain.load("userId-\(config.id)")
        isLoggedIn = token != nil && userId != nil && !config.url.isEmpty
        // 旧键同步当前服务器，兼容旧版本回滚
        UserDefaults.standard.set(config.url, forKey: "embyServer")
        UserDefaults.standard.set(config.username, forKey: "embyUsername")
    }

    func switchServer(_ config: EmbyServerConfig) {
        activeServerId = config.id
        error = nil
        applyActive(config)
        persistServers()
    }

    func deleteServer(_ config: EmbyServerConfig) {
        EmbyKeychain.delete("token-\(config.id)")
        EmbyKeychain.delete("userId-\(config.id)")
        servers.removeAll { $0.id == config.id }
        if activeServerId == config.id {
            if let next = servers.first {
                activeServerId = next.id
                applyActive(next)
            } else {
                activeServerId = nil
                server = ""; username = ""
                token = nil; userId = nil; isLoggedIn = false
                EmbyKeychain.delete("token"); EmbyKeychain.delete("userId")
                UserDefaults.standard.removeObject(forKey: "embyServer")
                UserDefaults.standard.removeObject(forKey: "embyUsername")
            }
        }
        persistServers()
    }

    /// 退出当前服务器登录（保留配置，下次免输地址账号）
    func logout() {
        if let id = activeServer?.id {
            EmbyKeychain.delete("token-\(id)")
            EmbyKeychain.delete("userId-\(id)")
        }
        EmbyKeychain.delete("token"); EmbyKeychain.delete("userId")
        token = nil; userId = nil; isLoggedIn = false
    }

    /// 登录探测：自动尝试直连与反代 /emby 前缀，成功返回命中的地址与凭据。
    /// 失败时 error 显示 HTTP 状态码+响应摘要（401=账号密码，404=路径/端口）。
    private func authenticate(url rawURL: String, user rawUser: String,
                              password: String) async
        -> (resolvedURL: String, token: String, userId: String)? {
        let user = rawUser.trimmingCharacters(in: .whitespaces)
        let root = normalizedBase(rawURL)
        var candidates = [root]
        if !root.hasSuffix("/emby") { candidates.append(root + "/emby") }
        var lastError = "登录失败"
        for cand in candidates {
            guard let url = URL(string: cand + "/Users/AuthenticateByName") else {
                lastError = "服务器地址无效：\(cand)"; continue
            }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")
            req.httpBody = try? JSONSerialization.data(
                withJSONObject: ["Username": user, "Pw": password])
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                if code == 200 {
                    let auth = try JSONDecoder().decode(AuthResponse.self, from: data)
                    return (cand, auth.AccessToken, auth.User.Id)
                }
                let body = String(data: data.prefix(200), encoding: .utf8) ?? ""
                if code == 401 || code == 403 {
                    error = "账号或密码错误（HTTP \(code)）\(body.isEmpty ? "" : "：\(body)")"
                    return nil
                }
                lastError = "HTTP \(code) @ \(url.path)\(body.isEmpty ? "" : "：\(body)")"
            } catch let e as URLError {
                error = "连接失败（\(e.code.rawValue)）：\(e.localizedDescription)。局域网地址请确认已允许本地网络权限（设置→隐私与安全性→本地网络→Subly），且手机与服务器同一 Wi-Fi。"
                return nil
            } catch {
                lastError = "登录异常：\(error.localizedDescription)"
            }
        }
        error = "登录失败：\(lastError)。已尝试直连与 /emby 前缀，请核对地址端口（Emby 默认 8096）。"
        return nil
    }

    /// 添加服务器并登录：登录成功才保存配置并切换为当前
    func addServer(name: String, url: String, username user: String,
                   password: String) async -> Bool {
        busy = true; error = nil
        defer { busy = false }
        guard let auth = await authenticate(url: url, user: user,
                                            password: password) else { return false }
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let config = EmbyServerConfig(
            id: UUID().uuidString,
            name: trimmedName.isEmpty ? Self.displayName(for: auth.resolvedURL) : trimmedName,
            url: auth.resolvedURL,
            username: user.trimmingCharacters(in: .whitespaces))
        EmbyKeychain.save("token-\(config.id)", auth.token)
        EmbyKeychain.save("userId-\(config.id)", auth.userId)
        servers.append(config)
        activeServerId = config.id
        applyActive(config)
        persistServers()
        return true
    }

    /// 编辑服务器：改名/地址/账号；填了密码则重新登录验证，
    /// 地址或账号变了又没填密码时清掉旧 token 要求重新登录
    func updateServer(_ config: EmbyServerConfig, name: String, url: String,
                      username user: String, password: String) async -> Bool {
        busy = true; error = nil
        defer { busy = false }
        var updated = config
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        updated.name = trimmedName.isEmpty ? Self.displayName(for: url) : trimmedName
        updated.username = user.trimmingCharacters(in: .whitespaces)
        if !password.isEmpty {
            guard let auth = await authenticate(url: url, user: user,
                                                password: password) else { return false }
            updated.url = auth.resolvedURL
            EmbyKeychain.save("token-\(config.id)", auth.token)
            EmbyKeychain.save("userId-\(config.id)", auth.userId)
        } else {
            let newURL = normalizedBase(url)
            if newURL != normalizedBase(config.url)
                || updated.username != config.username {
                EmbyKeychain.delete("token-\(config.id)")
                EmbyKeychain.delete("userId-\(config.id)")
            }
            updated.url = newURL
        }
        if let idx = servers.firstIndex(where: { $0.id == config.id }) {
            servers[idx] = updated
        }
        if activeServerId == config.id { applyActive(updated) }
        persistServers()
        return true
    }

    /// 给已保存但未登录的当前服务器登录
    func loginCurrent(password: String) async -> Bool {
        guard let active = activeServer else { return false }
        return await updateServer(active, name: active.name, url: active.url,
                                  username: active.username, password: password)
    }

    private func get<T: Decodable>(_ path: String,
                                   query: [String: String] = [:]) async throws -> T {
        var comps = URLComponents(string: base + path)!
        if !query.isEmpty {
            comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var req = URLRequest(url: comps.url!)
        if let token { req.setValue(token, forHTTPHeaderField: "X-Emby-Token") }
        req.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else {
            let body = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw NSError(domain: "Emby", code: code,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(code) \(path) \(body)"])
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static let itemFields =
        "MediaSources,Overview,ProductionYear,CommunityRating,OfficialRating,RunTimeTicks,Genres,ChildCount"

    /// 继续观看（原型）：Emby Resume 接口，失败静默为空
    func resumeItems() async -> [EmbyItem] {
        let r: ItemsResponse? = try? await get(
            "/Users/\(userId ?? "")/Items/Resume",
            query: ["Fields": Self.itemFields, "Limit": "20",
                    "MediaTypes": "Video"])
        return r?.Items ?? []
    }

    func libraries() async throws -> [EmbyItem] {
        let r: ItemsResponse = try await get("/Users/\(userId ?? "")/Views")
        return r.Items
    }

    func items(parentId: String?, search: String = "") async throws -> [EmbyItem] {
        var q = ["Recursive": search.isEmpty ? "false" : "true",
                 "Fields": Self.itemFields,
                 "SortBy": "SortName",
                 "SortOrder": "Ascending", "Limit": "300"]
        if let parentId { q["ParentId"] = parentId }
        if !search.isEmpty {
            q["SearchTerm"] = search
            q["IncludeItemTypes"] = "Movie,Episode,Series"
        }
        let r: ItemsResponse = try await get("/Users/\(userId ?? "")/Items", query: q)
        return r.Items
    }

    /// 详情页拉全字段（列表已带大部分，详情再补一次保证简介/评分齐全）
    func itemDetail(_ id: String) async throws -> EmbyItem {
        try await get("/Users/\(userId ?? "")/Items/\(id)",
                      query: ["Fields": Self.itemFields])
    }

    func posterURL(_ item: EmbyItem, maxHeight: Int = 450) -> URL? {
        guard item.ImageTags?["Primary"] != nil, let token else { return nil }
        return URL(string: "\(base)/Items/\(item.Id)/Images/Primary?maxHeight=\(maxHeight)&api_key=\(token)")
    }

    func backdropURL(_ item: EmbyItem) -> URL? {
        guard let token else { return nil }
        if item.BackdropImageTags?.isEmpty == false {
            return URL(string: "\(base)/Items/\(item.Id)/Images/Backdrop/0?maxWidth=1000&api_key=\(token)")
        }
        return posterURL(item, maxHeight: 700)
    }

    /// 播放请求头：X-Emby-Token + 带 Token 的 MediaBrowser 双头
    /// （Emby 官方客户端同款）+ UA。注意 AVPlayer 对 HLS 分片是否
    /// 透传自定义头不可靠，鉴权不能只靠头——URL 里必须自带
    /// api_key/PlaySessionId（absolute/buildURL 保证补齐）。
    private var playHeaders: [String: String] {
        var h = ["User-Agent": "Subly/1.0 (iPhone; iOS)"]
        if let token {
            h["X-Emby-Token"] = token
            let withToken = "MediaBrowser Client=\"Subly\", Device=\"iPhone\", DeviceId=\"\(deviceId)\", Version=\"1.0\", Token=\"\(token)\""
            h["X-Emby-Authorization"] = withToken
            h["Authorization"] = withToken
        } else {
            h["X-Emby-Authorization"] = authHeader
            h["Authorization"] = authHeader
        }
        return h
    }

    /// 播放地址协商结果：url + 请求头 + 可进调试日志的诊断串
    /// （协商成败/HTTP、源能力、选用哪条 URL、探活状态、脱敏 URL）。
    /// 旧版 PlaybackInfo 失败被 try? 静默吞掉、直接走手拼兜底，
    /// 播不了时日志里什么都没有，无从定位。
    struct PlayTarget {
        var url: String
        var headers: [String: String]
        var diagnostic: String
    }

    /// 先走官方 PlaybackInfo 协商（按目标模式声明 Enable*，让服务器
    /// 给出对应形态的 URL），在全部 MediaSources 里优先选目标形态，
    /// 缺失时退到服务器给的另一条 URL，最后才手拼。选定后探活一次：
    /// 目标 URL 回 4xx/5xx 且有备选时自动换备选再探。探活只读
    /// 播放列表/首字节，不下载媒体本体。
    func playURL(_ item: EmbyItem, hls: Bool) async -> PlayTarget {
        let headers = playHeaders
        var diag: [String] = [
            "Emby播放协商 模式=\(hls ? "HLS转码" : "直链")",
            "条目=\(item.Name) id=\(item.Id)",
            "服务器=\(PlaybackURLSanitizer.describe(base))",
            "登录态 token=\(token == nil ? "无!" : "有") userId=\(userId == nil ? "无!" : "有")",
            "容器=\(item.MediaSources?.first?.Container ?? "未知")",
        ]
        var candidates: [(kind: String, url: String)] = []
        var sessionId: String?
        var sourceId = item.MediaSources?.first?.Id ?? item.Id
        do {
            let info = try await playbackInfo(item, hls: hls)
            sessionId = info.PlaySessionId
            let sources = info.MediaSources ?? []
            diag.append("PlaybackInfo=成功 PlaySessionId=\(sessionId == nil ? "缺失!" : "有") 源数=\(sources.count)")
            for (i, src) in sources.enumerated() {
                diag.append("源\(i) id=\(src.Id ?? "-") 容器=\(src.Container ?? "-") DirectPlay=\(src.SupportsDirectPlay.map { $0 ? "true" : "false" } ?? "-") DirectStream=\(src.SupportsDirectStream.map { $0 ? "true" : "false" } ?? "-") Transcoding=\(src.SupportsTranscoding.map { $0 ? "true" : "false" } ?? "-") 转码协议=\(src.TranscodingSubProtocol ?? "-") TranscodingUrl=\(src.TranscodingUrl == nil ? "无" : "有") DirectStreamUrl=\(src.DirectStreamUrl == nil ? "无" : "有")")
            }
            if let first = sources.first, let sid = first.Id { sourceId = sid }
            // 优先目标形态；服务器没给目标形态时用另一条服务器 URL，
            // 绝不先手拼（旧版直链模式缺 DirectStreamUrl 就手拼
            // static 原文件，AVPlayer 解不了的编码直接黑屏；
            // HLS 模式缺 TranscodingUrl 同理手拼缺参 master）
            let preferred = hls ? sources.compactMap(\.TranscodingUrl)
                                : sources.compactMap(\.DirectStreamUrl)
            let fallback = hls ? sources.compactMap(\.DirectStreamUrl)
                               : sources.compactMap(\.TranscodingUrl)
            for u in preferred where !u.isEmpty {
                candidates.append((hls ? "服务器TranscodingUrl" : "服务器DirectStreamUrl",
                                   absolute(u, playSessionId: sessionId)))
            }
            for u in fallback where !u.isEmpty {
                candidates.append((hls ? "服务器DirectStreamUrl(兜底)" : "服务器TranscodingUrl(兜底)",
                                   absolute(u, playSessionId: sessionId)))
            }
        } catch {
            diag.append("PlaybackInfo=失败 \(PlaybackURLSanitizer.describe(error))（将手拼兜底）")
        }
        candidates.append(("手拼兜底", buildURL(
            item, hls: hls, mediaSourceId: sourceId,
            playSessionId: sessionId ?? UUID().uuidString)))
        // 去重保序
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0.url).inserted }

        for (index, cand) in candidates.enumerated() {
            let probe = await probePlayable(cand.url, headers: headers)
            diag.append("候选\(index + 1) \(cand.kind) url=\(PlaybackURLSanitizer.describe(cand.url)) 探活=\(probe.summary)")
            if probe.ok || index == candidates.count - 1 {
                diag.append("选用=\(cand.kind)")
                return PlayTarget(url: cand.url, headers: headers,
                                  diagnostic: "[" + diag.joined(separator: "；") + "]")
            }
            diag.append("候选\(index + 1) 探活失败，换下一候选")
        }
        // candidates 恒非空（手拼兜底），走到这里仅为满足编译器
        let last = candidates[candidates.count - 1]
        return PlayTarget(url: last.url, headers: headers,
                          diagnostic: "[" + diag.joined(separator: "；") + "]")
    }

    /// 服务器返回的相对/绝对 URL 归一化到当前配置的服务器地址：
    /// - 相对路径拼 base（base 可能带 /emby 反代前缀）
    /// - 服务器已带 /emby 前缀而 base 也有时去重，避免 /emby/emby
    /// - 绝对 URL 但 origin 与配置不同（服务器自报内网 IP/localhost
    ///   与用户填的反代域名不一致）时改写 origin，保留路径与参数
    /// - 补齐缺失的 api_key/DeviceId/PlaySessionId（AVPlayer 拉
    ///   HLS 分片不保证带自定义头，URL 自带鉴权是硬要求）
    private func absolute(_ path: String, playSessionId: String?) -> String {
        var raw = path.trimmingCharacters(in: .whitespaces)
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            if let comps = URLComponents(string: raw),
               let baseComps = URLComponents(string: base),
               comps.host != baseComps.host || comps.port != baseComps.port
                || comps.scheme != baseComps.scheme {
                var fixed = comps
                fixed.scheme = baseComps.scheme
                fixed.host = baseComps.host
                fixed.port = baseComps.port
                // base 带路径前缀（如 /emby）而服务器路径不带时补上
                let prefix = baseComps.path
                if !prefix.isEmpty, prefix != "/",
                   !fixed.path.hasPrefix(prefix + "/"), fixed.path != prefix {
                    fixed.path = prefix + fixed.path
                }
                raw = fixed.string ?? raw
            }
        } else {
            var rel = raw.hasPrefix("/") ? raw : "/" + raw
            if base.hasSuffix("/emby"), rel.hasPrefix("/emby/") {
                rel = String(rel.dropFirst("/emby".count))
            }
            raw = base + rel
        }
        return ensuringAuthParams(raw, playSessionId: playSessionId)
    }

    private func ensuringAuthParams(_ urlString: String,
                                    playSessionId: String?) -> String {
        guard var comps = URLComponents(string: urlString) else { return urlString }
        var items = comps.queryItems ?? []
        func has(_ name: String) -> Bool {
            items.contains { $0.name.lowercased() == name.lowercased() }
        }
        if let token, !has("api_key"), !has("ApiKey") {
            items.append(URLQueryItem(name: "api_key", value: token))
        }
        if !has("DeviceId") {
            items.append(URLQueryItem(name: "DeviceId", value: deviceId))
        }
        if let playSessionId, !has("PlaySessionId") {
            items.append(URLQueryItem(name: "PlaySessionId", value: playSessionId))
        }
        comps.queryItems = items
        return comps.string ?? urlString
    }

    /// 手拼兜底（协商失败/服务器没给 URL 时）：参数按 Emby
    /// DynamicHls 必填项补齐——旧版缺 Container（官方必填）、
    /// VideoBitrate/AudioBitrate/TranscodingMaxAudioChannels，
    /// 直链缺文件扩展名（AVPlayer 靠扩展名+MIME 判类型，无扩展名
    /// 的 /stream 经常直接判不支持）。
    private func buildURL(_ item: EmbyItem, hls: Bool,
                          mediaSourceId: String,
                          playSessionId: String?) -> String {
        var items = [
            URLQueryItem(name: "DeviceId", value: deviceId),
            URLQueryItem(name: "MediaSourceId", value: mediaSourceId),
        ]
        if let token { items.append(URLQueryItem(name: "api_key", value: token)) }
        if let playSessionId {
            items.append(URLQueryItem(name: "PlaySessionId", value: playSessionId))
        }
        let path: String
        if hls {
            items += [
                URLQueryItem(name: "Container", value: "ts"),
                URLQueryItem(name: "VideoCodec", value: "h264"),
                URLQueryItem(name: "AudioCodec", value: "aac"),
                URLQueryItem(name: "VideoBitrate", value: "20000000"),
                URLQueryItem(name: "AudioBitrate", value: "384000"),
                URLQueryItem(name: "TranscodingMaxAudioChannels", value: "2"),
                URLQueryItem(name: "SegmentContainer", value: "ts"),
                URLQueryItem(name: "MinSegments", value: "1"),
                URLQueryItem(name: "BreakOnNonKeyFrames", value: "True"),
                URLQueryItem(name: "h264-profile",
                             value: "high,main,baseline,constrainedbaseline"),
                URLQueryItem(name: "h264-level", value: "52"),
            ]
            path = "/Videos/\(item.Id)/master.m3u8"
        } else {
            items.append(URLQueryItem(name: "Static", value: "true"))
            let ext = (item.MediaSources?.first?.Container ?? "mp4")
                .lowercased()
                .split(separator: ",").first.map(String.init) ?? "mp4"
            let safeExt = ["mp4", "mov", "m4v", "mkv", "ts", "webm"].contains(ext)
                ? ext : "mp4"
            path = "/Videos/\(item.Id)/stream.\(safeExt)"
        }
        var comps = URLComponents(string: base + path)
        comps?.queryItems = items
        return comps?.string ?? (base + path)
    }

    /// 探活：HLS 读 master 并跟一层 variant 到媒体列表，记录
    /// HTTP 状态与分片 URL 是否自带 api_key/PlaySessionId（分片
    /// 鉴权形态直接决定 AVPlayer 能否拉流）；直链发 Range 首字节
    /// 请求只看状态。超时 12 秒，失败不抛错、只进诊断。
    private func probePlayable(_ urlString: String,
                               headers: [String: String])
        async -> (ok: Bool, summary: String) {
        guard let url = URL(string: urlString) else {
            return (false, "URL无效")
        }
        let isHLS = url.pathExtension.lowercased() == "m3u8"
        do {
            let (status, ctype, text) = try await probeFetch(
                url, headers: headers, range: isHLS ? nil : "bytes=0-1",
                maxBytes: isHLS ? 262_144 : 1024)
            var summary = "HTTP \(status) 类型=\(ctype ?? "-")"
            guard (200...299).contains(status) else {
                return (false, summary)
            }
            if isHLS {
                guard text.contains("#EXTM3U") else {
                    return (false, summary + " 但内容不是m3u8（前80字：\(String(text.prefix(80)).replacingOccurrences(of: "\n", with: " ")))")
                }
                summary += " master正常"
                // 跟一层 variant，确认媒体列表与分片鉴权形态
                if text.contains("#EXT-X-STREAM-INF"),
                   let variant = Self.firstPlaylistURI(text),
                   let variantURL = URL(string: variant, relativeTo: url)?.absoluteURL {
                    let v = try await probeFetch(variantURL, headers: headers,
                                                 range: nil, maxBytes: 262_144)
                    summary += "；variant HTTP \(v.status)"
                    guard (200...299).contains(v.status),
                          v.text.contains("#EXTM3U") else {
                        return (false, summary + " variant不可用")
                    }
                    summary += "；" + Self.segmentAuthSummary(v.text)
                } else {
                    summary += "；" + Self.segmentAuthSummary(text)
                }
            }
            return (true, summary)
        } catch {
            return (false, "请求失败 \(PlaybackURLSanitizer.describe(error))")
        }
    }

    private static func firstPlaylistURI(_ playlist: String) -> String? {
        for rawLine in playlist.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty, !line.hasPrefix("#") { return line }
        }
        return nil
    }

    private static func segmentAuthSummary(_ mediaPlaylist: String) -> String {
        guard let seg = firstPlaylistURI(mediaPlaylist) else {
            return "媒体列表无分片行!"
        }
        let lower = seg.lowercased()
        return "分片=\(String(PlaybackURLSanitizer.describe(seg).prefix(80)))… api_key=\(lower.contains("api_key=") || lower.contains("apikey=") ? "有" : "无") PlaySessionId=\(lower.contains("playsessionid=") ? "有" : "无")"
    }

    /// 只读状态与有限字节的 GET（bytes 流，读够即断，不下媒体本体）
    private func probeFetch(_ url: URL, headers: [String: String],
                            range: String?, maxBytes: Int) async throws
        -> (status: Int, contentType: String?, text: String) {
        var req = URLRequest(url: url, timeoutInterval: 12)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let http = resp as? HTTPURLResponse
        var data = Data()
        data.reserveCapacity(min(maxBytes, 65_536))
        for try await byte in bytes {
            data.append(byte)
            if data.count >= maxBytes { break }
        }
        return (http?.statusCode ?? -1,
                http?.value(forHTTPHeaderField: "Content-Type"),
                String(data: data, encoding: .utf8) ?? "")
    }

    private func playbackInfo(_ item: EmbyItem, hls: Bool) async throws
        -> PlaybackInfoResponse {
        var comps = URLComponents(string: base + "/Items/\(item.Id)/PlaybackInfo")!
        comps.queryItems = [URLQueryItem(name: "UserId", value: userId ?? "")]
        var req = URLRequest(url: comps.url!, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in playHeaders { req.setValue(v, forHTTPHeaderField: k) }
        // 字幕一律声明 External（含 ass/ssa）：Subly 用 AI 字幕，
        // 不需要 Emby 字幕；若只声明 srt，默认轨是 ass/pgs 时服务器
        // 会走烧录转码（SubtitleMethod=Encode），NAS 上首分片迟迟
        // 不出，表现为一直播不了。SubtitleStreamIndex=-1 再兜一层。
        let profile: [String: Any] = [
            "Name": "Subly iOS",
            "MaxStreamingBitrate": 40_000_000,
            "MaxStaticBitrate": 40_000_000,
            "DirectPlayProfiles": [[
                "Container": "mp4,mov,m4v", "Type": "Video",
                "VideoCodec": "h264,hevc", "AudioCodec": "aac,mp3"]],
            "TranscodingProfiles": [[
                "Container": "ts", "Type": "Video",
                "VideoCodec": "h264", "AudioCodec": "aac",
                "Protocol": "hls", "Context": "Streaming",
                "MaxAudioChannels": "2",
                "MinSegments": 1, "SegmentLength": 6,
                "BreakOnNonKeyFrames": true,
                "TranscodeSeekInfo": "Auto",
                "CopyTimestamps": false,
                "EnableSubtitlesInManifest": false]],
            "SubtitleProfiles": ["srt", "subrip", "ass", "ssa", "vtt", "pgs", "pgssub"]
                .map { ["Format": $0, "Method": "External"] },
        ]
        var body: [String: Any] = [
            "UserId": userId ?? "",
            "StartTimeTicks": 0,
            "IsPlayback": true,
            "AutoOpenLiveStream": true,
            "MaxStreamingBitrate": 40_000_000,
            "SubtitleStreamIndex": -1,
            // HLS 模式关 DirectPlay 逼服务器给 HLS 形态（remux 或
            // 转码都行，DirectStream 保持开以便只换容器/音频时
            // 不必全量转码）；直链模式全开、优先 DirectStreamUrl
            "EnableDirectPlay": !hls,
            "EnableDirectStream": true,
            "EnableTranscoding": true,
            "AllowVideoStreamCopy": true,
            "AllowAudioStreamCopy": true,
            "DeviceProfile": profile,
        ]
        if let sourceId = item.MediaSources?.first?.Id {
            body["MediaSourceId"] = sourceId
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else {
            let snippet = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw NSError(domain: "Emby", code: code,
                          userInfo: [NSLocalizedDescriptionKey:
                                     "PlaybackInfo HTTP \(code) \(snippet)"])
        }
        return try JSONDecoder().decode(PlaybackInfoResponse.self, from: data)
    }

    /// 主按钮走直链还是 HLS：容器 + 编解码一起判。旧版只看容器，
    /// mp4 装 hevc10bit/eac3/dts 也走直链，AVPlayer 直接失败；
    /// MediaStreams 缺失时退回只看容器。
    func prefersHLS(_ item: EmbyItem) -> Bool {
        guard let source = item.MediaSources?.first else { return true }
        let c = (source.Container ?? "").lowercased()
        guard c.contains("mp4") || c.contains("mov") || c.contains("m4v")
        else { return true }
        let streams = source.MediaStreams ?? []
        if let video = streams.first(where: { $0.itemType == "Video" }),
           let codec = video.Codec?.lowercased(),
           !["h264", "hevc", "h265"].contains(codec) {
            return true
        }
        if let audio = streams.first(where: { $0.itemType == "Audio" }),
           let codec = audio.Codec?.lowercased(),
           !["aac", "mp3"].contains(codec) {
            return true
        }
        return false
    }
}

struct AuthResponse: Decodable {
    let AccessToken: String
    let User: UserInfo
    struct UserInfo: Decodable { let Id: String }
}
struct ItemsResponse: Decodable { let Items: [EmbyItem] }
struct PlaybackInfoResponse: Decodable {
    let PlaySessionId: String?
    let MediaSources: [Source]?
    struct Source: Decodable {
        let Id: String?
        let Container: String?
        let TranscodingUrl: String?
        let DirectStreamUrl: String?
        let TranscodingSubProtocol: String?
        let SupportsDirectPlay: Bool?
        let SupportsDirectStream: Bool?
        let SupportsTranscoding: Bool?
    }
}
struct EmbyItem: Decodable, Identifiable, Hashable {
    let Id: String
    let Name: String
    let itemType: String
    enum CodingKeys: String, CodingKey {
        case Id, Name, ProductionYear, ImageTags, BackdropImageTags,
             MediaSources, Overview, CommunityRating, OfficialRating,
             RunTimeTicks, IndexNumber, ParentIndexNumber, SeriesName,
             Genres, ChildCount
        case itemType = "Type"
    }
    let ProductionYear: Int?
    let ImageTags: [String: String]?
    let BackdropImageTags: [String]?
    let MediaSources: [MediaSource]?
    let Overview: String?
    let CommunityRating: Double?
    let OfficialRating: String?
    let RunTimeTicks: Int64?
    let IndexNumber: Int?
    let ParentIndexNumber: Int?
    let SeriesName: String?
    let Genres: [String]?
    let ChildCount: Int?
    struct MediaSource: Decodable, Hashable {
        let Id: String?
        let Container: String?
        let MediaStreams: [MediaStream]?
        struct MediaStream: Decodable, Hashable {
            let Codec: String?
            let itemType: String?
            enum CodingKeys: String, CodingKey {
                case Codec
                case itemType = "Type"
            }
        }
    }
    var id: String { Id }
    var isFolder: Bool { ["CollectionFolder", "Folder", "BoxSet"].contains(itemType) }
    var isSeries: Bool { itemType == "Series" }
    var isSeason: Bool { itemType == "Season" }
    var isPlayable: Bool { ["Movie", "Episode", "Video"].contains(itemType) }
    /// 点进详情页的类型（剧集/电影/单集）；文件夹与季进海报墙/选集列表
    var opensDetail: Bool { isSeries || isPlayable }
    var runtimeText: String? {
        guard let ticks = RunTimeTicks, ticks > 0 else { return nil }
        let minutes = Int(ticks / 600_000_000)
        return minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分" : "\(minutes) 分钟"
    }
    var episodeLabel: String? {
        guard let ep = IndexNumber else { return nil }
        if let season = ParentIndexNumber { return "S\(season) E\(ep)" }
        return "第 \(ep) 集"
    }
    var subtitleLine: String {
        var parts: [String] = []
        if let y = ProductionYear { parts.append(String(y)) }
        if let r = CommunityRating, r > 0 {
            parts.append(String(format: "★ %.1f", r))
        }
        if let ep = episodeLabel { parts.append(ep) }
        if parts.isEmpty { parts.append(typeLabel) }
        return parts.joined(separator: " · ")
    }
    var typeLabel: String {
        switch itemType {
        case "Series": return "剧集"
        case "Season": return "季"
        case "Episode": return "单集"
        case "Movie": return "电影"
        case "CollectionFolder", "Folder", "BoxSet": return "媒体库"
        default: return itemType
        }
    }
}

enum EmbyKeychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.huahua.LiveCaptionPlayer.emby",
         kSecAttrAccount as String: key]
    }
    static func save(_ key: String, _ value: String) {
        SecItemDelete(query(key) as CFDictionary)
        var q = query(key); q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
    static func load(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func delete(_ key: String) { SecItemDelete(query(key) as CFDictionary) }
}

// MARK: - Emby Tab（服务器胶囊 + 海报墙）

struct EmbyTabView: View {
    @StateObject private var client = EmbyClient()
    var onPlay: (String, [String: String], String) -> Void
    @State private var libraries: [EmbyItem] = []
    @State private var resume: [EmbyItem] = []
    @State private var search = ""
    @State private var searchResults: [EmbyItem] = []
    @State private var loading = false
    @State private var loadError: String?
    @State private var showServerManager = false
    @State private var showAddServer = false
    @State private var loginPassword = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    serverBar
                    if client.isLoggedIn {
                        searchField
                        if !search.isEmpty {
                            posterSection(title: "搜索结果（\(searchResults.count)）",
                                          items: searchResults)
                        } else if loading && libraries.isEmpty {
                            HStack { ProgressView(); Text("加载媒体库…") }
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.top, 40)
                        } else if let loadError, libraries.isEmpty {
                            errorBlock(loadError) { Task { await loadLibraries() } }
                        } else {
                            if !resume.isEmpty {
                                posterSection(title: "继续观看", items: resume)
                            }
                            posterSection(title: "媒体库", items: libraries)
                        }
                    } else {
                        loginBlock
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(SublyTheme.canvas)
            .navigationTitle("Emby")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if client.isLoggedIn {
                    Menu {
                        Button { showServerManager = true } label: {
                            Label("服务器管理", systemImage: "server.rack")
                        }
                        Button(role: .destructive) { client.logout() } label: {
                            Label("退出当前服务器", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .navigationDestination(for: EmbyItem.self) { item in
                if item.opensDetail {
                    EmbyDetailView(client: client, item: item, onPlay: onPlay)
                } else {
                    EmbyItemsView(client: client, parent: item, onPlay: onPlay)
                }
            }
            .sheet(isPresented: $showServerManager) {
                EmbyServerManagerView(client: client)
            }
            .sheet(isPresented: $showAddServer) {
                EmbyServerFormView(client: client, editing: nil)
            }
            .task(id: client.activeServerId) { await loadLibraries() }
            .task(id: search) {
                guard client.isLoggedIn, !search.isEmpty else {
                    searchResults = []; return
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                searchResults = (try? await client.items(parentId: nil,
                                                         search: search)) ?? []
            }
            .refreshable { await loadLibraries() }
        }
    }

    private func loadLibraries() async {
        guard client.isLoggedIn else { libraries = []; return }
        loading = true; loadError = nil
        defer { loading = false }
        do {
            libraries = try await client.libraries()
            resume = await client.resumeItems()
        }
        catch { loadError = "媒体库加载失败：\(error.localizedDescription)" }
    }

    /// 顶部服务器切换胶囊 + 添加按钮（原型）
    private var serverBar: some View {
        HStack(spacing: 10) {
            Button { showServerManager = true } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(client.isLoggedIn ? SublyTheme.ready : Color.secondary)
                        .frame(width: 8, height: 8)
                    Text(client.activeServer?.name ?? "未添加服务器")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(SublyTheme.surfaceCard, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08),
                                               lineWidth: SublyTheme.hairlineWidth))
            }
            .buttonStyle(.plain)
            Spacer()
            Button { showAddServer = true } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                    Text("服务器").font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(SublyTheme.accent)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(SublyTheme.accent.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            TextField("搜索 Emby 媒体库…", text: $search)
                .font(.system(size: 13))
                .autocapitalization(.none).autocorrectionDisabled()
            if !search.isEmpty {
                Button { search = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(SublyTheme.surfaceCard,
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.primary.opacity(0.07),
                          lineWidth: SublyTheme.hairlineWidth))
    }

    @ViewBuilder
    private func posterSection(title: String, items: [EmbyItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 13, weight: .semibold))
            if items.isEmpty {
                Text("暂无内容").font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 30)
            } else {
                EmbyPosterGrid(client: client, items: items)
            }
        }
    }

    private func errorBlock(_ message: String,
                            retry: @escaping () -> Void) -> some View {
        VStack(spacing: 10) {
            Text(message).font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("重试", action: retry).buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity).padding(.top, 40)
    }

    /// 未登录：已保存服务器可直接输密码登录；没有服务器时引导添加
    @ViewBuilder
    private var loginBlock: some View {
        if let active = client.activeServer {
            SectionCard(title: "登录 \(active.name)",
                        footer: "登录后浏览媒体库，点选电影/剧集进详情页播放（直链或 HLS 转码），预识别与字幕缓存照常工作。") {
                SettingsCardRow {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(active.url).font(.footnote.monospaced())
                            .lineLimit(1).truncationMode(.middle)
                        Text("用户：\(active.username)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                SettingsCardRow {
                    SecureField("密码", text: $loginPassword)
                }
                if let error = client.error {
                    SettingsCardRow {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }
                }
                SettingsCardRow(isLast: true) {
                    Button(client.busy ? "登录中…" : "登录") {
                        Task {
                            if await client.loginCurrent(password: loginPassword) {
                                loginPassword = ""
                                await loadLibraries()
                            }
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(client.busy || loginPassword.isEmpty)
                }
            }
        } else {
            SectionCard(footer: "可保存多台 Emby 服务器，顶部胶囊随时切换；token 只存本机 Keychain。") {
                SettingsCardRow(isLast: true) {
                    VStack(spacing: 10) {
                        Image(systemName: "server.rack")
                            .font(.title2).foregroundStyle(SublyTheme.accent)
                        Text("还没有 Emby 服务器").font(.subheadline.weight(.medium))
                        Button("添加服务器") { showAddServer = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
            }
        }
    }
}

/// 海报墙 3 列网格（原型）：2:3 海报 + 评分角标 + 标题 + 年份/评分
struct EmbyPosterGrid: View {
    @ObservedObject var client: EmbyClient
    let items: [EmbyItem]
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10),
                                count: 3)
    var body: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(items) { item in
                NavigationLink(value: item) {
                    EmbyPosterCell(client: client, item: item)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct EmbyPosterCell: View {
    @ObservedObject var client: EmbyClient
    let item: EmbyItem
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Color.secondary.opacity(0.12)
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay {
                    if let url = client.posterURL(item) {
                        AsyncImage(url: url) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill()
                            } else {
                                placeholderIcon
                            }
                        }
                    } else {
                        placeholderIcon
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let rating = item.CommunityRating, rating > 0 {
                        Text(String(format: "★ %.1f", rating))
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Color.black.opacity(0.55),
                                        in: RoundedRectangle(cornerRadius: 5))
                            .padding(5)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.primary.opacity(0.08),
                                  lineWidth: SublyTheme.hairlineWidth))
            Text(item.Name)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
            Text(item.subtitleLine)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private var placeholderIcon: some View {
        ZStack {
            LinearGradient(colors: [SublyTheme.accent.opacity(0.35),
                                    SublyTheme.accent.opacity(0.12)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: item.isFolder ? "folder.fill" : "film.fill")
                .font(.title3).foregroundStyle(SublyTheme.accent)
        }
    }
}

/// 文件夹/季：海报墙网格（季内是单集，点单集进详情播放）
private struct EmbyItemsView: View {
    @ObservedObject var client: EmbyClient
    let parent: EmbyItem
    var onPlay: (String, [String: String], String) -> Void
    @State private var items: [EmbyItem] = []
    @State private var loading = true
    @State private var loadError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if loading {
                    HStack { ProgressView(); Text("加载中…") }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 40)
                } else if let loadError, items.isEmpty {
                    VStack(spacing: 10) {
                        Text(loadError).font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 40)
                } else if items.isEmpty {
                    Text("暂无内容").font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 40)
                } else {
                    Text("\(items.count) 项")
                        .font(.system(size: 12, weight: .semibold))
                    EmbyPosterGrid(client: client, items: items)
                }
            }
            .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 28)
        }
        .background(SublyTheme.canvas)
        .navigationTitle(parent.Name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        loading = true; loadError = nil
        defer { loading = false }
        do { items = try await client.items(parentId: parent.Id) }
        catch { loadError = "加载失败：\(error.localizedDescription)" }
    }
}

/// 影视详情页：背景图头 + 评分/年份 + 播放按钮 + 简介 + 季/集列表
private struct EmbyDetailView: View {
    @ObservedObject var client: EmbyClient
    let item: EmbyItem
    var onPlay: (String, [String: String], String) -> Void
    @State private var detail: EmbyItem?
    @State private var seasons: [EmbyItem] = []
    @State private var selectedSeason: EmbyItem?
    @State private var episodes: [EmbyItem] = []
    @State private var loadingChildren = false
    @State private var playingId: String?

    private var shown: EmbyItem { detail ?? item }
    private var mainPlayItem: EmbyItem? {
        shown.isPlayable ? shown : episodes.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                VStack(alignment: .leading, spacing: 16) {
                    playButtons
                    if let overview = shown.Overview, !overview.isEmpty {
                        Text(overview)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                    }
                    if shown.isSeries {
                        seasonPicker
                        episodeList
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(SublyTheme.canvas)
        .navigationTitle(shown.Name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private var header: some View {
        ZStack(alignment: .bottomLeading) {
            Color.secondary.opacity(0.15)
                .frame(height: 224)
                .overlay {
                    if let url = client.backdropURL(shown) {
                        AsyncImage(url: url) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill()
                            } else {
                                LinearGradient(
                                    colors: [SublyTheme.accent.opacity(0.5),
                                             SublyTheme.accent.opacity(0.15)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing)
                            }
                        }
                    }
                }
                .clipped()
            LinearGradient(colors: [.clear, .black.opacity(0.72)],
                           startPoint: .center, endPoint: .bottom)
                .frame(height: 224)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if let rating = shown.CommunityRating, rating > 0 {
                        chip(String(format: "★ %.1f", rating))
                    }
                    if let year = shown.ProductionYear { chip(String(year)) }
                    if let runtime = shown.runtimeText { chip(runtime) }
                    if let official = shown.OfficialRating, !official.isEmpty {
                        chip(official)
                    }
                    chip(shown.typeLabel)
                }
                Text(shown.Name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if let series = shown.SeriesName, shown.itemType == "Episode" {
                    Text(series + (shown.episodeLabel.map { " · \($0)" } ?? ""))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.75))
                }
                if let genres = shown.Genres, !genres.isEmpty {
                    Text(genres.prefix(4).joined(separator: " · "))
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .padding(16)
        }
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var playButtons: some View {
        if let target = mainPlayItem {
            VStack(spacing: 8) {
                Button {
                    play(target, hls: client.prefersHLS(target))
                } label: {
                    HStack(spacing: 7) {
                        if playingId == target.Id {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "play.fill")
                        }
                        Text(shown.isSeries
                             ? "直接全屏播放并启动 AI 字幕\(target.episodeLabel.map { "（\($0)）" } ?? "")"
                             : "直接全屏播放并启动 AI 字幕")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(SublyTheme.accent,
                                in: RoundedRectangle(cornerRadius: 16))
                    .shadow(color: SublyTheme.accent.opacity(0.3), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
                .disabled(playingId != nil)
                HStack(spacing: 8) {
                    Button("直链播放") { play(target, hls: false) }
                    Button("HLS 转码播放") { play(target, hls: true) }
                }
                .font(.system(size: 12))
                .buttonStyle(.bordered)
                .disabled(playingId != nil)
            }
        } else if shown.isSeries && loadingChildren {
            HStack { ProgressView(); Text("加载选集…") }
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var seasonPicker: some View {
        if seasons.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(seasons) { season in
                        Button {
                            selectedSeason = season
                            Task { await loadEpisodes(season) }
                        } label: {
                            Text(season.Name)
                                .font(.system(size: 12, weight: .medium))
                                .padding(.horizontal, 13).padding(.vertical, 7)
                                .foregroundStyle(selectedSeason?.Id == season.Id
                                                 ? .white : .secondary)
                                .background(selectedSeason?.Id == season.Id
                                            ? SublyTheme.accent
                                            : Color.primary.opacity(0.06),
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var episodeList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("选集列表").font(.system(size: 13, weight: .semibold))
                Spacer()
                if !episodes.isEmpty {
                    Text("\(episodes.count) 集")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            if loadingChildren && episodes.isEmpty {
                HStack { ProgressView(); Text("加载中…") }
                    .foregroundStyle(.secondary)
            } else if episodes.isEmpty {
                Text("暂无剧集").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(episodes) { ep in
                    Button {
                        play(ep, hls: client.prefersHLS(ep))
                    } label: {
                        HStack(spacing: 12) {
                            Text(ep.IndexNumber.map(String.init) ?? "▶")
                                .font(.system(size: 12, weight: .bold).monospacedDigit())
                                .foregroundStyle(SublyTheme.accent)
                                .frame(width: 36, height: 36)
                                .background(SublyTheme.accent.opacity(0.12),
                                            in: RoundedRectangle(cornerRadius: 11))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ep.Name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text([ep.episodeLabel, ep.runtimeText]
                                    .compactMap { $0 }.joined(separator: " · "))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if playingId == ep.Id {
                                ProgressView()
                            } else {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(SublyTheme.accent)
                            }
                        }
                        .padding(12)
                        .background(SublyTheme.surfaceCard,
                                    in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(Color.primary.opacity(0.08),
                                          lineWidth: SublyTheme.hairlineWidth))
                    }
                    .buttonStyle(.plain)
                    .disabled(playingId != nil)
                    .contextMenu {
                        Button("直链播放") { play(ep, hls: false) }
                        Button("HLS 转码播放") { play(ep, hls: true) }
                    }
                }
            }
        }
    }

    private func load() async {
        detail = try? await client.itemDetail(item.Id)
        guard shown.isSeries else { return }
        loadingChildren = true
        defer { loadingChildren = false }
        let children = (try? await client.items(parentId: item.Id)) ?? []
        seasons = children.filter { $0.isSeason }
        if let first = seasons.first {
            selectedSeason = first
            await loadEpisodes(first)
        } else {
            // 无季层级时子项直接是单集
            episodes = children.filter { $0.isPlayable }
        }
    }

    private func loadEpisodes(_ season: EmbyItem) async {
        loadingChildren = true
        defer { loadingChildren = false }
        episodes = ((try? await client.items(parentId: season.Id)) ?? [])
            .filter { $0.isPlayable }
    }

    private func play(_ target: EmbyItem, hls: Bool) {
        playingId = target.Id
        Task {
            let target2 = await client.playURL(target, hls: hls)
            playingId = nil
            onPlay(target2.url, target2.headers, target2.diagnostic)
        }
    }
}

// MARK: - 服务器管理 / 添加编辑

struct EmbyServerManagerView: View {
    @ObservedObject var client: EmbyClient
    @Environment(\.dismiss) private var dismiss
    @State private var editing: EmbyServerConfig?
    @State private var showAdd = false
    @State private var deleting: EmbyServerConfig?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(client.servers) { config in
                        serverCard(config)
                    }
                    if client.servers.isEmpty {
                        Text("还没有保存的服务器")
                            .font(.footnote).foregroundStyle(.secondary)
                            .padding(.top, 30)
                    }
                    Button { showAdd = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                            Text("新增 Emby 服务器")
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(SublyTheme.accent,
                                    in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
                .padding(14)
            }
            .background(SublyTheme.canvas)
            .navigationTitle("Emby 服务器管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $editing) { config in
                EmbyServerFormView(client: client, editing: config)
            }
            .sheet(isPresented: $showAdd) {
                EmbyServerFormView(client: client, editing: nil)
            }
            .confirmationDialog("删除服务器「\(deleting?.name ?? "")」？",
                                isPresented: Binding(
                                    get: { deleting != nil },
                                    set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible) {
                Button("删除配置", role: .destructive) {
                    if let deleting { client.deleteServer(deleting) }
                    deleting = nil
                }
                Button("取消", role: .cancel) { deleting = nil }
            } message: {
                Text("将删除该服务器配置与本机保存的登录 token，不影响服务器本身。")
            }
        }
    }

    private func serverCard(_ config: EmbyServerConfig) -> some View {
        let isActive = client.activeServerId == config.id
        return HStack(alignment: .top, spacing: 8) {
            Button {
                client.switchServer(config)
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(isActive && client.isLoggedIn
                                  ? SublyTheme.ready : Color.secondary.opacity(0.5))
                            .frame(width: 8, height: 8)
                        Text(config.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isActive {
                            Text("当前")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(SublyTheme.accent)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(SublyTheme.accent.opacity(0.14),
                                            in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    Text(config.url)
                        .font(.system(size: 11).monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Text("用户：\(config.username)")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            Button { editing = config } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 13))
                    .frame(width: 32, height: 32)
                    .background(Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
            Button { deleting = config } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13)).foregroundStyle(.red)
                    .frame(width: 32, height: 32)
                    .background(Color.red.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(isActive ? SublyTheme.accent.opacity(0.08)
                    : SublyTheme.surfaceCard,
                    in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16)
            .strokeBorder(isActive ? SublyTheme.accent.opacity(0.45)
                          : Color.primary.opacity(0.08),
                          lineWidth: isActive ? 1 : SublyTheme.hairlineWidth))
    }
}

struct EmbyServerFormView: View {
    @ObservedObject var client: EmbyClient
    let editing: EmbyServerConfig?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    SectionCard(footer: editing == nil
                                ? "保存前会先登录验证；地址可填局域网 IP:8096 或反代域名，自动探测 /emby 前缀。密码只用于换 token，token 存本机 Keychain。"
                                : "改地址或账号后需填密码重新登录；只改备注名不用填密码。") {
                        SettingsCardRow { field("服务器备注名", "例如：客厅 NAS Emby", $name) }
                        SettingsCardRow {
                            field("服务器地址与端口", "http://192.168.1.10:8096", $url,
                                  keyboard: .URL)
                        }
                        SettingsCardRow { field("用户名", "admin", $username) }
                        SettingsCardRow(isLast: client.error == nil) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(editing == nil ? "密码" : "密码（重新登录时填）")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                                SecureField("仅存本机 Keychain", text: $password)
                                    .font(.system(size: 13))
                            }
                        }
                        if let error = client.error {
                            SettingsCardRow(isLast: true) {
                                Text(error).foregroundStyle(.red).font(.footnote)
                            }
                        }
                    }
                    Button(client.busy ? "验证登录中…" : "保存配置") {
                        Task { await save() }
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(SublyTheme.accent,
                                in: RoundedRectangle(cornerRadius: 14))
                    .buttonStyle(.plain)
                    .disabled(client.busy || url.isEmpty || username.isEmpty
                              || (editing == nil && password.isEmpty))
                    .opacity(url.isEmpty || username.isEmpty ? 0.5 : 1)
                }
                .padding(14)
            }
            .background(SublyTheme.canvas)
            .navigationTitle(editing == nil ? "添加 Emby 服务器" : "编辑 Emby 服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                client.error = nil
                if let editing {
                    name = editing.name; url = editing.url
                    username = editing.username
                }
            }
        }
    }

    private func field(_ label: String, _ placeholder: String,
                       _ text: Binding<String>,
                       keyboard: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .font(.system(size: 13))
                .autocapitalization(.none).autocorrectionDisabled()
                .keyboardType(keyboard)
        }
    }

    private func save() async {
        let ok: Bool
        if let editing {
            ok = await client.updateServer(editing, name: name, url: url,
                                           username: username,
                                           password: password)
        } else {
            ok = await client.addServer(name: name, url: url,
                                        username: username, password: password)
        }
        if ok { dismiss() }
    }
}

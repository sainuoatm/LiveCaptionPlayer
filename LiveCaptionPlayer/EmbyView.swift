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

    private var playHeaders: [String: String] {
        var h = ["X-Emby-Authorization": authHeader,
                 "Authorization": authHeader]
        if let token { h["X-Emby-Token"] = token }
        return h
    }

    /// 播放地址：先走官方 PlaybackInfo 协商，拿 PlaySessionId 与
    /// MediaSources[].TranscodingUrl / DirectStreamUrl（服务器生成的
    /// URL 自带 api_key 等参数）。旧版手拼 master.m3u8 缺 api_key、
    /// PlaySessionId 且 MediaSourceId 误用 item.Id，服务器回 403，
    /// AVPlayer 与预识别分片管线都播不了。协商失败才手拼兜底
    /// （补齐 api_key/DeviceId/PlaySessionId/正确 MediaSourceId）。
    /// 请求头同时带 token 双头，播放器与预识别共用同一份。
    func playURL(_ item: EmbyItem, hls: Bool) async -> (String, [String: String]) {
        let headers = playHeaders
        if let info = try? await playbackInfo(item),
           let source = info.MediaSources?.first {
            if hls, let t = source.TranscodingUrl, !t.isEmpty {
                return (absolute(t), headers)
            }
            if !hls, let d = source.DirectStreamUrl, !d.isEmpty {
                return (absolute(d), headers)
            }
            // 协商成功但缺对应 URL：用协商到的 session/source 手拼
            return (buildURL(item, hls: hls,
                             mediaSourceId: source.Id ?? item.Id,
                             playSessionId: info.PlaySessionId), headers)
        }
        return (buildURL(item, hls: hls,
                         mediaSourceId: item.MediaSources?.first?.Id ?? item.Id,
                         playSessionId: UUID().uuidString), headers)
    }

    private func absolute(_ path: String) -> String {
        var url = path.hasPrefix("http://") || path.hasPrefix("https://")
            ? path : base + (path.hasPrefix("/") ? path : "/" + path)
        // 服务器生成的转码 URL 一般已带 api_key；缺失时补上，
        // 否则 AVPlayer 拉分片（不带自定义头）会被 403
        if let token, !url.contains("api_key=") {
            url += (url.contains("?") ? "&" : "?") + "api_key=\(token)"
        }
        return url
    }

    private func buildURL(_ item: EmbyItem, hls: Bool,
                          mediaSourceId: String,
                          playSessionId: String?) -> String {
        var q = ["DeviceId=\(deviceId)",
                 "MediaSourceId=\(mediaSourceId)"]
        if let token { q.append("api_key=\(token)") }
        if let playSessionId { q.append("PlaySessionId=\(playSessionId)") }
        if hls {
            q += ["VideoCodec=h264", "AudioCodec=aac",
                  "TranscodingContainer=ts", "TranscodingProtocol=hls",
                  "SegmentContainer=ts"]
            return "\(base)/Videos/\(item.Id)/master.m3u8?\(q.joined(separator: "&"))"
        }
        q.append("static=true")
        return "\(base)/Videos/\(item.Id)/stream?\(q.joined(separator: "&"))"
    }

    private func playbackInfo(_ item: EmbyItem) async throws -> PlaybackInfoResponse {
        var comps = URLComponents(string: base + "/Items/\(item.Id)/PlaybackInfo")!
        comps.queryItems = [URLQueryItem(name: "UserId", value: userId ?? "")]
        var req = URLRequest(url: comps.url!, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in playHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let profile: [String: Any] = [
            "MaxStreamingBitrate": 40_000_000,
            "DirectPlayProfiles": [[
                "Container": "mp4,mov,m4v", "Type": "Video",
                "VideoCodec": "h264,hevc", "AudioCodec": "aac,mp3"]],
            "TranscodingProfiles": [[
                "Container": "ts", "Type": "Video",
                "VideoCodec": "h264", "AudioCodec": "aac",
                "Protocol": "hls", "Context": "Streaming",
                "MaxAudioChannels": "2"]],
            "SubtitleProfiles": [["Format": "srt", "Method": "External"]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "UserId": userId ?? "",
            "StartTimeTicks": 0,
            "IsPlayback": true,
            "AutoOpenLiveStream": true,
            "MaxStreamingBitrate": 40_000_000,
            "DeviceProfile": profile,
        ])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 200 else {
            throw NSError(domain: "Emby", code: code,
                          userInfo: [NSLocalizedDescriptionKey:
                                     "PlaybackInfo HTTP \(code)"])
        }
        return try JSONDecoder().decode(PlaybackInfoResponse.self, from: data)
    }
    func prefersHLS(_ item: EmbyItem) -> Bool {
        let c = (item.MediaSources?.first?.Container ?? "").lowercased()
        return !(c.contains("mp4") || c.contains("mov") || c.contains("m4v"))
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
        let TranscodingUrl: String?
        let DirectStreamUrl: String?
        let SupportsDirectPlay: Bool?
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
    var onPlay: (String, [String: String]) -> Void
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
    var onPlay: (String, [String: String]) -> Void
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
    var onPlay: (String, [String: String]) -> Void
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
            let (url, headers) = await client.playURL(target, hls: hls)
            playingId = nil
            onPlay(url, headers)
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

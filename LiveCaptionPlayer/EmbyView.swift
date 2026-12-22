import SwiftUI
import Security

/// Emby 支持：服务器登录（AuthenticateByName）、媒体库/剧集浏览、搜索，
/// 播放走现有播放器+字幕管线（直链 static stream 或 HLS master.m3u8 转码）。
/// token 存 Keychain，不进日志；播放请求头带 X-Emby-Token。
@MainActor
final class EmbyClient: ObservableObject {
    @Published var server = UserDefaults.standard.string(forKey: "embyServer") ?? ""
    @Published var username = UserDefaults.standard.string(forKey: "embyUsername") ?? ""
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
    private var base: String {
        var s = server.trimmingCharacters(in: .whitespaces)
        for suffix in ["/web/index.html", "/web", "/index.html"] where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
        }
        while s.hasSuffix("/") { s.removeLast() }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") { s = "http://" + s }
        return s
    }
    private var authHeader: String {
        "MediaBrowser Client=\"Subly\", Device=\"iPhone\", DeviceId=\"\(deviceId)\", Version=\"1.0\""
    }

    init() {
        token = EmbyKeychain.load("token")
        userId = EmbyKeychain.load("userId")
        isLoggedIn = token != nil && userId != nil && !server.isEmpty
    }

    /// 登录：自动探测 API 路径前缀（直连 /Users/... 与反代 /emby/Users/...），
    /// 成功后把命中的前缀写回 server，后续浏览/播放都走同一前缀。
    /// 失败时显示 HTTP 状态码+响应摘要，便于定位（401=账号密码，404=路径/端口不对）。
    func login(password: String) async {
        busy = true; error = nil
        defer { busy = false }
        let user = username.trimmingCharacters(in: .whitespaces)
        var candidates = [base]
        if !base.hasSuffix("/emby") { candidates.append(base + "/emby") }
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
                    token = auth.AccessToken; userId = auth.User.Id
                    EmbyKeychain.save("token", auth.AccessToken)
                    EmbyKeychain.save("userId", auth.User.Id)
                    server = cand; username = user
                    UserDefaults.standard.set(cand, forKey: "embyServer")
                    UserDefaults.standard.set(user, forKey: "embyUsername")
                    isLoggedIn = true
                    return
                }
                let body = String(data: data.prefix(200), encoding: .utf8) ?? ""
                if code == 401 || code == 403 {
                    error = "账号或密码错误（HTTP \(code)）\(body.isEmpty ? "" : "：\(body)")"
                    return
                }
                lastError = "HTTP \(code) @ \(url.path)\(body.isEmpty ? "" : "：\(body)")"
            } catch let e as URLError {
                lastError = "连接失败（\(e.code.rawValue)）：\(e.localizedDescription)。局域网地址请确认已允许本地网络权限（设置→隐私与安全性→本地网络→Subly），且手机与服务器同一 Wi-Fi。"
                // 连接层失败换前缀也没用，直接报
                error = lastError; return
            } catch {
                lastError = "登录异常：\(error.localizedDescription)"
            }
        }
        error = "登录失败：\(lastError)。已尝试直连与 /emby 前缀，请核对地址端口（Emby 默认 8096）。"
    }

    func logout() {
        token = nil; userId = nil; isLoggedIn = false
        EmbyKeychain.delete("token"); EmbyKeychain.delete("userId")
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

    func libraries() async throws -> [EmbyItem] {
        let r: ItemsResponse = try await get("/Users/\(userId ?? "")/Views")
        return r.Items
    }

    func items(parentId: String?, search: String = "") async throws -> [EmbyItem] {
        var q = ["Recursive": search.isEmpty ? "false" : "true",
                 "Fields": "MediaSources,Overview,ProductionYear",
                 "SortBy": "SortName", "SortOrder": "Ascending", "Limit": "200"]
        if let parentId { q["ParentId"] = parentId }
        if !search.isEmpty {
            q["SearchTerm"] = search
            q["IncludeItemTypes"] = "Movie,Episode,Series"
        }
        let r: ItemsResponse = try await get("/Users/\(userId ?? "")/Items", query: q)
        return r.Items
    }

    func posterURL(_ item: EmbyItem) -> URL? {
        guard item.ImageTags?["Primary"] != nil, let token else { return nil }
        return URL(string: "\(base)/Items/\(item.Id)/Images/Primary?maxHeight=300&api_key=\(token)")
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
    enum CodingKeys: String, CodingKey { case Id, Name, ProductionYear, ImageTags, MediaSources; case itemType = "Type" }
    let ProductionYear: Int?
    let ImageTags: [String: String]?
    let MediaSources: [MediaSource]?
    struct MediaSource: Decodable, Hashable {
        let Id: String?
        let Container: String?
    }
    var id: String { Id }
    var isFolder: Bool { ["CollectionFolder", "Folder", "Series", "Season", "BoxSet"].contains(itemType) }
    var isPlayable: Bool { ["Movie", "Episode", "Video"].contains(itemType) }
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

struct EmbyTabView: View {
    @StateObject private var client = EmbyClient()
    var onPlay: (String, [String: String]) -> Void
    @State private var password = ""
    @State private var libraries: [EmbyItem] = []
    @State private var search = ""
    @State private var searchResults: [EmbyItem] = []

    var body: some View {
        NavigationStack {
            Group {
                if client.isLoggedIn { libraryList } else { loginForm }
            }
            .navigationTitle("Emby")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if client.isLoggedIn {
                    Button("退出登录") { client.logout() }
                }
            }
        }
    }

    private var loginForm: some View {
        Form {
            Section("服务器") {
                TextField("http://192.168.1.10:8096", text: $client.server)
                    .autocapitalization(.none).autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("用户名", text: $client.username)
                    .autocapitalization(.none).autocorrectionDisabled()
                SecureField("密码", text: $password)
            }
            if let error = client.error {
                Text(error).foregroundStyle(.red).font(.footnote)
            }
            Button(client.busy ? "登录中…" : "登录") {
                Task { await client.login(password: password) }
            }
            .disabled(client.busy || client.server.isEmpty || client.username.isEmpty)
            Section {
                Text("登录后浏览媒体库，点选电影/剧集用字幕播放器播放（直链或 HLS 转码），预识别与字幕缓存照常工作。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var libraryList: some View {
        List {
            if !search.isEmpty {
                ForEach(searchResults) { item in itemRow(item) }
            } else {
                ForEach(libraries) { lib in
                    NavigationLink(value: lib) {
                        Label(lib.Name, systemImage: "folder.fill")
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "搜索电影/剧集")
        .onChange(of: search) { _, q in
            Task {
                searchResults = q.isEmpty ? []
                    : (try? await client.items(parentId: nil, search: q)) ?? []
            }
        }
        .navigationDestination(for: EmbyItem.self) { item in
            EmbyItemsView(client: client, parent: item, onPlay: onPlay)
        }
        .task { libraries = (try? await client.libraries()) ?? [] }
        .refreshable { libraries = (try? await client.libraries()) ?? [] }
    }

    @ViewBuilder private func itemRow(_ item: EmbyItem) -> some View {
        if item.isFolder {
            NavigationLink(value: item) { EmbyRow(client: client, item: item) }
        } else {
            EmbyPlayRow(client: client, item: item, onPlay: onPlay)
        }
    }
}

private struct EmbyItemsView: View {
    @ObservedObject var client: EmbyClient
    let parent: EmbyItem
    var onPlay: (String, [String: String]) -> Void
    @State private var items: [EmbyItem] = []
    @State private var loading = true

    var body: some View {
        List {
            if loading { HStack { ProgressView(); Text("加载中…") } }
            ForEach(items) { item in
                if item.isFolder {
                    NavigationLink(value: item) { EmbyRow(client: client, item: item) }
                } else {
                    EmbyPlayRow(client: client, item: item, onPlay: onPlay)
                }
            }
        }
        .navigationTitle(parent.Name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            items = (try? await client.items(parentId: parent.Id)) ?? []
            loading = false
        }
    }
}

private struct EmbyRow: View {
    @ObservedObject var client: EmbyClient
    let item: EmbyItem
    var body: some View {
        HStack(spacing: 12) {
            poster
            VStack(alignment: .leading, spacing: 2) {
                Text(item.Name).lineLimit(2)
                if let y = item.ProductionYear {
                    Text(String(y)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    @ViewBuilder private var poster: some View {
        if let url = client.posterURL(item) {
            AsyncImage(url: url) { img in
                img.resizable().aspectRatio(contentMode: .fill)
            } placeholder: { Color.secondary.opacity(0.15) }
            .frame(width: 44, height: 64).clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            Image(systemName: item.isFolder ? "folder.fill" : "film")
                .frame(width: 44, height: 64).foregroundStyle(SublyTheme.accent)
        }
    }
}

private struct EmbyPlayRow: View {
    @ObservedObject var client: EmbyClient
    let item: EmbyItem
    var onPlay: (String, [String: String]) -> Void
    var body: some View {
        HStack(spacing: 8) {
            EmbyRow(client: client, item: item)
            Spacer()
            Menu {
                Button("直链播放") { play(hls: false) }
                Button("HLS 转码播放") { play(hls: true) }
            } label: {
                Image(systemName: "play.circle.fill").font(.title2)
            }
            .onTapGesture { }
            Button { play(hls: client.prefersHLS(item)) } label: {
                Text("播放").font(.footnote.bold())
            }.buttonStyle(.borderedProminent).controlSize(.small)
        }
    }
    private func play(hls: Bool) {
        Task {
            let (url, headers) = await client.playURL(item, hls: hls)
            onPlay(url, headers)
        }
    }
}

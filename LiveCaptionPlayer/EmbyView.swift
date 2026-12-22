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

    func login(password: String) async {
        busy = true; error = nil
        defer { busy = false }
        guard let url = URL(string: base + "/Users/AuthenticateByName") else {
            error = "服务器地址无效"; return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
        req.httpBody = try? JSONSerialization.data(
            withJSONObject: ["Username": username, "Pw": password])
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                error = "登录失败（检查地址/账号/密码）"; return
            }
            let auth = try JSONDecoder().decode(AuthResponse.self, from: data)
            token = auth.AccessToken; userId = auth.User.Id
            EmbyKeychain.save("token", auth.AccessToken)
            EmbyKeychain.save("userId", auth.User.Id)
            UserDefaults.standard.set(server, forKey: "embyServer")
            UserDefaults.standard.set(username, forKey: "embyUsername")
            isLoggedIn = true
        } catch { self.error = "连接失败：\(error.localizedDescription)" }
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
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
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

    /// 播放地址：mp4/mov 直链 static，其余（mkv 等）走 HLS 转码；也可手动选
    func playURL(_ item: EmbyItem, hls: Bool) -> (String, [String: String]) {
        let headers = token.map { ["X-Emby-Token": $0] } ?? [:]
        if hls {
            return ("\(base)/Videos/\(item.Id)/master.m3u8?DeviceId=\(deviceId)&MediaSourceId=\(item.Id)", headers)
        }
        return ("\(base)/Videos/\(item.Id)/stream?static=true&DeviceId=\(deviceId)", headers)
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
struct EmbyItem: Decodable, Identifiable, Hashable {
    let Id: String
    let Name: String
    let itemType: String
    enum CodingKeys: String, CodingKey { case Id, Name, ProductionYear, ImageTags, MediaSources; case itemType = "Type" }
    let ProductionYear: Int?
    let ImageTags: [String: String]?
    let MediaSources: [MediaSource]?
    struct MediaSource: Decodable, Hashable { let Container: String? }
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
                .frame(width: 44, height: 64).foregroundStyle(.indigo)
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
        let (url, headers) = client.playURL(item, hls: hls)
        onPlay(url, headers)
    }
}

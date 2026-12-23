import SwiftUI
import AVFoundation
import AMSMB2
import UniformTypeIdentifiers

// MARK: - 网络存储挂载（原型文件页：SMB / WebDAV）

enum StorageProtocol: String, Codable, CaseIterable, Identifiable {
    case smb = "SMB"
    case webdav = "WebDAV"
    var id: String { rawValue }
    var defaultPort: String { self == .smb ? "445" : "5244" }
}

struct StorageMount: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var name: String
    var proto: StorageProtocol
    var host: String          // SMB: IP/域名；WebDAV: 可带 http(s)://
    var port: String
    var share: String         // SMB: /共享名/子目录；WebDAV: /dav/子目录
    var username: String
    var displayHost: String { host + (port.isEmpty ? "" : ":\(port)") + share }
}

enum NASKeychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.huahua.LiveCaptionPlayer.nas",
         kSecAttrAccount as String: key]
    }
    static func save(_ key: String, _ value: String) {
        SecItemDelete(query(key) as CFDictionary)
        guard !value.isEmpty else { return }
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

struct NASEntry: Identifiable, Hashable {
    var name: String
    var path: String          // 挂载内绝对路径（/ 开头）
    var isDirectory: Bool
    var size: Int64
    var id: String { path }
    var isVideo: Bool {
        ["mp4", "mov", "m4v", "mkv", "avi", "webm", "ts"]
            .contains((name as NSString).pathExtension.lowercased())
    }
    var isSRT: Bool { (name as NSString).pathExtension.lowercased() == "srt" }
    var meta: String {
        if isDirectory { return "文件夹" }
        let s = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        let ext = (name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? s : "\(s) · \(ext)"
    }
}

enum NASError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

// MARK: - WebDAV 客户端（PROPFIND 列目录，Basic 鉴权直链播放）

enum WebDAVClient {
    static func baseURL(_ mount: StorageMount) -> URL? {
        var host = mount.host.trimmingCharacters(in: .whitespaces)
        if !host.contains("://") { host = "http://" + host }
        var comps = URLComponents(string: host)
        if let p = Int(mount.port), comps?.port == nil { comps?.port = p }
        var share = mount.share
        if !share.hasPrefix("/") { share = "/" + share }
        comps?.path = share
        return comps?.url
    }

    static func authHeaders(_ mount: StorageMount) -> [String: String] {
        guard !mount.username.isEmpty else { return [:] }
        let password = NASKeychain.load(mount.id) ?? ""
        let raw = "\(mount.username):\(password)"
        return ["Authorization": "Basic " + Data(raw.utf8).base64EncodedString()]
    }

    static func fileURL(_ mount: StorageMount, path: String) -> URL? {
        guard let base = baseURL(mount) else { return nil }
        // path 为挂载内路径；拼到 base 的父级根上需去掉 share 前缀重复
        var share = mount.share
        if !share.hasPrefix("/") { share = "/" + share }
        var rel = path
        if rel.hasPrefix(share) { rel = String(rel.dropFirst(share.count)) }
        var url = base
        for part in rel.split(separator: "/") {
            url.appendPathComponent(String(part))
        }
        return url
    }

    static func list(_ mount: StorageMount, path: String) async throws -> [NASEntry] {
        guard let url = fileURL(mount, path: path) else {
            throw NASError.message("WebDAV 地址无效，请检查主机/端口/路径")
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        for (k, v) in authHeaders(mount) { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <propfind xmlns="DAV:"><prop><displayname/><resourcetype/><getcontentlength/></prop></propfind>
        """.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard code == 207 || code == 200 else {
            throw NASError.message(code == 401 || code == 403
                ? "WebDAV 鉴权失败（HTTP \(code)），请检查账号密码"
                : "WebDAV 列目录失败（HTTP \(code)）")
        }
        return parse(data, mount: mount, currentPath: path)
    }

    private static func parse(_ data: Data, mount: StorageMount,
                              currentPath: String) -> [NASEntry] {
        let parser = WebDAVParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        var share = mount.share
        if !share.hasPrefix("/") { share = "/" + share }
        let current = currentPath.hasSuffix("/") ? String(currentPath.dropLast()) : currentPath
        return parser.items.compactMap { item in
            // href 可能是完整 URL 或绝对路径，统一取 path 并解码
            let hrefPath = URL(string: item.href)?.path ?? item.href
            let decoded = hrefPath.removingPercentEncoding ?? hrefPath
            var p = decoded
            if p.hasSuffix("/") { p = String(p.dropLast()) }
            guard p != current, !p.isEmpty else { return nil }
            let name = item.displayName.isEmpty
                ? (p as NSString).lastPathComponent : item.displayName
            guard !name.isEmpty else { return nil }
            return NASEntry(name: name, path: p, isDirectory: item.isCollection,
                            size: item.size)
        }
        .sorted { $0.isDirectory != $1.isDirectory ? $0.isDirectory
            : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

private final class WebDAVParser: NSObject, XMLParserDelegate {
    struct Item { var href = ""; var displayName = ""; var isCollection = false; var size: Int64 = 0 }
    var items: [Item] = []
    private var current: Item?
    private var text = ""
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        text = ""
        if local == "response" { current = Item() }
        if local == "collection" { current?.isCollection = true }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local {
        case "href": current?.href = value
        case "displayname": current?.displayName = value
        case "getcontentlength": current?.size = Int64(value) ?? 0
        case "response":
            if let c = current, !c.href.isEmpty { items.append(c) }
            current = nil
        default: break
        }
        text = ""
    }
}

// MARK: - SMB 客户端（AMSMB2，Range 流式播放）

final class SMBClient {
    private var managers: [String: SMB2Manager] = [:]
    private let lock = NSLock()
    static let shared = SMBClient()

    /// share 形如 /共享名/子目录：第一段为共享名，其余为根路径
    static func splitShare(_ share: String) -> (name: String, root: String) {
        let parts = share.split(separator: "/").map(String.init)
        guard let first = parts.first else { return ("", "/") }
        let rest = parts.dropFirst().joined(separator: "/")
        return (first, rest.isEmpty ? "/" : "/" + rest)
    }

    func manager(for mount: StorageMount) async throws -> SMB2Manager {
        lock.lock()
        if let m = managers[mount.id] { lock.unlock(); return m }
        lock.unlock()
        let host = mount.host.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "smb://", with: "")
        var urlString = "smb://\(host)"
        if let p = Int(mount.port), p != 445 { urlString += ":\(p)" }
        guard let url = URL(string: urlString) else {
            throw NASError.message("SMB 地址无效，请检查主机")
        }
        let credential = mount.username.isEmpty
            ? URLCredential(user: "guest", password: "", persistence: .none)
            : URLCredential(user: mount.username,
                            password: NASKeychain.load(mount.id) ?? "",
                            persistence: .none)
        guard let manager = SMB2Manager(url: url, credential: credential) else {
            throw NASError.message("SMB 客户端创建失败")
        }
        let (shareName, _) = Self.splitShare(mount.share)
        guard !shareName.isEmpty else {
            throw NASError.message("请填写共享目录路径，如 /Anime_RAW")
        }
        do {
            try await manager.connectShare(name: shareName)
        } catch {
            throw NASError.message("SMB 连接失败：\(error.localizedDescription)（检查主机/共享名/账号密码）")
        }
        lock.lock(); managers[mount.id] = manager; lock.unlock()
        return manager
    }

    func invalidate(_ mountId: String) {
        lock.lock(); managers[mountId] = nil; lock.unlock()
    }

    func list(_ mount: StorageMount, path: String) async throws -> [NASEntry] {
        let manager = try await manager(for: mount)
        let (_, root) = Self.splitShare(mount.share)
        let smbPath = path == "/" ? root : path
        let items: [[URLResourceKey: Any]]
        do {
            items = try await manager.contentsOfDirectory(atPath: smbPath)
        } catch {
            throw NASError.message("SMB 列目录失败：\(error.localizedDescription)")
        }
        return items.compactMap { dict in
            guard let name = dict[.nameKey] as? String, !name.isEmpty,
                  name != ".", name != ".." else { return nil }
            let isDir = (dict[.isDirectoryKey] as? Bool) ?? false
            let size = (dict[.fileSizeKey] as? NSNumber)?.int64Value ?? 0
            let base = smbPath == "/" ? "" : smbPath
            return NASEntry(name: name, path: base + "/" + name,
                            isDirectory: isDir, size: size)
        }
        .sorted { $0.isDirectory != $1.isDirectory ? $0.isDirectory
            : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// SMB 流式资源加载器：AVPlayer 按 Range 请求，逐段从 SMB 读取。
/// 预识别管线走 AVAssetReader 读同一 asset，同样经此加载器。
final class SMBResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let manager: SMB2Manager
    private let path: String
    private let size: Int64
    private let queue = DispatchQueue(label: "subly.smb.loader")

    init(manager: SMB2Manager, path: String, size: Int64) {
        self.manager = manager
        self.path = path
        self.size = size
    }

    func makeAsset(fileName: String) -> AVURLAsset {
        var comps = URLComponents()
        comps.scheme = "sublysmb"
        comps.host = "nas"
        comps.path = "/" + fileName
        let asset = AVURLAsset(url: comps.url!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource
                        loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = UTType(filenameExtension:
                (path as NSString).pathExtension)?.identifier
                ?? "public.movie"
            info.contentLength = size
            info.isByteRangeAccessSupported = true
        }
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let offset = dataRequest.requestedOffset
        let length = Int64(dataRequest.requestedLength)
        let end = min(offset + length, size)
        guard offset < end else {
            loadingRequest.finishLoading()
            return true
        }
        let manager = self.manager
        let path = self.path
        Task {
            do {
                // 分块读取，避免大 Range 一次占满内存
                var cursor = offset
                while cursor < end {
                    let chunkEnd = min(cursor + 4 * 1024 * 1024, end)
                    let data = try await manager.contents(
                        atPath: path, range: UInt64(cursor)..<UInt64(chunkEnd))
                    if data.isEmpty { break }
                    dataRequest.respond(with: data)
                    cursor += Int64(data.count)
                }
                loadingRequest.finishLoading()
            } catch {
                loadingRequest.finishLoading(with: error)
            }
        }
        return true
    }
}

import Foundation

/// 自动检查更新：查 GitHub 公开仓库 Releases，取最高语义版本与当前版本比较。
/// 发现新版后可在 App 内直接下载 IPA（进度+重试），下完弹系统共享表单选 LC/SideStore 安装。
/// 自动检查失败静默（不打扰），手动检查才显示失败状态。
@MainActor
final class UpdateChecker: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable(version: String, url: URL, ipaURL: URL?)
        case failed
    }

    enum DownloadState: Equatable {
        case idle
        case downloading(fraction: Double)
        case downloaded(fileURL: URL)
        case failed
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var downloadState: DownloadState = .idle
    /// 下载完成待弹共享表单的文件（视图消费后置 nil）
    @Published var shareFileURL: URL?

    private static let releasesAPI =
        "https://api.github.com/repos/sainuoatm/LiveCaptionPlayer/releases?per_page=30"

    private var downloadTask: URLSessionDownloadTask?
    private var pendingVersion: String?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    var availableUpdate: (version: String, url: URL, ipaURL: URL?)? {
        if case let .updateAvailable(version, url, ipaURL) = state {
            return (version, url, ipaURL)
        }
        return nil
    }

    /// 启动时自动检查（静默）；manual=true 为设置页手动检查。
    func check(manual: Bool = false) {
        if state == .checking { return }
        if manual { state = .checking }
        Task {
            do {
                var req = URLRequest(url: URL(string: Self.releasesAPI)!)
                req.setValue("application/vnd.github+json",
                             forHTTPHeaderField: "Accept")
                req.timeoutInterval = 10
                let (data, response) = try await URLSession.shared.data(for: req)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }
                let releases = try JSONDecoder().decode([Release].self, from: data)
                // 只认 vX.Y.Z 形式的 App 版本标签（仓库里还有模型等非版本 Release）
                let candidates = releases.compactMap {
                    r -> (version: String, url: URL, ipaURL: URL?)? in
                    guard let v = Self.parseVersion(r.tagName),
                          let url = URL(string: r.htmlUrl) else { return nil }
                    let ipa = r.assets.first { $0.name.lowercased().hasSuffix(".ipa") }
                        .flatMap { URL(string: $0.browserDownloadUrl) }
                    return (v, url, ipa)
                }
                guard let latest = candidates.max(by: {
                    Self.compare($0.version, $1.version) == .orderedAscending
                }) else { throw URLError(.cannotParseResponse) }
                if Self.compare(latest.version, currentVersion) == .orderedDescending {
                    state = .updateAvailable(version: latest.version,
                                             url: latest.url, ipaURL: latest.ipaURL)
                } else {
                    state = .upToDate
                }
            } catch {
                // 自动检查失败静默：保持 idle，不弹任何提示
                state = manual ? .failed : .idle
            }
        }
    }

    /// App 内下载新版 IPA，下完自动弹共享表单。
    func downloadUpdate() {
        guard let update = availableUpdate, let ipaURL = update.ipaURL else { return }
        if case .downloading = downloadState { return }
        // 已下好同一版本直接弹共享表单，不重复下载
        if case let .downloaded(fileURL) = downloadState,
           FileManager.default.fileExists(atPath: fileURL.path) {
            shareFileURL = fileURL
            return
        }
        pendingVersion = update.version
        downloadState = .downloading(fraction: 0)
        let session = URLSession(configuration: .default, delegate: self,
                                 delegateQueue: nil)
        var req = URLRequest(url: ipaURL)
        req.setValue("Subly", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        downloadTask = task
        task.resume()
    }

    private struct Release: Decodable {
        let tagName: String
        let htmlUrl: String
        let assets: [Asset]
        struct Asset: Decodable {
            let name: String
            let browserDownloadUrl: String
            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadUrl = "browser_download_url"
            }
        }
        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlUrl = "html_url"
            case assets
        }
    }

    /// "v0.1.20" -> "0.1.20"；非纯数字点分版本返回 nil
    static func parseVersion(_ tag: String) -> String? {
        var t = tag
        if t.hasPrefix("v") || t.hasPrefix("V") { t.removeFirst() }
        let parts = t.split(separator: ".")
        guard parts.count >= 2,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) })
        else { return nil }
        return t
    }

    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

extension UpdateChecker: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in
            if case .downloading = self.downloadState {
                self.downloadState = .downloading(fraction: fraction)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // 临时文件在回调返回后即删，先同步搬到 Documents/Updates
        let fm = FileManager.default
        let dir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Updates", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("Subly-update.ipa")
        try? fm.removeItem(at: dest)
        let ok = (try? fm.moveItem(at: location, to: dest)) != nil
        Task { @MainActor in
            if ok {
                self.downloadState = .downloaded(fileURL: dest)
                self.shareFileURL = dest  // 自动弹共享表单选 LC/SideStore
            } else {
                self.downloadState = .failed
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard error != nil else { return }
        Task { @MainActor in
            if case .downloading = self.downloadState {
                self.downloadState = .failed
            }
        }
    }
}

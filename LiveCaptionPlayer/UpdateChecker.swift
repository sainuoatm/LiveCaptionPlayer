import Foundation

/// 自动检查更新：查 GitHub 公开仓库 Releases，取最高语义版本与当前版本比较。
/// 自动检查失败静默（不打扰），手动检查才显示失败状态。
@MainActor
final class UpdateChecker: ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable(version: String, url: URL)
        case failed
    }

    @Published private(set) var state: State = .idle

    private static let releasesAPI =
        "https://api.github.com/repos/sainuoatm/LiveCaptionPlayer/releases?per_page=30"

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    var availableUpdate: (version: String, url: URL)? {
        if case let .updateAvailable(version, url) = state { return (version, url) }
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
                let candidates = releases.compactMap { r -> (version: String, url: URL)? in
                    guard let v = Self.parseVersion(r.tagName),
                          let url = URL(string: r.htmlUrl) else { return nil }
                    return (v, url)
                }
                guard let latest = candidates.max(by: {
                    Self.compare($0.version, $1.version) == .orderedAscending
                }) else { throw URLError(.cannotParseResponse) }
                if Self.compare(latest.version, currentVersion) == .orderedDescending {
                    state = .updateAvailable(version: latest.version, url: latest.url)
                } else {
                    state = .upToDate
                }
            } catch {
                // 自动检查失败静默：保持 idle，不弹任何提示
                state = manual ? .failed : .idle
            }
        }
    }

    private struct Release: Decodable {
        let tagName: String
        let htmlUrl: String
        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlUrl = "html_url"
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

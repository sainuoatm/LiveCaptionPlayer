import SwiftUI
import WebKit

struct SniffedVideo: Identifiable, Equatable {
    let url: String
    var id: String { url }
    var displayName: String {
        guard let u = URL(string: url) else { return url }
        let file = u.lastPathComponent.isEmpty ? u.host ?? url : u.lastPathComponent
        if let host = u.host { return "\(host) / \(file)" }
        return file
    }
    var isHLS: Bool { url.lowercased().contains(".m3u8") }
}

/// 内置浏览器多标签：每标签独立 WKWebView 与嗅探候选，互不串扰。
@MainActor
final class BrowserViewModel: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {
    struct Tab: Identifiable {
        let id = UUID()
        let webView: WKWebView
        var addressText = ""
        var title = ""
        var candidates: [SniffedVideo] = []
        var progress: Double = 0
        var isLoading = false
        var canGoBack = false
        var canGoForward = false
        var label: String {
            if !title.isEmpty { return title }
            if let host = URL(string: addressText)?.host { return host }
            return "新标签"
        }
    }
    @Published var tabs: [Tab] = []
    @Published var activeId: UUID?
    var onPlayVideo: ((String, [String: String]) -> Void)?
    var onFloatVideo: ((String, [String: String]) -> Void)?
    var onFullscreenVideo: ((String, [String: String]) -> Void)?
    private var observations: [UUID: [NSKeyValueObservation]] = [:]
    private var started = false

    var activeIndex: Int? { tabs.firstIndex { $0.id == activeId } }
    var active: Tab? { activeIndex.map { tabs[$0] } }
    var webView: WKWebView {
        if tabs.isEmpty { newTab() }
        return active?.webView ?? tabs[0].webView
    }
    // 兼容旧接口：均指向当前标签
    var addressText: String {
        get { active?.addressText ?? "" }
        set { if let i = activeIndex { tabs[i].addressText = newValue } }
    }
    var candidates: [SniffedVideo] { active?.candidates ?? [] }
    var progress: Double { active?.progress ?? 0 }
    var isLoading: Bool { active?.isLoading ?? false }
    var canGoBack: Bool { active?.canGoBack ?? false }
    var canGoForward: Bool { active?.canGoForward ?? false }
    var pageTitle: String { active?.title ?? "" }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        let last = UserDefaults.standard.string(forKey: "browserLastURL")
        newTab(url: last.flatMap { URL(string: $0) })
    }

    func newTab(url: URL? = nil) {
        let view = makeWebView()
        let tab = Tab(webView: view)
        tabs.append(tab)
        activeId = tab.id
        observe(tab)
        if let url { view.load(URLRequest(url: url)) }
        else { view.loadHTMLString(Self.homeHTML, baseURL: nil) }
    }

    func select(_ id: UUID) { activeId = id }

    func close(_ id: UUID) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[i].webView.stopLoading()
        observations[id] = nil
        tabs.remove(at: i)
        if tabs.isEmpty { newTab(); return }
        if activeId == id {
            activeId = tabs[min(i, tabs.count - 1)].id
        }
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let controller = WKUserContentController()
        controller.add(self, name: "videoSniffer")
        controller.addUserScript(WKUserScript(source: Self.snifferJS,
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
        config.userContentController = controller
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        return view
    }

    private func observe(_ tab: Tab) {
        let id = tab.id, view = tab.webView
        func upd(_ f: @escaping (inout Tab) -> Void) {
            Task { @MainActor in
                guard let i = self.tabs.firstIndex(where: { $0.id == id }) else { return }
                f(&self.tabs[i])
            }
        }
        observations[id] = [
            view.observe(\.estimatedProgress, options: [.new]) { v, _ in upd { $0.progress = v.estimatedProgress } },
            view.observe(\.isLoading, options: [.new]) { v, _ in upd { $0.isLoading = v.isLoading } },
            view.observe(\.canGoBack, options: [.new]) { v, _ in upd { $0.canGoBack = v.canGoBack } },
            view.observe(\.canGoForward, options: [.new]) { v, _ in upd { $0.canGoForward = v.canGoForward } },
            view.observe(\.url, options: [.new]) { v, _ in
                if let u = v.url { upd { $0.addressText = u.absoluteString } }
            },
            view.observe(\.title, options: [.new]) { v, _ in upd { $0.title = v.title ?? "" } },
        ]
    }

    func submitAddress() {
        let raw = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let target: URL?
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            target = URL(string: raw)
        } else if raw.contains("."), !raw.contains(" ") {
            target = URL(string: "https://" + raw)
        } else {
            let q = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
            target = URL(string: "https://www.bing.com/search?q=" + q)
        }
        if let target { webView.load(URLRequest(url: target)) }
    }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }

    enum PlayMode { case player, floating, fullscreen }
    func play(_ video: SniffedVideo, mode: PlayMode = .player) {
        let view = webView
        let pageURL = view.url
        view.evaluateJavaScript(
            "document.querySelectorAll('video').forEach(function(v){try{v.pause()}catch(e){}})",
            completionHandler: nil)
        view.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            Task { @MainActor in
                guard let self else { return }
                var headers: [String: String] = [:]
                if let pageURL { headers["Referer"] = pageURL.absoluteString }
                if let ua = view.customUserAgent { headers["User-Agent"] = ua }
                let host = URL(string: video.url)?.host ?? ""
                let matched = cookies.filter { cookie in
                    let domain = cookie.domain.hasPrefix(".")
                        ? String(cookie.domain.dropFirst()) : cookie.domain
                    return host == domain || host.hasSuffix("." + domain)
                        || (pageURL?.host.map { $0 == domain || $0.hasSuffix("." + domain) } ?? false)
                }
                if !matched.isEmpty {
                    headers["Cookie"] = matched.map { "\($0.name)=\($0.value)" }
                        .joined(separator: "; ")
                }
                switch mode {
                case .player: self.onPlayVideo?(video.url, headers)
                case .floating: self.onFloatVideo?(video.url, headers)
                case .fullscreen: self.onFullscreenVideo?(video.url, headers)
                }
            }
        }
    }

    nonisolated func userContentController(_ userContentController: WKUserContentController,
                                           didReceive message: WKScriptMessage) {
        guard message.name == "videoSniffer",
              let url = message.body as? String else { return }
        let view = message.webView
        Task { @MainActor in self.addCandidate(url, from: view) }
    }
    private func addCandidate(_ raw: String, from view: WKWebView?) {
        let lower = raw.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return }
        guard lower.contains(".mp4") || lower.contains(".m3u8") || lower.contains(".m4v")
        else { return }
        guard let i = tabs.firstIndex(where: { $0.webView === view }) else { return }
        guard !tabs[i].candidates.contains(where: { $0.url == raw }) else { return }
        tabs[i].candidates.append(SniffedVideo(url: raw))
        if tabs[i].candidates.count > 50 {
            tabs[i].candidates.removeFirst(tabs[i].candidates.count - 50)
        }
    }

    nonisolated func webView(_ webView: WKWebView,
                             didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            if let i = self.tabs.firstIndex(where: { $0.webView === webView }) {
                self.tabs[i].candidates = []
            }
            if let url = webView.url, url.scheme == "http" || url.scheme == "https" {
                UserDefaults.standard.set(url.absoluteString, forKey: "browserLastURL")
                var history = UserDefaults.standard.stringArray(
                    forKey: "browserHistory") ?? []
                history.removeAll { $0 == url.absoluteString }
                history.insert(url.absoluteString, at: 0)
                UserDefaults.standard.set(Array(history.prefix(50)),
                                          forKey: "browserHistory")
            }
        }
    }

    private static let snifferJS = """
    (function() {
      if (window.__lcpSniffer) return; window.__lcpSniffer = true;
      function report(u) {
        try {
          if (!u || typeof u !== 'string') return;
          var abs = new URL(u, location.href).href;
          var low = abs.toLowerCase();
          if (low.indexOf('.mp4') >= 0 || low.indexOf('.m3u8') >= 0 || low.indexOf('.m4v') >= 0) {
            window.webkit.messageHandlers.videoSniffer.postMessage(abs);
          }
        } catch (e) {}
      }
      function scan() {
        document.querySelectorAll('video').forEach(function(v) {
          report(v.currentSrc); report(v.src);
          v.querySelectorAll('source').forEach(function(s) { report(s.src); });
        });
      }
      var origFetch = window.fetch;
      if (origFetch) {
        window.fetch = function(input, init) {
          try { report(typeof input === 'string' ? input : (input && input.url)); } catch (e) {}
          return origFetch.apply(this, arguments);
        };
      }
      var origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url) {
        try { report(url); } catch (e) {}
        return origOpen.apply(this, arguments);
      };
      document.addEventListener('play', function(e) {
        if (e.target && e.target.tagName === 'VIDEO') { report(e.target.currentSrc); report(e.target.src); }
      }, true);
      document.addEventListener('loadedmetadata', function(e) {
        if (e.target && e.target.tagName === 'VIDEO') { report(e.target.currentSrc); }
      }, true);
      try {
        new MutationObserver(function() { scan(); })
          .observe(document.documentElement, {childList: true, subtree: true});
      } catch (e) {}
      setInterval(scan, 2000);
      scan();
    })();
    """

    private static let homeHTML = """
    <!DOCTYPE html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">
    <style>body{font-family:-apple-system,sans-serif;padding:32px 20px;color:#333}
    h2{font-size:20px}p{color:#888;line-height:1.6}</style></head><body>
    <h2>内置浏览器</h2>
    <p>在上方输入网址或关键词开始浏览。页面里检测到 mp4 / m3u8 视频时，底部会出现「用字幕播放器播放」按钮，点选即可带实时字幕播放。</p>
    <p>注意：blob / MSE 加密流和 DRM 视频（如各大视频站会员播放）嗅探不到直链，只能播公开直链与普通 HLS。</p>
    </body></html>
    """
}

struct BrowserTabView: View {
    @ObservedObject var vm: BrowserViewModel
    @State private var showCandidates = false
    @State private var showTabGrid = false
    @State private var showHistory = false
    @State private var sniffCapsuleHidden = false

    private var tabStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(vm.tabs) { tab in
                    HStack(spacing: 4) {
                        Text(tab.label).font(.caption).lineLimit(1)
                            .frame(maxWidth: 110)
                        if !tab.candidates.isEmpty {
                            Text("\(tab.candidates.count)")
                                .font(.caption2.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(SublyTheme.accent, in: Capsule())
                        }
                        Button { vm.close(tab.id) } label: {
                            Image(systemName: "xmark").font(.caption2.bold())
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(tab.id == vm.activeId
                                ? SublyTheme.accent.opacity(0.18)
                                : Color.secondary.opacity(0.10),
                                in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9)
                        .stroke(tab.id == vm.activeId ? SublyTheme.accent : .clear, lineWidth: 1))
                    .onTapGesture { vm.select(tab.id) }
                }
                Button { vm.newTab() } label: {
                    Image(systemName: "plus").font(.caption.bold())
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(Color.secondary.opacity(0.10),
                                    in: RoundedRectangle(cornerRadius: 9))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                tabStrip
                Divider()
                HStack(spacing: 4) {
                    Button { vm.goBack() } label: {
                        Image(systemName: "chevron.left").frame(width: 32, height: 36)
                    }.disabled(!vm.canGoBack)
                    Button { vm.goForward() } label: {
                        Image(systemName: "chevron.right").frame(width: 32, height: 36)
                    }.disabled(!vm.canGoForward)
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill").font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("输入网址或搜索", text: Binding(get: { vm.addressText }, set: { vm.addressText = $0 }))
                            .autocapitalization(.none).autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.go)
                            .onSubmit { vm.submitAddress() }
                        if !vm.addressText.isEmpty {
                            Button { vm.addressText = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 38)
                    .background(Color.secondary.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 10))
                    Button { vm.reload() } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 32, height: 36)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 8)

                if vm.isLoading {
                    ProgressView(value: vm.progress)
                        .progressViewStyle(.linear)
                }

                ZStack(alignment: .bottom) {
                    WebViewRepresentable(webView: vm.webView).id(vm.activeId)
                    if !vm.candidates.isEmpty {
                        HStack {
                            Spacer()
                            if sniffCapsuleHidden {
                                Button { sniffCapsuleHidden = false } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "chevron.left")
                                        Text("\(vm.candidates.count)")
                                            .font(.caption.bold())
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 10)
                                    .background(SublyTheme.accent)
                                    .foregroundStyle(.white)
                                    .clipShape(Capsule())
                                    .shadow(radius: 4)
                                }
                                .accessibilityLabel("展开嗅探胶囊")
                            } else {
                                HStack(spacing: 6) {
                                    Button { showCandidates = true } label: {
                                        Label("嗅探到 \(vm.candidates.count) 个视频",
                                              systemImage: "captions.bubble.fill")
                                            .font(.subheadline.bold())
                                    }
                                    Button { sniffCapsuleHidden = true } label: {
                                        Image(systemName: "chevron.right")
                                            .font(.caption.bold())
                                    }
                                    .accessibilityLabel("隐藏到侧边")
                                }
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .background(SublyTheme.accent)
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                                .shadow(radius: 4)
                            }
                        }
                        .padding(.trailing, sniffCapsuleHidden ? 2 : 14)
                        .padding(.bottom, 14)
                        .animation(.easeInOut(duration: 0.2),
                                   value: sniffCapsuleHidden)
                    }
                }
            }
            .navigationTitle(vm.pageTitle.isEmpty ? "浏览器" : vm.pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button { showHistory = true } label: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .accessibilityLabel("浏览与播放记录")
                        Button { showTabGrid = true } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "square.on.square")
                                Text("\(vm.tabs.count)")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(SublyTheme.accent, in: Capsule())
                                    .offset(x: 8, y: -8)
                            }
                        }
                        .accessibilityLabel("多标签管理")
                    }
                }
            }
            .sheet(isPresented: $showTabGrid) { tabGridSheet }
            .sheet(isPresented: $showHistory) { historySheet }
            .onAppear { vm.startIfNeeded() }
            .sheet(isPresented: $showCandidates) {
                NavigationStack {
                    List(vm.candidates) { video in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: video.isHLS ? "antenna.radiowaves.left.and.right" : "film")
                                    .foregroundStyle(SublyTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(video.displayName).font(.footnote).lineLimit(2).truncationMode(.middle)
                                    Text(video.url).font(.caption2)
                                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                }
                            }
                            HStack(spacing: 8) {
                                Button {
                                    showCandidates = false
                                    vm.play(video, mode: .floating)
                                } label: {
                                    Label("悬浮", systemImage: "pip.enter")
                                }.buttonStyle(.bordered).frame(maxWidth: .infinity)
                                Button {
                                    showCandidates = false
                                    vm.play(video, mode: .fullscreen)
                                } label: {
                                    Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                                }.buttonStyle(.bordered).frame(maxWidth: .infinity)
                                Button {
                                    showCandidates = false
                                    vm.play(video)
                                } label: {
                                    Label("字幕播放器", systemImage: "captions.bubble.fill")
                                }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
                            }
                            .font(.footnote).controlSize(.small)
                            .frame(maxWidth: .infinity)
                        }
                        .padding(.vertical, 2)
                    }
                    .navigationTitle("选择视频")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        Button("取消") { showCandidates = false }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    /// 标签页网格（原型多标签管理）：卡片切换/关闭/新建
    private var tabGridSheet: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12)],
                          spacing: 12) {
                    ForEach(vm.tabs) { tab in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: "safari")
                                    .foregroundStyle(SublyTheme.accent)
                                Spacer()
                                Button { vm.close(tab.id) } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(tab.label).font(.subheadline.weight(.medium))
                                .lineLimit(2)
                            Text(tab.addressText.isEmpty ? "新标签页" : tab.addressText)
                                .font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            if !tab.candidates.isEmpty {
                                Text("嗅探到 \(tab.candidates.count) 个视频")
                                    .font(.caption2)
                                    .foregroundStyle(SublyTheme.accent)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(tab.id == vm.activeId
                                    ? SublyTheme.accent.opacity(0.12)
                                    : SublyTheme.surfaceCard,
                                    in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(tab.id == vm.activeId
                                          ? SublyTheme.accent.opacity(0.6)
                                          : Color.primary.opacity(0.07),
                                          lineWidth: SublyTheme.hairlineWidth))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            vm.select(tab.id)
                            showTabGrid = false
                        }
                    }
                    Button {
                        vm.newTab()
                        showTabGrid = false
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "plus.circle")
                                .font(.title2).foregroundStyle(SublyTheme.accent)
                            Text("新标签页").font(.subheadline)
                                .foregroundStyle(.primary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 28)
                        .background(SublyTheme.surfaceCard,
                                    in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            .background(SublyTheme.canvas)
            .navigationTitle("标签页（\(vm.tabs.count)）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showTabGrid = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// 历史与缓存记录（原型）：浏览历史 + 播放历史，点击打开
    private var historySheet: some View {
        let browse = UserDefaults.standard.stringArray(
            forKey: "browserHistory") ?? []
        let played = UserDefaults.standard.stringArray(
            forKey: "urlHistory") ?? []
        return NavigationStack {
            List {
                if !played.isEmpty {
                    Section("播放记录") {
                        ForEach(played, id: \.self) { url in
                            Button {
                                showHistory = false
                                vm.onPlayVideo?(url, [:])
                            } label: {
                                Label(url, systemImage: "play.circle.fill")
                                    .lineLimit(1).truncationMode(.middle)
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
                Section("浏览记录") {
                    if browse.isEmpty {
                        Text("暂无浏览记录").foregroundStyle(.secondary)
                    } else {
                        ForEach(browse, id: \.self) { url in
                            Button {
                                showHistory = false
                                vm.addressText = url
                                vm.submitAddress()
                            } label: {
                                Label(url, systemImage: "safari")
                                    .lineLimit(1).truncationMode(.middle)
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
                Section("常用影音站点") {
                    ForEach([("YouTube", "https://www.youtube.com"),
                             ("哔哩哔哩", "https://www.bilibili.com"),
                             ("TVer", "https://tver.jp"),
                             ("ABEMA", "https://abema.tv")],
                            id: \.0) { site in
                        Button {
                            showHistory = false
                            vm.addressText = site.1
                            vm.submitAddress()
                        } label: {
                            Label(site.0, systemImage: "play.rectangle")
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
            .navigationTitle("历史与缓存记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showHistory = false }
                }
                if !browse.isEmpty {
                    ToolbarItem(placement: .destructiveAction) {
                        Button("清空浏览记录", role: .destructive) {
                            UserDefaults.standard.removeObject(
                                forKey: "browserHistory")
                            showHistory = false
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

}

/// 容器视图：切标签时把当前标签的 WKWebView 换入。
/// 直接 return webView 会被 SwiftUI 复用旧视图，updateUIView 不换，
/// 导致新标签已加载（如 Google）却仍显示旧标签的说明占位页。
private struct WebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        embed(webView, in: container)
        return container
    }
    func updateUIView(_ container: UIView, context: Context) {
        guard webView.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        embed(webView, in: container)
    }
    private func embed(_ view: WKWebView, in container: UIView) {
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

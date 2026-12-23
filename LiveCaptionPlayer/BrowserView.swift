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
        var isHome = true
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
        if let url {
            if let i = tabs.firstIndex(where: { $0.id == tab.id }) {
                tabs[i].isHome = false
            }
            view.load(URLRequest(url: url))
        }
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
        if let target {
            if let i = activeIndex { tabs[i].isHome = false }
            webView.load(URLRequest(url: target))
        }
    }
    func open(urlString: String) {
        guard let url = URL(string: urlString) else { return }
        if let i = activeIndex { tabs[i].isHome = false }
        webView.load(URLRequest(url: url))
    }
    func stopLoading() { webView.stopLoading() }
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

}

struct BrowserTabView: View {
    @ObservedObject var vm: BrowserViewModel
    @State private var showTabGrid = false
    @State private var showHistory = false
    @State private var sniffDocked = false
    @State private var sniffExpanded = false
    @FocusState private var addressFocused: Bool

    private let bookmarks: [(name: String, url: String, badge: String)] = [
        ("TVer 日剧", "https://tver.jp", "JP"),
        ("YouTube", "https://www.youtube.com", "YT"),
        ("ABEMA", "https://abema.tv", "AB"),
        ("巴哈动画疯", "https://ani.gamer.com.tw", "TW"),
        ("NicoNico", "https://www.nicovideo.jp", "NN"),
        ("哔哩哔哩", "https://www.bilibili.com", "BL"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ZStack(alignment: .bottomTrailing) {
                if showTabGrid {
                    tabGrid
                } else if vm.active?.isHome == true {
                    homePage
                } else {
                    WebViewRepresentable(webView: vm.webView).id(vm.activeId)
                }
                if !vm.candidates.isEmpty && !showTabGrid {
                    sniffer
                        .padding(.bottom, 96)
                }
            }
        }
        .background(SublyTheme.canvas)
        .sheet(isPresented: $showHistory) { historySheet }
        .onAppear { vm.startIfNeeded() }
        .onChange(of: vm.activeId) { _, _ in
            sniffExpanded = false
            sniffDocked = false
        }
    }

    // MARK: - 顶部极简地址栏（原型：地址胶囊 + 历史方钮 + 标签计数方钮 / 次行导航）
    private var topBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: vm.isLoading ? "arrow.triangle.2.circlepath"
                                  : (vm.addressText.hasPrefix("https") ? "lock.fill" : "globe"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .symbolEffect(.rotate, isActive: vm.isLoading)
                    TextField("输入网址或搜索视频站点…",
                              text: Binding(get: { vm.addressText },
                                            set: { vm.addressText = $0 }))
                        .font(.system(size: 13))
                        .autocapitalization(.none).autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($addressFocused)
                        .onSubmit { vm.submitAddress() }
                    if addressFocused && !vm.addressText.isEmpty {
                        Button { vm.addressText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(addressFocused
                                  ? SublyTheme.accent.opacity(0.55)
                                  : Color.primary.opacity(0.08),
                                  lineWidth: addressFocused ? 1 : SublyTheme.hairlineWidth))

                squareButton(icon: "clock.arrow.circlepath", active: false) {
                    showHistory = true
                }
                .accessibilityLabel("浏览与播放记录")

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showTabGrid.toggle()
                    }
                } label: {
                    Text("\(vm.tabs.count)")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(showTabGrid ? .white : .primary)
                        .frame(width: 32, height: 32)
                        .background(showTabGrid ? SublyTheme.accent
                                    : Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(showTabGrid ? SublyTheme.accent
                                          : Color.primary.opacity(0.08),
                                          lineWidth: SublyTheme.hairlineWidth))
                }
                .accessibilityLabel("多标签管理")
            }

            HStack(spacing: 14) {
                Button { vm.goBack() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                }
                .disabled(!vm.canGoBack)
                .opacity(vm.canGoBack ? 1 : 0.3)
                Button { vm.goForward() } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                }
                .disabled(!vm.canGoForward)
                .opacity(vm.canGoForward ? 1 : 0.3)
                Button {
                    if vm.isLoading { vm.stopLoading() } else { vm.reload() }
                } label: {
                    Image(systemName: vm.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                }
                Spacer()
                Text(vm.pageTitle.isEmpty
                     ? (vm.active?.isHome == true ? "新标签页" : "")
                     : vm.pageTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 170)
                Spacer()
                Button {
                    vm.newTab()
                    showTabGrid = false
                } label: {
                    Text("+ 新标签")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SublyTheme.accent)
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 4)
            .padding(.top, 7)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(SublyTheme.surfaceCard)
        .overlay(alignment: .bottom) {
            if vm.isLoading {
                GeometryReader { geo in
                    Rectangle()
                        .fill(SublyTheme.accent)
                        .frame(width: geo.size.width * max(0.04, vm.progress),
                               height: 2)
                        .animation(.easeOut(duration: 0.25), value: vm.progress)
                }
                .frame(height: 2)
            } else {
                Divider()
            }
        }
    }

    private func squareButton(icon: String, active: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(active ? .white : .primary)
                .frame(width: 32, height: 32)
                .background(active ? SublyTheme.accent
                            : Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.08),
                                  lineWidth: SublyTheme.hairlineWidth))
        }
    }

    // MARK: - 起始页（原型 home：常用站点 3 列 + 最近播放）
    private var homePage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("常用影音站点")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10),
                                         count: 3), spacing: 10) {
                    ForEach(bookmarks, id: \.name) { bm in
                        Button { vm.open(urlString: bm.url) } label: {
                            VStack(spacing: 6) {
                                Text(bm.badge)
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(SublyTheme.accent)
                                    .frame(width: 36, height: 36)
                                    .background(SublyTheme.accent.opacity(0.14),
                                                in: RoundedRectangle(cornerRadius: 12))
                                Text(bm.name)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(SublyTheme.surfaceCard,
                                        in: RoundedRectangle(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16)
                                .strokeBorder(Color.primary.opacity(0.07),
                                              lineWidth: SublyTheme.hairlineWidth))
                        }
                        .buttonStyle(.plain)
                    }
                }

                let played = UserDefaults.standard.stringArray(forKey: "urlHistory") ?? []
                if !played.isEmpty {
                    Text("最近播放记录")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.top, 20).padding(.bottom, 8)
                    VStack(spacing: 8) {
                        ForEach(Array(played.prefix(6)), id: \.self) { url in
                            HStack(spacing: 10) {
                                Image(systemName: "play.circle.fill")
                                    .foregroundStyle(SublyTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(URL(string: url)?.host ?? url)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Text(url)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Button { vm.onPlayVideo?(url, [:]) } label: {
                                    Text("字幕播放")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(SublyTheme.accent)
                                        .padding(.horizontal, 10).padding(.vertical, 5)
                                        .background(SublyTheme.accent.opacity(0.14),
                                                    in: Capsule())
                                }
                            }
                            .padding(12)
                            .background(SublyTheme.surfaceCard,
                                        in: RoundedRectangle(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16)
                                .strokeBorder(Color.primary.opacity(0.07),
                                              lineWidth: SublyTheme.hairlineWidth))
                        }
                    }
                }

                Text("页面里检测到 mp4 / m3u8 时右侧会出现嗅探胶囊，可悬浮、全屏或用字幕播放器播放。blob / MSE 加密流与 DRM 嗅探不到直链。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                    .padding(.top, 20)
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 110)
        }
        .background(SublyTheme.canvas)
    }

    // MARK: - 标签网格（原型内嵌网格，选中靛蓝描边 + 视频流绿标）
    private var tabGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("标签页 (\(vm.tabs.count))")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button {
                        vm.newTab()
                        showTabGrid = false
                    } label: {
                        Text("+ 新建标签")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(SublyTheme.accent, in: Capsule())
                    }
                }
                .padding(.bottom, 12)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                                    GridItem(.flexible(), spacing: 10)],
                          spacing: 10) {
                    ForEach(vm.tabs) { tab in
                        let selected = tab.id == vm.activeId
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 4) {
                                Text(tab.label)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                Spacer()
                                Button { vm.close(tab.id) } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.secondary)
                                        .padding(4)
                                }
                            }
                            VStack(spacing: 4) {
                                Image(systemName: "globe")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.secondary.opacity(0.6))
                                Text(tab.isHome ? "起始页书签"
                                     : (URL(string: tab.addressText)?.host
                                        ?? tab.addressText))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                                if !tab.candidates.isEmpty {
                                    Text("\(tab.candidates.count) 个视频流")
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(SublyTheme.ready)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(SublyTheme.ready.opacity(0.14),
                                                    in: Capsule())
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 96)
                            .background(Color.primary.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 12))
                        }
                        .padding(10)
                        .background(selected ? SublyTheme.accent.opacity(0.10)
                                    : SublyTheme.surfaceCard,
                                    in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(selected ? SublyTheme.accent
                                          : Color.primary.opacity(0.08),
                                          lineWidth: selected ? 1.2
                                          : SublyTheme.hairlineWidth))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            vm.select(tab.id)
                            showTabGrid = false
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 110)
        }
        .background(SublyTheme.canvas)
    }

    // MARK: - 侧边嗅探胶囊（原型：深色玻璃胶囊 / 贴边半胶囊 / 展开面板）
    @ViewBuilder
    private var sniffer: some View {
        if sniffExpanded {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11))
                        .foregroundStyle(SublyTheme.ready)
                    Text("嗅探源 (\(vm.candidates.count))")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button {
                        sniffExpanded = false
                        sniffDocked = true
                    } label: {
                        Text("贴边").font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Button { sniffExpanded = false } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.bottom, 8)
                Divider()
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(vm.candidates) { video in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Text(video.displayName)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(video.isHLS ? "M3U8" : "MP4")
                                        .font(.system(size: 9, weight: .bold,
                                                      design: .monospaced))
                                        .foregroundStyle(SublyTheme.accent)
                                }
                                HStack(spacing: 6) {
                                    sniffAction("悬浮播", filled: false) {
                                        sniffExpanded = false
                                        vm.play(video, mode: .floating)
                                    }
                                    sniffAction("全屏开", filled: true) {
                                        sniffExpanded = false
                                        vm.play(video, mode: .fullscreen)
                                    }
                                    sniffAction("字幕播", filled: false) {
                                        sniffExpanded = false
                                        vm.play(video)
                                    }
                                }
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .padding(.top, 8)
                }
                .frame(maxHeight: 240)
            }
            .padding(10)
            .frame(width: 252)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.primary.opacity(0.12),
                              lineWidth: SublyTheme.hairlineWidth))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .padding(.trailing, 10)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        } else if sniffDocked {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { sniffDocked = false }
            } label: {
                HStack(spacing: 1) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .bold))
                    Text("\(vm.candidates.count)")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.vertical, 9)
                .padding(.leading, 7).padding(.trailing, 4)
                .background(SublyTheme.accent.opacity(0.92))
                .clipShape(UnevenRoundedRectangle(
                    topLeadingRadius: 999, bottomLeadingRadius: 999))
                .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
            }
            .accessibilityLabel("展开嗅探胶囊")
            .transition(.move(edge: .trailing))
        } else {
            HStack(spacing: 0) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        sniffExpanded = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(SublyTheme.ready)
                            .frame(width: 6, height: 6)
                        Text("\(vm.candidates.count) 个视频流")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .padding(.horizontal, 11).padding(.vertical, 8)
                }
                Divider().frame(height: 16)
                    .overlay(Color.white.opacity(0.15))
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        sniffDocked = true
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7).padding(.vertical, 8)
                }
                .accessibilityLabel("隐藏到侧边")
            }
            .foregroundStyle(.primary)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule()
                .strokeBorder(SublyTheme.accent.opacity(0.35),
                              lineWidth: SublyTheme.hairlineWidth))
            .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
            .padding(.trailing, 10)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }

    private func sniffAction(_ title: String, filled: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(filled ? .white : .primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(filled ? SublyTheme.accent
                            : Color.primary.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 历史 Sheet（原型分段：播放记录 / 浏览记录，卡片行）
    private var historySheet: some View {
        HistorySheet(vm: vm, dismiss: { showHistory = false })
    }
}

private struct HistorySheet: View {
    @ObservedObject var vm: BrowserViewModel
    var dismiss: () -> Void
    @State private var segment = 0
    @State private var browse: [String] =
        UserDefaults.standard.stringArray(forKey: "browserHistory") ?? []
    private var played: [String] {
        UserDefaults.standard.stringArray(forKey: "urlHistory") ?? []
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("", selection: $segment) {
                    Text("播放记录").tag(0)
                    Text("浏览记录").tag(1)
                }
                .pickerStyle(.segmented)

                ScrollView {
                    VStack(spacing: 8) {
                        if segment == 0 {
                            if played.isEmpty { empty("暂无播放记录") }
                            ForEach(played, id: \.self) { url in
                                row(icon: "play.circle.fill", url: url,
                                    actionTitle: "字幕播放") {
                                    dismiss()
                                    vm.onPlayVideo?(url, [:])
                                }
                            }
                        } else {
                            if browse.isEmpty { empty("暂无浏览记录") }
                            ForEach(browse, id: \.self) { url in
                                row(icon: "globe", url: url,
                                    actionTitle: "打开") {
                                    dismiss()
                                    vm.open(urlString: url)
                                }
                            }
                            if !browse.isEmpty {
                                Button(role: .destructive) {
                                    UserDefaults.standard.removeObject(
                                        forKey: "browserHistory")
                                    browse = []
                                } label: {
                                    Text("清空浏览记录")
                                        .font(.system(size: 13))
                                }
                                .padding(.top, 6)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .background(SublyTheme.canvas)
            .navigationTitle("历史与缓存记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func empty(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
    }

    private func row(icon: String, url: String, actionTitle: String,
                     action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(SublyTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(URL(string: url)?.host ?? url)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(url)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button(action: action) {
                Text(actionTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(SublyTheme.accent, in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .background(SublyTheme.surfaceCard,
                    in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(Color.primary.opacity(0.07),
                          lineWidth: SublyTheme.hairlineWidth))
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

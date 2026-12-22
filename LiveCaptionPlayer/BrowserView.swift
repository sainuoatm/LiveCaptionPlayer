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

/// 内置浏览器：WKWebView + 视频直链嗅探（video 元素 + fetch/XHR 拦截）
@MainActor
final class BrowserViewModel: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {
    @Published var addressText = ""
    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var candidates: [SniffedVideo] = []
    @Published var pageTitle = ""

    /// 选中候选后回调：(直链, 请求头) -> 切到播放器播放
    var onPlayVideo: ((String, [String: String]) -> Void)?
    var onFloatVideo: ((String, [String: String]) -> Void)?
    var onFullscreenVideo: ((String, [String: String]) -> Void)?

    private(set) lazy var webView: WKWebView = makeWebView()
    private var observations: [NSKeyValueObservation] = []
    private var started = false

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
        observations = [
            view.observe(\.estimatedProgress, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in self?.progress = v.estimatedProgress }
            },
            view.observe(\.isLoading, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in self?.isLoading = v.isLoading }
            },
            view.observe(\.canGoBack, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in self?.canGoBack = v.canGoBack }
            },
            view.observe(\.canGoForward, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in self?.canGoForward = v.canGoForward }
            },
            view.observe(\.url, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in
                    if let url = v.url { self?.addressText = url.absoluteString }
                }
            },
            view.observe(\.title, options: [.new]) { [weak self] v, _ in
                Task { @MainActor in self?.pageTitle = v.title ?? "" }
            },
        ]
        return view
    }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        if let last = UserDefaults.standard.string(forKey: "browserLastURL"),
           let url = URL(string: last) {
            webView.load(URLRequest(url: url))
        } else {
            addressText = ""
            webView.loadHTMLString(Self.homeHTML, baseURL: nil)
        }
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

    /// 选中候选：暂停网页视频，收集 Referer + Cookie 后交给播放器
    enum PlayMode { case player, floating, fullscreen }
    func play(_ video: SniffedVideo, mode: PlayMode = .player) {
        let pageURL = webView.url
        webView.evaluateJavaScript(
            "document.querySelectorAll('video').forEach(function(v){try{v.pause()}catch(e){}})",
            completionHandler: nil)
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            Task { @MainActor in
                guard let self else { return }
                var headers: [String: String] = [:]
                if let pageURL { headers["Referer"] = pageURL.absoluteString }
                if let ua = self.webView.customUserAgent { headers["User-Agent"] = ua }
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

    // MARK: - WKScriptMessageHandler

    nonisolated func userContentController(_ userContentController: WKUserContentController,
                                           didReceive message: WKScriptMessage) {
        guard message.name == "videoSniffer",
              let url = message.body as? String else { return }
        Task { @MainActor in self.addCandidate(url) }
    }

    private func addCandidate(_ raw: String) {
        let lower = raw.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return }
        guard lower.contains(".mp4") || lower.contains(".m3u8") || lower.contains(".m4v")
        else { return }
        guard !candidates.contains(where: { $0.url == raw }) else { return }
        candidates.append(SniffedVideo(url: raw))
        if candidates.count > 50 { candidates.removeFirst(candidates.count - 50) }
    }

    // MARK: - WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView,
                             didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            self.candidates = []
            if let url = webView.url, url.scheme == "http" || url.scheme == "https" {
                UserDefaults.standard.set(url.absoluteString, forKey: "browserLastURL")
            }
        }
    }

    // MARK: - 嗅探脚本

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

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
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
                        TextField("输入网址或搜索", text: $vm.addressText)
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
                    WebViewRepresentable(webView: vm.webView)
                    if !vm.candidates.isEmpty {
                        Button {
                            showCandidates = true
                        } label: {
                            Label("用字幕播放器播放（\(vm.candidates.count) 个视频）",
                                  systemImage: "captions.bubble.fill")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .background(Color.accentColor)
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                                .shadow(radius: 4)
                        }
                        .padding(.horizontal, 16).padding(.bottom, 14)
                    }
                }
            }
            .navigationTitle(vm.pageTitle.isEmpty ? "浏览器" : vm.pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { vm.startIfNeeded() }
            .sheet(isPresented: $showCandidates) {
                NavigationStack {
                    List(vm.candidates) { video in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: video.isHLS ? "antenna.radiowaves.left.and.right" : "film")
                                    .foregroundStyle(.indigo)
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
}

private struct WebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

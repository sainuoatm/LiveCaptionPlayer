import AVFoundation
import AVKit
import Photos
import SwiftUI

/// 播放日志 URL 脱敏：保留 scheme/host/路径/参数名（定位 401/403/404
/// 与缺参数足够），api_key/PlaySessionId/token 等值一律打码，
/// 绝不让凭据进调试日志（日志会被复制分享）。
enum PlaybackURLSanitizer {
    private static let sensitive: Set<String> = [
        "api_key", "apikey", "playsessionid", "token", "access_token",
        "x-emby-token", "deviceid", "userid", "tag", "signature", "key",
    ]
    static func describe(_ urlString: String) -> String {
        guard let url = URL(string: urlString) else {
            return "<无效URL 长度=\(urlString.count)>"
        }
        return describe(url)
    }
    static func describe(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return "\(url.scheme ?? "?")://\(url.host ?? "?")\(url.path)" }
        comps.user = nil
        comps.password = nil
        if let items = comps.queryItems, !items.isEmpty {
            comps.queryItems = items.map { item in
                if sensitive.contains(item.name.lowercased()) {
                    return URLQueryItem(name: item.name, value: "***")
                }
                let v = item.value ?? ""
                return URLQueryItem(name: item.name,
                                    value: v.count > 48 ? String(v.prefix(48)) + "…" : v)
            }
        }
        return comps.string ?? url.path
    }
    /// NSError 全链：domain/code/描述 + underlying（AVPlayer 失败真因
    /// 常埋在 NSUnderlyingError 里，只看 localizedDescription 定位不了）
    static func describe(_ error: Error?) -> String {
        guard let error else { return "无 error 对象" }
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let e = current, depth < 4 {
            parts.append("\(e.domain) code=\(e.code) \(e.localizedDescription)")
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return parts.joined(separator: " ← ")
    }
}

@MainActor
final class PlayerViewModel: ObservableObject {
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Float = 1.0
    @Published var errorMessage: String?
    /// 视频真实宽高比（宽/高），未知时 16:9；视频区按此自适应高度去黑边
    @Published var videoAspect: Double = 16.0 / 9.0
    @Published var bufferedUntil: Double = 0

    let player = AVPlayer()
    private let tap = AudioTap()
    private var timeObserver: Any?
    weak var captions: CaptionEngine?
    private var currentURLString: String?
    private var currentAsset: AVURLAsset?
    private var currentHeaders: [String: String] = [:]
    private var smbLoader: SMBResourceLoader?
    private var lastSavedSecond = -1
    private var pipController: AVPictureInPictureController?
    weak var playerLayer: AVPlayerLayer?
    private var tapTask: Task<Void, Never>?
    private var tapInstalledTrackID: CMPersistentTrackID?
    private var itemStatusObserver: NSKeyValueObservation?
    private var loadSerial = 0

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        tap.onSamples = { [weak self] samples in self?.captions?.append(samples) }
        tap.onStatus = { [weak self] ok, message in
            Task { @MainActor in
                self?.captions?.logCapture(
                    key: ok ? "tap-installed" : "tap-failed-\(message)",
                    message: "[音频捕获\(ok ? "" : "未就绪")：\(message)]")
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                if let d = self.player.currentItem?.duration.seconds, d.isFinite { self.duration = d }
                self.isPlaying = self.player.rate > 0
                if let size = self.player.currentItem?.presentationSize,
                   size.width > 0, size.height > 0 {
                    let aspect = Double(size.width / size.height)
                    if abs(aspect - self.videoAspect) > 0.01 {
                        self.videoAspect = aspect
                    }
                }
                if let range = self.player.currentItem?.loadedTimeRanges.first?.timeRangeValue {
                    self.bufferedUntil = range.start.seconds + range.duration.seconds
                }
                self.saveProgressIfNeeded()
            }
        }
    }

    func load(urlString: String, headers: [String: String] = [:]) {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespaces)),
              url.scheme == "http" || url.scheme == "https" || url.isFileURL else {
            errorMessage = "URL 无效，请输入 http/https 视频直链"
            return
        }
        errorMessage = nil
        let asset: AVURLAsset
        if headers.isEmpty {
            asset = AVURLAsset(url: url)
        } else {
            // 浏览器嗅探来的直链带 Referer/Cookie，避免站点 403
            asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": headers
            ])
        }
        let item = AVPlayerItem(asset: asset)
        // HLS 转码流：让 AVPlayer 尽量多缓冲，Emby/Jellyfin 的 ffmpeg
        // 按分片请求推进，缓冲太浅时预识别抢跑未来分片会把转码任务
        // 反复拽走，播放端反而断粮
        if url.pathExtension.lowercased() == "m3u8" {
            item.preferredForwardBufferDuration = 30
        }
        currentURLString = urlString.trimmingCharacters(in: .whitespaces)
        lastSavedSecond = -1
        loadSerial += 1
        let serial = loadSerial
        player.replaceCurrentItem(with: item)
        currentAsset = asset
        currentHeaders = headers
        captions?.reset()
        captions?.startPrefetch(asset: asset, from: 0, headers: headers)
        captions?.logCapture(
            key: "playback-load-\(serial)",
            message: "[播放加载#\(serial) url=\(PlaybackURLSanitizer.describe(url)) 请求头=[\(headers.keys.sorted().joined(separator: ","))]（值不记日志；HLS 分片是否带头取决于系统，鉴权应主要靠 URL 内 api_key/PlaySessionId）]")
        observeItemStatus(item, serial: serial)
        scheduleTapInstall(on: item)
        // 进度记忆：同 URL 续播（离结尾太近则从头）
        if let saved = Self.savedProgress(for: currentURLString ?? ""), saved > 5 {
            Task {
                if let duration = try? await asset.load(.duration),
                   duration.seconds.isFinite, saved < duration.seconds - 10 {
                    self.seek(to: saved)
                }
            }
        }
        player.play()
        player.rate = rate
    }

    /// SMB 流式播放：自定义资源加载器按 Range 从 NAS 读取，
    /// 预识别与实时捕获走同一 asset
    func loadSMB(asset: AVURLAsset, loader: SMBResourceLoader,
                 displayURL: String) {
        errorMessage = nil
        smbLoader = loader
        let item = AVPlayerItem(asset: asset)
        currentURLString = displayURL
        lastSavedSecond = -1
        loadSerial += 1
        player.replaceCurrentItem(with: item)
        currentAsset = asset
        currentHeaders = [:]
        observeItemStatus(item, serial: loadSerial)
        captions?.reset()
        captions?.startPrefetch(asset: asset, from: 0, headers: [:])
        scheduleTapInstall(on: item)
        if let saved = Self.savedProgress(for: displayURL), saved > 5 {
            Task {
                if let duration = try? await asset.load(.duration),
                   duration.seconds.isFinite, saved < duration.seconds - 10 {
                    self.seek(to: saved)
                }
            }
        }
        player.play()
        player.rate = rate
    }

    /// item 状态观察：ready 记时长/轨道，failed 把错误全链 +
    /// AVPlayerItemErrorLog（HLS 的 HTTP 状态码在这里）+ 脱敏 URL
    /// 一并进日志并显示到界面。旧版失败只在 tap 轮询里记一句
    /// localizedDescription，全屏黑屏无任何可定位信息。
    private func observeItemStatus(_ item: AVPlayerItem, serial: Int) {
        itemStatusObserver?.invalidate()
        itemStatusObserver = item.observe(\.status, options: [.new]) {
            [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    let d = item.duration.seconds
                    self.captions?.logCapture(
                        key: "playback-ready-\(serial)",
                        message: "[播放就绪#\(serial) 时长=\(d.isFinite ? String(format: "%.1f", d) : "未知")s 画面=\(Int(item.presentationSize.width))x\(Int(item.presentationSize.height))]")
                case .failed:
                    self.reportPlaybackFailure(item: item, serial: serial)
                default:
                    break
                }
            }
        }
    }

    private func reportPlaybackFailure(item: AVPlayerItem, serial: Int) {
        let urlText = currentURLString.map(PlaybackURLSanitizer.describe)
            ?? "<无URL>"
        var detail = "[播放失败#\(serial) url=\(urlText) 错误=\(PlaybackURLSanitizer.describe(item.error))"
        if let playerError = player.error {
            detail += " player错误=\(PlaybackURLSanitizer.describe(playerError))"
        }
        // HLS 拉流的 HTTP 状态（401/403/404/500）只在 errorLog 里
        if let events = item.errorLog()?.events, !events.isEmpty {
            let lines = events.suffix(5).map { e in
                "HTTP\(e.errorStatusCode) \(e.errorDomain) \(e.errorComment ?? "") uri=\(e.uri.map(PlaybackURLSanitizer.describe) ?? "-")"
            }
            detail += " errorLog=[\(lines.joined(separator: " | "))]"
        } else {
            detail += " errorLog=空（未发出/未记录 HTTP 请求，查地址可达性与本地网络权限）"
        }
        if let access = item.accessLog()?.events.last {
            detail += " accessLog末条: uri=\(access.uri.map(PlaybackURLSanitizer.describe) ?? "-") 传输字节=\(access.numberOfBytesTransferred) 指示码率=\(Int(access.indicatedBitrate))"
        }
        detail += "]"
        captions?.logCapture(key: "playback-failed-\(serial)", message: detail)
        errorMessage = "播放失败：\(item.error?.localizedDescription ?? "未知错误")。详情已写入调试日志（错误域/码、HTTP 状态、脱敏 URL）。"
    }

    /// 等 item readyToPlay 且音频轨加载后再挂 tap；轨道变化时重挂。
    /// HLS（尤其加密 HLS）轨道是异步出现的，过早挂 audioMix 会无效、
    /// 实时识别收不到 PCM。挂上后若长时间无 PCM，日志明确告警。
    private func scheduleTapInstall(on item: AVPlayerItem) {
        tapTask?.cancel()
        tapInstalledTrackID = nil
        tapTask = Task { [weak self] in
            var warnedNoPCM = false
            for tick in 0..<120 {  // 最多等 60 秒
                if Task.isCancelled { return }
                guard let self, self.player.currentItem === item else { return }
                if item.status == .failed {
                    // 失败详情由 observeItemStatus 统一记录（含 HTTP 状态）
                    return
                }
                let tracks = (try? await item.asset.loadTracks(withMediaType: .audio)) ?? []
                if item.status == .readyToPlay, let track = tracks.first,
                   self.tapInstalledTrackID != track.trackID {
                    if await self.tap.install(on: item) {
                        self.tapInstalledTrackID = track.trackID
                    }
                }
                // 播放中 8 秒仍无 PCM：明确告警原因方向。
                // HLS 分片管线已启用（或当前就是 HLS 走分片管线）时
                // tap 无 PCM 属预期，不报这条告警
                if !warnedNoPCM, tick > 16, self.player.rate > 0,
                   (self.captions?.receivedSamples ?? 0) == 0,
                   self.captions?.hlsPipelineActive != true,
                   self.captions?.hlsPipelineExpected != true {
                    warnedNoPCM = true
                    self.captions?.logCapture(
                        key: "no-pcm",
                        message: "[音频捕获告警：播放中 8 秒未收到 PCM（tap已挂=\(self.tapInstalledTrackID != nil)，item状态=\(item.status.rawValue)，音频轨数=\(tracks.count)）。若为加密/DRM 流可能无法捕获]")
                }
                if self.tapInstalledTrackID != nil,
                   (self.captions?.receivedSamples ?? 0) > 0 {
                    return  // 捕获正常，结束轮询
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    func togglePlay() {
        if player.rate > 0 {
            player.pause()
        } else if duration > 0, currentTime >= duration - 0.5 {
            // 已播完再点播放 = 重播：seek 回开头（seek 内 reset +
            // startPrefetch 重新触发预识别并清时间线），再播放
            seek(to: 0)
            player.play(); player.rate = rate
        } else {
            player.play(); player.rate = rate
        }
    }

    func seek(to seconds: Double) {
        let target = min(max(seconds, 0), duration > 0 ? duration : seconds)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        captions?.reset()
        if let currentAsset {
            captions?.startPrefetch(asset: currentAsset, from: target, headers: currentHeaders)
        }
    }

    func seek(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func setRate(_ r: Float) {
        rate = r
        if player.rate > 0 { player.rate = r }
    }

    /// 长按临时倍速（不改变菜单选定的 rate）
    func setTemporaryRate(_ r: Float?) {
        if player.rate > 0 { player.rate = r ?? rate }
    }

    // MARK: - 进度记忆

    private func saveProgressIfNeeded() {
        guard let url = currentURLString, duration > 0 else { return }
        let second = Int(currentTime)
        guard second != lastSavedSecond, second % 5 == 0 else { return }
        lastSavedSecond = second
        var dict = UserDefaults.standard.dictionary(forKey: "playbackProgress") as? [String: Double] ?? [:]
        if currentTime > duration - 10 {
            dict.removeValue(forKey: url)
        } else {
            dict[url] = currentTime
        }
        if dict.count > 100 { dict = Dictionary(uniqueKeysWithValues: Array(dict.prefix(100))) }
        UserDefaults.standard.set(dict, forKey: "playbackProgress")
    }

    private static func savedProgress(for url: String) -> Double? {
        (UserDefaults.standard.dictionary(forKey: "playbackProgress") as? [String: Double])?[url]
    }

    // MARK: - 画中画

    func registerPlayerLayer(_ layer: AVPlayerLayer) {
        playerLayer = layer
        if pipController == nil, AVPictureInPictureController.isPictureInPictureSupported() {
            pipController = AVPictureInPictureController(playerLayer: layer)
            pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        }
    }

    func togglePictureInPicture() {
        guard let pipController else {
            errorMessage = "当前设备不支持画中画"
            return
        }
        if pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else {
            pipController.startPictureInPicture()
        }
    }

    // MARK: - 截图保存到相册

    /// 截帧并合成当前双语字幕（captionLines 为空则纯画面）后存相册
    func captureScreenshot(captionLines: [String] = [],
                           completion: @escaping (String) -> Void) {
        guard let asset = player.currentItem?.asset else {
            completion("还没有可截图的视频")
            return
        }
        let time = player.currentTime()
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, _, _ in
            guard let image else {
                Task { @MainActor in completion("截图失败（该流可能不支持截帧）") }
                return
            }
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    Task { @MainActor in completion("没有相册权限，请在系统设置里允许添加照片") }
                    return
                }
                let finalImage = Self.compositeCaptions(
                    onto: UIImage(cgImage: image), lines: captionLines)
                PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: finalImage)
                } completionHandler: { success, _ in
                    Task { @MainActor in
                        completion(success ? "截图已保存到相册" : "保存到相册失败")
                    }
                }
            }
        }
    }
    /// 把字幕行合成到截图底部：半透明黑底圆角条 + 白字居中，
    /// 字号按图宽比例缩放，长句自动缩字号适配
    nonisolated private static func compositeCaptions(onto image: UIImage,
                                          lines: [String]) -> UIImage {
        let texts = lines.filter { !$0.isEmpty }
        guard !texts.isEmpty else { return image }
        let size = image.size
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            image.draw(at: .zero)
            let baseFont = max(size.width * 0.032, 14)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            var rendered: [(String, [NSAttributedString.Key: Any], CGSize)] = []
            for (i, text) in texts.enumerated() {
                // 末行（译文）更大更粗，原文行略小
                let fontSize = i == texts.count - 1 ? baseFont : baseFont * 0.82
                let font = UIFont.systemFont(
                    ofSize: fontSize,
                    weight: i == texts.count - 1 ? .semibold : .regular)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph,
                ]
                let bound = (text as NSString).boundingRect(
                    with: CGSize(width: size.width * 0.88, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin], attributes: attrs,
                    context: nil).size
                rendered.append((text, attrs, bound))
            }
            let padX = size.width * 0.02
            let padY = baseFont * 0.35
            let lineGap = baseFont * 0.18
            let blockWidth = min(size.width * 0.92,
                                 (rendered.map(\.2.width).max() ?? 0) + padX * 2)
            let blockHeight = rendered.reduce(0) { $0 + $1.2.height }
                + lineGap * CGFloat(max(rendered.count - 1, 0)) + padY * 2
            let blockRect = CGRect(
                x: (size.width - blockWidth) / 2,
                y: size.height - blockHeight - size.height * 0.045,
                width: blockWidth, height: blockHeight)
            UIColor.black.withAlphaComponent(0.55).setFill()
            UIBezierPath(roundedRect: blockRect,
                         cornerRadius: baseFont * 0.45).fill()
            var y = blockRect.minY + padY
            for (text, attrs, bound) in rendered {
                (text as NSString).draw(
                    in: CGRect(x: blockRect.minX + padX, y: y,
                               width: blockWidth - padX * 2,
                               height: bound.height),
                    withAttributes: attrs)
                y += bound.height + lineGap
            }
        }
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect
    var onLayer: ((AVPlayerLayer) -> Void)?
    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView(player: player)
        if let layer = view.layer as? AVPlayerLayer {
            layer.videoGravity = gravity
            onLayer?(layer)
        }
        return view
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        (uiView.layer as? AVPlayerLayer)?.videoGravity = gravity
    }
}

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    init(player: AVPlayer) {
        super.init(frame: .zero)
        (layer as? AVPlayerLayer)?.player = player
        (layer as? AVPlayerLayer)?.videoGravity = .resizeAspect
        backgroundColor = .black
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

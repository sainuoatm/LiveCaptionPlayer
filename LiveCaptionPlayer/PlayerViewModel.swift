import AVFoundation
import AVKit
import Photos
import SwiftUI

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
        currentURLString = urlString.trimmingCharacters(in: .whitespaces)
        lastSavedSecond = -1
        player.replaceCurrentItem(with: item)
        currentAsset = asset
        currentHeaders = headers
        captions?.reset()
        captions?.startPrefetch(asset: asset, from: 0, headers: headers)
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
        player.replaceCurrentItem(with: item)
        currentAsset = asset
        currentHeaders = [:]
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
                    self.captions?.logCapture(
                        key: "item-failed",
                        message: "[播放失败：\(item.error?.localizedDescription ?? "未知错误")，无音频可捕获]")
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

    func captureScreenshot(completion: @escaping (String) -> Void) {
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
                PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: UIImage(cgImage: image))
                } completionHandler: { success, _ in
                    Task { @MainActor in
                        completion(success ? "截图已保存到相册" : "保存到相册失败")
                    }
                }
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

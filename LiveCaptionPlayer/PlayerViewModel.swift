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

    let player = AVPlayer()
    private let tap = AudioTap()
    private var timeObserver: Any?
    weak var captions: CaptionEngine?
    private var currentURLString: String?
    private var currentAsset: AVURLAsset?
    private var currentHeaders: [String: String] = [:]
    private var lastSavedSecond = -1
    private var pipController: AVPictureInPictureController?
    weak var playerLayer: AVPlayerLayer?

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        tap.onSamples = { [weak self] samples in self?.captions?.append(samples) }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                if let d = self.player.currentItem?.duration.seconds, d.isFinite { self.duration = d }
                self.isPlaying = self.player.rate > 0
                self.saveProgressIfNeeded()
            }
        }
    }

    func load(urlString: String, headers: [String: String] = [:]) {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespaces)),
              url.scheme == "http" || url.scheme == "https" else {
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
        Task { await tap.install(on: item) }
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

    func togglePlay() {
        if player.rate > 0 { player.pause() } else { player.play(); player.rate = rate }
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
    var onLayer: ((AVPlayerLayer) -> Void)?
    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView(player: player)
        if let layer = view.layer as? AVPlayerLayer { onLayer?(layer) }
        return view
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {}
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

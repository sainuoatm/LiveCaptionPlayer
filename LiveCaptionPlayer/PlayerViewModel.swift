import AVFoundation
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
        player.replaceCurrentItem(with: item)
        captions?.reset()
        Task { await tap.install(on: item) }
        player.play()
        player.rate = rate
    }

    func togglePlay() {
        if player.rate > 0 { player.pause() } else { player.play(); player.rate = rate }
    }

    func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        captions?.reset()
    }

    func setRate(_ r: Float) {
        rate = r
        if player.rate > 0 { player.rate = r }
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView { PlayerUIView(player: player) }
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

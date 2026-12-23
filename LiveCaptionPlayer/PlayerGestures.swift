import SwiftUI
import UIKit
import MediaPlayer

/// 播放器手势层：单击显隐控制、双击左右 ±10s、长按倍速、
/// 横拖 seek 预览、纵拖左亮度/右音量。识别器互斥处理。
struct PlayerGestureOverlay: UIViewRepresentable {
    var onSingleTap: () -> Void
    var onDoubleTapSeek: (Double) -> Void          // -10 / +10
    var onLongPressBegan: () -> Void
    var onLongPressEnded: () -> Void
    var onPanSeekPreview: (Double) -> Void          // 横拖累计秒数预览
    var onPanSeekEnded: (Double) -> Void            // 松手跳转秒数
    var onPanVertical: (Bool, Double) -> Void       // (是否亮度, 增量比例 -1~1)
    var isLocked: Bool

    func makeUIView(context: Context) -> GestureView {
        let view = GestureView()
        view.backgroundColor = .clear
        view.callbacks = self
        return view
    }
    func updateUIView(_ uiView: GestureView, context: Context) {
        uiView.callbacks = self
        uiView.isLocked = isLocked
    }

    final class GestureView: UIView, UIGestureRecognizerDelegate {
        var callbacks: PlayerGestureOverlay?
        var isLocked = false

        private var panMode: PanMode = .none
        private var panStart: CGPoint = .zero
        private var lastBrightness: CGFloat = UIScreen.main.brightness
        private var lastVolume: Float = 0.5
        private enum PanMode { case none, seek, brightness, volume }

        override init(frame: CGRect) {
            super.init(frame: frame)
            let single = UITapGestureRecognizer(target: self, action: #selector(handleSingle))
            single.numberOfTapsRequired = 1
            let double = UITapGestureRecognizer(target: self, action: #selector(handleDouble(_:)))
            double.numberOfTapsRequired = 2
            single.require(toFail: double)
            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.35
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            for recognizer in [single, double, longPress, pan] {
                addGestureRecognizer(recognizer)
            }
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        @objc private func handleSingle() {
            callbacks?.onSingleTap()
        }

        @objc private func handleDouble(_ recognizer: UITapGestureRecognizer) {
            guard !isLocked else { return }
            let x = recognizer.location(in: self).x
            callbacks?.onDoubleTapSeek(x < bounds.width / 2 ? -10 : 10)
        }

        @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard !isLocked else { return }
            switch recognizer.state {
            case .began: callbacks?.onLongPressBegan()
            case .ended, .cancelled, .failed: callbacks?.onLongPressEnded()
            default: break
            }
        }

        @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard !isLocked else { return }
            let translation = recognizer.translation(in: self)
            switch recognizer.state {
            case .began:
                panStart = recognizer.location(in: self)
                panMode = .none
                lastBrightness = UIScreen.main.brightness
                lastVolume = Self.systemVolume()
            case .changed:
                if panMode == .none {
                    if abs(translation.x) > abs(translation.y) * 1.4, abs(translation.x) > 12 {
                        panMode = .seek
                    } else if abs(translation.y) > 12 {
                        panMode = panStart.x < bounds.width / 2 ? .brightness : .volume
                    }
                }
                switch panMode {
                case .seek:
                    // 全宽拖动约对应 120 秒
                    let seconds = Double(translation.x / max(bounds.width, 1)) * 120
                    callbacks?.onPanSeekPreview(seconds)
                case .brightness:
                    let delta = Double(-translation.y / max(bounds.height, 1))
                    UIScreen.main.brightness = min(max(lastBrightness + CGFloat(delta), 0.2), 1)
                    callbacks?.onPanVertical(true, Double(UIScreen.main.brightness))
                case .volume:
                    let delta = Float(-translation.y / max(bounds.height, 1))
                    let value = min(max(lastVolume + delta, 0), 1)
                    Self.setSystemVolume(value)
                    callbacks?.onPanVertical(false, Double(value))
                case .none:
                    break
                }
            case .ended, .cancelled, .failed:
                if panMode == .seek {
                    let seconds = Double(translation.x / max(bounds.width, 1)) * 120
                    callbacks?.onPanSeekEnded(seconds)
                }
                panMode = .none
            default:
                break
            }
        }

        // MARK: - 系统音量（MPVolumeView 滑杆）

        private static let volumeView = MPVolumeView(frame: .zero)
        static func systemVolume() -> Float {
            volumeSlider()?.value ?? AVAudioSession.sharedInstance().outputVolume
        }
        static func setSystemVolume(_ value: Float) {
            volumeSlider()?.setValue(value, animated: false)
        }
        private static func volumeSlider() -> UISlider? {
            volumeView.subviews.compactMap { $0 as? UISlider }.first
        }
    }
}

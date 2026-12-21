import AVFoundation
import MediaToolbox

/// 通过 MTAudioProcessingTap 捕获 AVPlayerItem 的 PCM 音频，
/// 下混为单声道并重采样到 16kHz Float32，回调给字幕引擎。
final class AudioTap {
    var onSamples: (([Float]) -> Void)?
    /// 安装结果回调：(成功, 说明)，供调试日志
    var onStatus: ((Bool, String) -> Void)?
    fileprivate var format: AudioStreamBasicDescription?

    @discardableResult
    func install(on item: AVPlayerItem) async -> Bool {
        let tracks = (try? await item.asset.loadTracks(withMediaType: .audio)) ?? []
        guard let track = tracks.first else {
            onStatus?(false, "资产暂无音频轨（HLS 轨道未加载完）")
            return false
        }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(self).toOpaque(),
            init: { _, clientInfo, tapStorageOut in tapStorageOut.pointee = clientInfo },
            finalize: { tap in
                let ptr = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<AudioTap>.fromOpaque(ptr).release()
            },
            prepare: { tap, _, processingFormat in
                let me = Unmanaged<AudioTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                me.format = processingFormat.pointee
            },
            unprepare: { _ in },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                var flags: MTAudioProcessingTapFlags = 0
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, numberFrames, bufferListInOut, &flags, nil, numberFramesOut)
                flagsOut.pointee = flags
                guard status == noErr else { return }
                let me = Unmanaged<AudioTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                me.handle(bufferList: bufferListInOut, frames: Int(numberFramesOut.pointee))
            }
        )
        // Xcode 26 起 MTAudioProcessingTapCreate 的 out 参数改为
        // MTAudioProcessingTap?（旧版 Unmanaged<...>），按编译器版本分开
        #if compiler(>=6.2)
        var tap: MTAudioProcessingTap?
        #else
        var tap: Unmanaged<MTAudioProcessingTap>?
        #endif
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            onStatus?(false, "MTAudioProcessingTap 创建失败 status=\(status)")
            return false
        }
        let params = AVMutableAudioMixInputParameters(track: track)
        #if compiler(>=6.2)
        params.audioTapProcessor = tap
        #else
        params.audioTapProcessor = tap.takeUnretainedValue()
        #endif
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
        onStatus?(true, "tap 已挂到音频轨 trackID=\(track.trackID)")
        return true
    }

    private func handle(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard let format, frames > 0 else { return }
        let channels = max(1, Int(format.mChannelsPerFrame))
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        var mono = [Float](repeating: 0, count: frames)
        // 假设 Float32（AVPlayer tap 默认格式）；非交织时每声道一个 buffer
        if abl.count >= channels {
            for ch in 0..<channels {
                guard let data = abl[ch].mData else { continue }
                let ptr = data.assumingMemoryBound(to: Float.self)
                for i in 0..<frames { mono[i] += ptr[i] / Float(channels) }
            }
        } else if let data = abl.first?.mData {
            let ptr = data.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                var sum: Float = 0
                for ch in 0..<channels { sum += ptr[i * channels + ch] }
                mono[i] = sum / Float(channels)
            }
        } else { return }
        onSamples?(Self.resample(mono, from: format.mSampleRate, to: 16000))
    }

    static func resample(_ input: [Float], from srcRate: Double, to dstRate: Double) -> [Float] {
        guard srcRate > 0, srcRate != dstRate, !input.isEmpty else { return input }
        let ratio = srcRate / dstRate
        let outCount = Int(Double(input.count) / ratio)
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let a = input[min(idx, input.count - 1)]
            let b = input[min(idx + 1, input.count - 1)]
            out[i] = a + (b - a) * frac
        }
        return out
    }
}

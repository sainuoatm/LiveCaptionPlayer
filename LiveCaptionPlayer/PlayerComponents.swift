import AVFoundation
import SwiftUI
import UIKit

// MARK: - SublyPlayerCoordinator
//
// 播放器 UI 状态与动作的统一入口（提示词 §8）：全屏沉浸态、首页嵌入态、
// 全局 PiP、浏览器悬浮窗四种形态共享同一 coordinator，因此进度之外的
// 旋转/镜像/锁定/标题来源/定时关闭在各形态间天然同步。
// 播放核心（AVPlayer）与识别（CaptionEngine）仍由各自对象持有，
// coordinator 只 bind 弱引用驱动动作，UI 不直接耦合 CoreML/Sherpa 细节。

enum SleepOption: Equatable, Hashable {
    case off
    case minutes(Int)
    case atFinish

    var label: String {
        switch self {
        case .off: return "关闭"
        case .minutes(let m): return "\(m) 分"
        case .atFinish: return "播完"
        }
    }
    var isActive: Bool { self != .off }
}

@MainActor
@Observable
final class SublyPlayerCoordinator {
    // 画面变换（仅作用于视频渲染层，字幕层隔离在外）
    var rotation = 0               // 0/90/180/270 顺时针
    var mirrored = false
    // HUD 状态
    var controlsVisible = true
    var locked = false
    // 当前媒体
    var title = ""
    var sourceLabel = ""           // Emby · Home NAS / SMB NAS / 本地文件 / 浏览器嗅探…
    // 定时关闭
    var sleepOption: SleepOption = .off
    /// 定时关闭剩余秒（分钟模式），供按钮倒计时标签
    var sleepRemaining: Int?
    // Sheets
    var showQuickSheet = false
    var showDebugSheet = false
    // 截屏快门闪烁
    var screenshotFlash = false

    @ObservationIgnored weak var player: PlayerViewModel?
    @ObservationIgnored weak var captions: CaptionEngine?
    @ObservationIgnored private var sleepTask: Task<Void, Never>?

    func bind(player: PlayerViewModel, captions: CaptionEngine) {
        self.player = player
        self.captions = captions
    }

    func rotate90() {
        rotation = (rotation + 90) % 360
    }

    func setMedia(title: String, source: String) {
        self.title = title
        self.sourceLabel = source
    }

    /// 定时关闭：分钟模式到点暂停；播完模式由播放进度观察触发
    /// （ContentView 监听 currentTime 调 checkSleepAtFinish）。
    /// 返回给 HUD 的提示文案。
    @discardableResult
    func setSleep(_ option: SleepOption) -> String {
        sleepOption = option
        sleepTask?.cancel()
        sleepRemaining = nil
        switch option {
        case .off:
            return "已取消定时关闭"
        case .atFinish:
            return "定时关闭：播完本集后暂停"
        case .minutes(let minutes):
            sleepRemaining = minutes * 60
            sleepTask = Task { [weak self] in
                while let self, let remain = self.sleepRemaining, remain > 0 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    self.sleepRemaining = remain - 1
                }
                guard !Task.isCancelled, let self else { return }
                if self.player?.isPlaying == true { self.player?.togglePlay() }
                self.sleepOption = .off
                self.sleepRemaining = nil
            }
            return "定时关闭：\(minutes) 分钟后暂停"
        }
    }

    var sleepCountdownLabel: String? {
        switch sleepOption {
        case .off: return nil
        case .atFinish: return "播完"
        case .minutes:
            guard let remain = sleepRemaining else { return nil }
            return String(format: "%d:%02d", remain / 60, remain % 60)
        }
    }

    /// 播完模式：进度抵达结尾时暂停并解除（重播不被误杀，解除后不再触发）
    func checkSleepAtFinish(currentTime: Double, duration: Double) {
        guard sleepOption == .atFinish, duration > 0,
              currentTime >= duration - 0.6 else { return }
        sleepOption = .off
        if player?.isPlaying == true { player?.togglePlay() }
    }
}

// MARK: - 玻璃图标按钮（Monochrome Glass）

struct GlassIconButton: View {
    let systemName: String
    var active = false
    var badge: String?
    var label: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemName)
                    .font(.system(size: 16, weight: .medium))
                if let badge {
                    Text(badge)
                        .font(.caption2.bold().monospacedDigit())
                }
            }
            .foregroundStyle(active ? SublyTheme.accent : .white)
            .frame(minWidth: 40, minHeight: 40)
            .padding(.horizontal, badge == nil ? 0 : 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(
                Color.white.opacity(active ? 0.35 : 0.12), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - ThreeLayerSeekBar
//
// 三层进度（提示词 §3.3）：底层轨道+缓冲（半透明白）、AI 预识别提前量
// （翠绿微光）、当前播放（纯白）。整条可点击/拖拽跳转，拖动时放大并
// 回报预览时刻，松手才真正 seek。

struct ThreeLayerSeekBar: View {
    var duration: Double
    var currentTime: Double
    var bufferedUntil: Double
    var coveredUntil: Double
    var onScrubPreview: (Double) -> Void
    var onSeek: (Double) -> Void

    @State private var dragFraction: Double?

    private func fraction(_ seconds: Double) -> Double {
        guard duration > 0 else { return 0 }
        return min(max(seconds / duration, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let played = dragFraction ?? fraction(currentTime)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22))
                Capsule().fill(Color.white.opacity(0.45))
                    .frame(width: width * fraction(bufferedUntil))
                Capsule().fill(Color(red: 0.20, green: 0.83, blue: 0.60)
                    .opacity(0.55))
                    .frame(width: width * fraction(coveredUntil))
                    .shadow(color: SublyTheme.ready.opacity(0.7), radius: 3)
                Capsule().fill(Color.white)
                    .frame(width: width * played)
                Circle().fill(Color.white)
                    .frame(width: dragFraction == nil ? 11 : 15,
                           height: dragFraction == nil ? 11 : 15)
                    .shadow(radius: 2)
                    .offset(x: width * played - (dragFraction == nil ? 5.5 : 7.5))
            }
            .frame(height: dragFraction == nil ? 4 : 7)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        let f = min(max(value.location.x / max(width, 1), 0), 1)
                        dragFraction = f
                        onScrubPreview(f * duration)
                    }
                    .onEnded { value in
                        guard duration > 0 else { dragFraction = nil; return }
                        let f = min(max(value.location.x / max(width, 1), 0), 1)
                        dragFraction = nil
                        onSeek(f * duration)
                    }
            )
            .animation(.easeInOut(duration: 0.15), value: dragFraction == nil)
        }
        .frame(height: 28)
    }
}

// MARK: - SubtitleOverlayView
//
// 双语字幕叠加层：位于视频变换层之外，旋转/镜像不影响，始终正向。
// 多句之间细分割线；draft 小字预览在正式句下方。

struct SubtitleOverlayView: View {
    var lines: [CaptionLine]
    var draft: String
    var draftTranslation: String
    var displayMode: CaptionDisplayMode
    var fontSize: Double
    var opacity: Double

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                if index > 0 {
                    Rectangle().fill(Color.white.opacity(0.25))
                        .frame(width: 48, height: 0.5)
                }
                VStack(spacing: 1) {
                    if displayMode != .chineseOnly || line.translated == nil {
                        Text(line.original)
                            .font(.system(size: max(fontSize - 4, 11)))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(2).minimumScaleFactor(0.7)
                    }
                    if displayMode != .originalOnly, let translated = line.translated {
                        Text(translated)
                            .font(.system(size: fontSize, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2).minimumScaleFactor(0.7)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Color.black.opacity(opacity))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .transition(.opacity)
            }
            if !draft.isEmpty {
                VStack(spacing: 1) {
                    if displayMode != .chineseOnly || draftTranslation.isEmpty {
                        Text(draft)
                            .font(.system(size: max(fontSize - 6, 10)))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(2).minimumScaleFactor(0.7)
                    }
                    if displayMode != .originalOnly, !draftTranslation.isEmpty {
                        Text(draftTranslation)
                            .font(.system(size: max(fontSize - 4, 11),
                                          weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(2).minimumScaleFactor(0.7)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Color.black.opacity(opacity * 0.7))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

// MARK: - PlayerDebugLogView（识别调试日志 Sheet）

struct PlayerDebugLogView: View {
    @ObservedObject var captions: CaptionEngine
    @ObservedObject var reference: ReferenceSubtitles
    var currentTime: Double
    var onClose: () -> Void

    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button {
                        if reference.isLoaded {
                            reference.clear()
                        } else {
                            Task { await reference.loadArtplayerSample() }
                        }
                    } label: {
                        Label(reference.isLoaded ? "关闭 SRT 参考" : "加载 SRT 参考",
                              systemImage: "doc.text")
                    }
                    Spacer()
                    Button(copied ? "已复制" : "一键复制日志") {
                        UIPasteboard.general.string = captions.debugLogText
                        copied = true
                    }
                }
                .font(.footnote)
                .padding(.horizontal, 16).padding(.vertical, 10)

                if reference.isLoaded {
                    Text(reference.status)
                        .font(.caption2).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.bottom, 6)
                }
                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(captions.debugLog) { entry in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.text)
                                        .font(.caption2.monospaced())
                                        .textSelection(.enabled)
                                    if reference.isLoaded,
                                       let ref = reference.currentTranslated(
                                           at: entry.videoTime) {
                                        Text("[SRT] \(ref)")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(entry.id)
                            }
                            if captions.debugLog.isEmpty {
                                Text("暂无日志，播放后识别结果会记录在这里")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .padding(16)
                    }
                    .onAppear {
                        if let last = captions.debugLog.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
            .background(SublyTheme.canvas)
            .navigationTitle("实时识别调试日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { onClose() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - GlobalPiPOverlay（全局跨页悬浮小窗）
//
// 顶层叠加不挤压下层页面；自由拖拽（钳制在屏内），含片名角标、
// 播放/暂停、静音、双语字幕条、横屏全屏还原与关闭。

struct GlobalPiPOverlay: View {
    @ObservedObject var vm: PlayerViewModel
    @ObservedObject var captions: CaptionEngine
    var title: String
    var gravity: AVLayerVideoGravity
    var captionsOn: Bool
    var onExpand: () -> Void
    var onClose: () -> Void

    @State private var offset = CGSize.zero
    @State private var dragStart = CGSize.zero
    @State private var muted = false

    var body: some View {
        ZStack(alignment: .bottom) {
            PlayerLayerView(player: vm.player, gravity: gravity) { layer in
                vm.registerPlayerLayer(layer)
            }
            if captionsOn, let line = captions.lines.last {
                VStack(spacing: 0) {
                    if let translated = line.translated {
                        Text(translated)
                            .font(.caption2.bold()).foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    Text(line.original)
                        .font(.caption2).foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.black.opacity(0.55))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.bottom, 30).padding(.horizontal, 6)
            }
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("PiP · \(title.isEmpty ? "Subly" : title)")
                        .font(.caption2.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Button {
                        muted.toggle()
                        vm.player.isMuted = muted
                    } label: {
                        Image(systemName: muted
                              ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .accessibilityLabel("静音切换")
                }
                .foregroundStyle(.white).font(.footnote.bold())
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(LinearGradient(colors: [.black.opacity(0.6), .clear],
                                           startPoint: .top, endPoint: .bottom))
                Spacer()
            }
            HStack(spacing: 16) {
                Button { vm.togglePlay() } label: {
                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                }
                .accessibilityLabel(vm.isPlaying ? "暂停" : "播放")
                Spacer()
                Button(action: onExpand) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityLabel("横屏全屏还原")
                Button(action: onClose) { Image(systemName: "xmark") }
                    .accessibilityLabel("关闭小窗")
            }
            .foregroundStyle(.white).font(.footnote.bold())
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.6)],
                                       startPoint: .top, endPoint: .bottom))
        }
        .frame(width: 220, height: 124)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        .shadow(radius: 10)
        .offset(offset)
        .gesture(
            DragGesture(minimumDistance: 8)
                .onChanged { v in
                    offset = CGSize(
                        width: min(max(dragStart.width + v.translation.width, -260), 12),
                        height: min(max(dragStart.height + v.translation.height, -560), 12))
                }
                .onEnded { _ in dragStart = offset }
        )
    }
}

// MARK: - FullScreenPlayerView（全屏沉浸容器）
//
// 纯黑舞台 + 错误横幅；方向锁定由呈现方在 fullScreenCover 切换时处理
// （呈现动画前锁横屏），这里只兜底 onAppear 横屏、退出恢复竖屏。

struct FullScreenPlayerView<Content: View>: View {
    var errorMessage: String?
    @ViewBuilder var content: Content

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color.red.opacity(0.75),
                                in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 20).padding(.bottom, 110)
                    .zIndex(20)
            }
        }
        .onAppear { OrientationController.set(.landscape) }
        .onDisappear { OrientationController.set(.portrait) }
    }
}

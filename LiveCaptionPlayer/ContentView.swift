import SwiftUI
import Translation
import UIKit
import UniformTypeIdentifiers
import AVFoundation

enum CaptionPosition: String, CaseIterable, Identifiable {
    case bottom = "底部", top = "顶部"
    var id: String { rawValue }
}

enum TranslationEngine: String, CaseIterable, Identifiable {
    case deeplFirst = "DeepL 优先（Google/苹果兜底）"
    case googleFirst = "Google 优先（苹果兜底）"
    case appleOnly = "仅苹果（离线）"
    var id: String { rawValue }
}

struct ContentView: View {
    @StateObject private var vm = PlayerViewModel()
    @StateObject private var captions = CaptionEngine()
    @StateObject private var reference = ReferenceSubtitles()
    @StateObject private var browser = BrowserViewModel()
    @StateObject private var updateChecker = UpdateChecker()
    @State private var copiedUpdateLink = false
    @State private var deeplKeyInput = ""
    @State private var deeplKeySaved = DeepLKeychain.load() != nil
    @State private var deeplTestResult: String?
    @State private var deeplTesting = false
    @State private var showFileImporter = false
    @State private var localFiles: [LocalFile] = []
    @State private var shareItem: ShareItem?
    @State private var selectedTab = 0
    @State private var urlText = ""
    @State private var history: [String] = UserDefaults.standard.stringArray(forKey: "urlHistory") ?? []
    @AppStorage("model") private var modelRaw = WhisperModel.small.rawValue
    @AppStorage("language") private var languageRaw = CaptionLanguage.japanese.rawValue
    @AppStorage("displayMode") private var displayModeRaw = CaptionDisplayMode.bilingual.rawValue
    @AppStorage("captionsOn") private var captionsOn = true
    @AppStorage("fontSizeV2") private var fontSize = 18.0
    @AppStorage("captionOpacityV2") private var captionOpacity = 0.45
    @AppStorage("captionPosition") private var positionRaw = CaptionPosition.bottom.rawValue
    @AppStorage("captionDelay") private var captionDelay = 0.0
    @AppStorage("downloadEndpoint") private var endpointRaw = DownloadEndpoint.mirror.rawValue
    @AppStorage("keepCount") private var keepCount = 1
    @AppStorage("debugMode") private var debugMode = false
    @AppStorage("hallucinationFilter") private var hallucinationFilter = true
    @AppStorage("prefetchOn") private var prefetchOn = true
    @AppStorage("prefetchAhead") private var prefetchAhead = 30.0
    /// 字幕缓存默认开：预识别结果按视频持久保存，重播/seek 直接上屏
    @AppStorage("captionCacheOn") private var captionCacheOn = true
    @State private var captionCacheNotice: String?
    @AppStorage("windowSeconds") private var windowSeconds = 4.0
    @AppStorage("windowManual") private var windowManual = false
    @AppStorage("contextOn") private var contextOn = true
    @AppStorage("translationEngine") private var translationEngineRaw =
        TranslationEngine.googleFirst.rawValue
    @State private var refOriginalURL = ReferenceSubtitles.artplayerOriginalURL
    @State private var refTranslatedURL = ReferenceSubtitles.artplayerTranslatedURL
    @State private var copiedLog = false
    @State private var showFullscreen = false
    @State private var fullscreenLandscape = true
    @State private var scrubbing = false
    @State private var scrubValue = 0.0
    @State private var controlsVisible = true
    @State private var locked = false
    @State private var hudText: String?
    @State private var hudIcon: String?
    @State private var hudTask: Task<Void, Never>?
    @State private var seekAccumulated = 0.0
    @State private var seekResetTask: Task<Void, Never>?
    @State private var longPressing = false
    @AppStorage("longPressRate") private var longPressRate = 2.0
    @AppStorage("captionOffsetY") private var captionOffsetY = 0.0
    @State private var captionDragStart: Double?
    @State private var debugExpanded = false
    @State private var modelToDelete: WhisperModel?
    @State private var modelNotice: String?
    @State private var showMiniPlayer = false
    @State private var videoRotation = 0 // 0/90/180/270，仅旋转视频层
    @State private var videoMirrored = false
    @State private var miniOffset = CGSize.zero
    @State private var miniDragStart = CGSize.zero

    private var displayMode: CaptionDisplayMode {
        CaptionDisplayMode(rawValue: displayModeRaw) ?? .bilingual
    }
    private var position: CaptionPosition {
        CaptionPosition(rawValue: positionRaw) ?? .bottom
    }

    /// 设置聚合签名：任一设置变化统一 applySettings，避免多个 onChange 拖慢类型检查
    private var settingsSignature: String {
        [String(captionsOn), String(hallucinationFilter), languageRaw,
         String(captionDelay), String(keepCount), String(prefetchOn),
         String(prefetchAhead), String(captionCacheOn),
         String(windowSeconds), String(windowManual), String(contextOn),
         translationEngineRaw, displayModeRaw]
            .joined(separator: "|")
    }

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "v\(short) (\(build))"
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
        TabView(selection: $selectedTab) {
            playerTab
                .tabItem { Label("播放器", systemImage: "play.rectangle.fill") }
                .tag(0)
            BrowserTabView(vm: browser)
                .tabItem { Label("浏览器", systemImage: "safari.fill") }
                .tag(1)
            EmbyTabView { url, headers in
                // 统一全屏直开：不跳 Tab，退出停留在 Emby 页
                urlText = url
                play(url, headers: headers)
                showFullscreen = true
            }
                .tabItem { Label("Emby", systemImage: "server.rack") }
                .tag(2)
            filesTab
                .tabItem { Label("文件", systemImage: "folder.fill") }
                .tag(3)
            settingsTab
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(4)
        }
        .tint(SublyTheme.accent)
        .background(SublyTheme.canvas)
        .onChange(of: settingsSignature) { _, _ in applySettings() }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
        .onChange(of: updateChecker.shareFileURL) { _, url in
            if let url {
                shareItem = ShareItem(url: url)
                updateChecker.shareFileURL = nil
            }
        }
        .onChange(of: selectedTab) { _, tab in
            // 切到播放器时挂起浏览器媒体活动，避免后台占用拖慢识别
            browser.webView.setAllMediaPlaybackSuspended(tab == 0)
        }
        if showMiniPlayer && selectedTab != 0 {
            miniPlayer
                .padding(.trailing, 12).padding(.bottom, 64)
                .offset(miniOffset)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
        }
        .animation(.easeInOut(duration: 0.25), value: showMiniPlayer)
        .fullScreenCover(isPresented: $showFullscreen) { fullscreenView }
    }

    /// 悬浮小窗播放器：浏览器嗅探视频直接小窗播放，可拖动，
    /// 点展开进播放器页/全屏（全套手势），关闭停止播放
    private var miniPlayer: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                PlayerLayerView(player: vm.player) { layer in
                    vm.registerPlayerLayer(layer)
                }
                if captionsOn, let line = captions.lines.last,
                   let translated = line.translated {
                    Text(translated)
                        .font(.caption2.bold()).foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(.bottom, 26).padding(.horizontal, 6)
                }
                HStack(spacing: 16) {
                    Button { vm.togglePlay() } label: {
                        Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                    }
                    Spacer()
                    Button {
                        showMiniPlayer = false
                        showFullscreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    Button {
                        showMiniPlayer = false
                        if vm.isPlaying { vm.togglePlay() }
                    } label: { Image(systemName: "xmark") }
                }
                .foregroundStyle(.white).font(.footnote.bold())
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.6)],
                                           startPoint: .top, endPoint: .bottom))
            }
            .frame(width: 220, height: 124)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(radius: 10)
            .onTapGesture {
                showMiniPlayer = false
                showFullscreen = true
            }
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { v in
                        miniOffset = CGSize(
                            width: miniDragStart.width + v.translation.width,
                            height: miniDragStart.height + v.translation.height)
                    }
                    .onEnded { _ in miniDragStart = miniOffset }
            )
        }
    }

    private var playerTab: some View {
        NavigationStack {
            GeometryReader { geo in
            VStack(spacing: 0) {
                // 视频全宽、按真实宽高比自适应高度（16:9 占满宽度无黑边），
                // 竖屏视频最高占屏高 58%，下方留滚动区
                videoArea(fullscreen: false)
                    .frame(width: geo.size.width,
                           height: min(geo.size.width / max(vm.videoAspect, 0.3),
                                       geo.size.height * 0.58))
                    .background(Color.black)
                    .clipped()

                ScrollView {
                VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "link").foregroundStyle(.secondary)
                    TextField("粘贴视频直链（mp4 / m3u8）", text: $urlText)
                        .autocapitalization(.none).autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit { play(urlText) }
                    Button {
                        if let s = UIPasteboard.general.string { urlText = s }
                    } label: { Image(systemName: "doc.on.clipboard") }
                    Button("播放") { play(urlText) }
                        .buttonStyle(.borderedProminent)
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.secondary.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 12).padding(.top, 12)

                if let error = vm.errorMessage {
                    Text(error).foregroundStyle(.red).font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.top, 4)
                }

                if let update = updateChecker.availableUpdate {
                    updateBanner(version: update.version, url: update.url)
                        .padding(.horizontal, 12).padding(.top, 8)
                }

                modelCard
                    .padding(.horizontal, 12).padding(.top, 8)

                if debugMode { debugPanel }

                historyList
                }
                .padding(.bottom, 12)
                }
            }
            }
            .navigationTitle("Subly")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { captionQuickMenu }
            }
            .translationTask(
                source: Locale.Language(identifier: "ja"),
                target: Locale.Language(identifier: "zh-Hans")
            ) { session in
                try? await session.prepareTranslation()
                // 已处理完翻译的句子（id -> 当时原文，原文被合并改写后可重试）。
                // 规则（花花 2026-12-21）：Google 译文回来才上屏译文，原文可先显示；
                // Google 失败/超时/限流才用苹果兜底一次，不再二次替换，画面不跳。
                var resolved: [UUID: String] = [:]
                // draft 苹果兜底已尝试的原文（失败不反复重试，draft 变了再试）
                var draftAppleAttempted: String?
                while !Task.isCancelled {
                    let deeplFirst = translationEngineRaw
                        == TranslationEngine.deeplFirst.rawValue
                    let googleFirst = deeplFirst || translationEngineRaw
                        == TranslationEngine.googleFirst.rawValue
                    var seen = Set<UUID>()
                    var pending: [(id: UUID, original: String,
                                   context: String?)] = []
                    func consider(id: UUID, original: String,
                                  translated: String?,
                                  context: String? = nil) {
                        guard seen.insert(id).inserted else { return }
                        if translated == nil && resolved[id] != original {
                            pending.append((id, original, context))
                        }
                    }
                    for line in captions.lines {
                        consider(id: line.id, original: line.original,
                                 translated: line.translated,
                                 context: captions.translationContext(
                                    for: line.id, original: line.original))
                    }
                    for entry in captions.debugLog where entry.source != "系统" {
                        consider(id: entry.id, original: entry.original,
                                 translated: entry.translated,
                                 context: captions.translationContext(
                                    for: entry.id, original: entry.original))
                    }
                    // 翻译预取：按播放顺序只译未来 45 秒内的预识别句，
                    // 提前量自适应放大到 120s 时不白烧 DeepL 额度；
                    // 译文回填时间线+字幕缓存，播放到时直接上屏
                    for entry in captions.timeline
                        .sorted(by: { $0.start < $1.start })
                    where entry.start <= vm.currentTime + 45 {
                        consider(id: entry.id, original: entry.original,
                                 translated: entry.translated,
                                 context: captions.translationContext(
                                    for: entry.id, original: entry.original))
                    }
                    for line in pending {
                        resolved[line.id] = line.original
                        var fallbackReason: String?
                        if deeplFirst {
                            let result = await DeepLTranslator.shared
                                .translate(line.original,
                                           context: line.context)
                            if let text = result.text {
                                captions.applyTranslation(
                                    id: line.id, translated: text, source: "DeepL")
                                continue
                            }
                            fallbackReason = result.failure
                        }
                        if googleFirst {
                            let result = await GoogleTranslator.shared
                                .translate(line.original)
                            if let text = result.text {
                                captions.applyTranslation(
                                    id: line.id, translated: text, source: "Google")
                                continue
                            }
                            fallbackReason = result.failure
                        }
                        // Google 失败/超时/限流冷却（或仅苹果模式）：苹果兜底一次，
                        // 日志译文来源注明兜底原因
                        if let response = try? await session.translate(line.original) {
                            let src = fallbackReason.map { "苹果（\($0)兜底）" } ?? "苹果"
                            captions.applyTranslation(id: line.id,
                                                      translated: response.targetText,
                                                      source: src)
                        }
                    }
                    // draft 增量翻译苹果兜底：仅苹果模式，或 Google
                    // 失败/冷却时引擎把 draft 交到这里（节流在引擎侧）
                    if let draft = captions.draftAppleFallbackSource(),
                       draft != draftAppleAttempted {
                        draftAppleAttempted = draft
                        if let response = try? await session.translate(draft) {
                            captions.applyDraftTranslation(
                                response.targetText, for: draft)
                        }
                    }
                    if resolved.count > 1000 { resolved.removeAll() }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            .onAppear {
                vm.captions = captions
                captions.videoTimeProvider = { [weak vm] in vm?.currentTime ?? 0 }
                browser.onPlayVideo = { url, headers in
                    showMiniPlayer = false
                    urlText = url
                    play(url, headers: headers)
                    showFullscreen = true
                }
                browser.onFloatVideo = { url, headers in
                    urlText = url
                    play(url, headers: headers)
                    showMiniPlayer = true
                }
                browser.onFullscreenVideo = { url, headers in
                    showMiniPlayer = false
                    urlText = url
                    play(url, headers: headers)
                    showFullscreen = true
                }
                applySettings()
                retryModel()
                updateChecker.check()  // 启动自动检查更新，失败静默
            }
        }
    }

    // MARK: - 视频区与字幕叠加

    @ViewBuilder
    private func videoArea(fullscreen: Bool) -> some View {
        ZStack(alignment: position == .bottom ? .bottom : .top) {
            GeometryReader { geo in
                PlayerLayerView(player: vm.player) { layer in
                    vm.registerPlayerLayer(layer)
                }
                .frame(width: videoRotation % 180 == 0 ? geo.size.width : geo.size.height,
                       height: videoRotation % 180 == 0 ? geo.size.height : geo.size.width)
                .rotationEffect(.degrees(Double(videoRotation)))
                .scaleEffect(x: videoMirrored ? -1 : 1, y: 1)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
            PlayerGestureOverlay(
                onSingleTap: {
                    if locked {
                        showHUD(icon: "lock.fill", text: "已锁定")
                    } else {
                        controlsVisible.toggle()
                        scheduleControlsHide()
                    }
                },
                onDoubleTapSeek: { delta in
                    seekAccumulated += delta
                    vm.seek(by: delta)
                    showHUD(icon: delta > 0 ? "goforward.10" : "gobackward.10",
                            text: "\(seekAccumulated > 0 ? "+" : "")\(Int(seekAccumulated)) 秒")
                    seekResetTask?.cancel()
                    seekResetTask = Task {
                        try? await Task.sleep(nanoseconds: 900_000_000)
                        seekAccumulated = 0
                    }
                    pokeControls()
                },
                onLongPressBegan: {
                    longPressing = true
                    vm.setTemporaryRate(Float(longPressRate))
                    showHUD(icon: "forward.fill",
                            text: "\(String(format: "%.2g", longPressRate))x 倍速中")
                },
                onLongPressEnded: {
                    longPressing = false
                    vm.setTemporaryRate(nil)
                    hudText = nil
                },
                onPanSeekPreview: { delta in
                    let target = min(max(vm.currentTime + delta, 0),
                                     vm.duration > 0 ? vm.duration : vm.currentTime + delta)
                    showHUD(icon: delta >= 0 ? "goforward" : "gobackward",
                            text: "\(format(target)) / \(format(vm.duration))（\(delta >= 0 ? "+" : "")\(Int(delta))s）",
                            sticky: true)
                },
                onPanSeekEnded: { delta in
                    vm.seek(by: delta)
                    hudText = nil
                    pokeControls()
                },
                onPanVertical: { isBrightness, value in
                    showHUD(icon: isBrightness ? "sun.max.fill" : "speaker.wave.2.fill",
                            text: "\(isBrightness ? "亮度" : "音量") \(Int(value * 100))%")
                },
                isLocked: locked
            )
            if captionsOn, !captions.lines.isEmpty || !captions.streamDraft.isEmpty {
                VStack(spacing: 2) {
                    ForEach(captions.lines) { line in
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
                        .background(Color.black.opacity(captionOpacity))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .transition(.opacity)
                    }
                    // Haas 流式 draft 小字预览：日语暂定文本 + 增量译文
                    // （Google/苹果节流翻译，定稿后正式字幕替换）
                    if !captions.streamDraft.isEmpty {
                        VStack(spacing: 1) {
                            if displayMode != .chineseOnly
                                || captions.streamDraftTranslation.isEmpty {
                                Text(captions.streamDraft)
                                    .font(.system(size: max(fontSize - 6, 10)))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .lineLimit(2).minimumScaleFactor(0.7)
                            }
                            if displayMode != .originalOnly,
                               !captions.streamDraftTranslation.isEmpty {
                                Text(captions.streamDraftTranslation)
                                    .font(.system(size: max(fontSize - 4, 11),
                                                  weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .lineLimit(2).minimumScaleFactor(0.7)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Color.black.opacity(captionOpacity * 0.7))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                // 换句淡入淡出平滑过渡（配合最短显示 2 秒，不闪换）
                .animation(.easeInOut(duration: 0.35),
                           value: captions.lines.map(\.id))
                .padding(position == .bottom ? .bottom : .top,
                         position == .bottom
                             ? ((controlsVisible || !vm.isPlaying) ? 52 : 10)
                             : 10)
                .padding(.horizontal, 20)
                .animation(.easeInOut(duration: 0.2), value: controlsVisible)
                .offset(y: captionOffsetY)
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            if captionDragStart == nil { captionDragStart = captionOffsetY }
                            captionOffsetY = min(max((captionDragStart ?? 0) + value.translation.height, -220), 60)
                        }
                        .onEnded { _ in captionDragStart = nil }
                )
            }
            // HUD 提示（倍速/快进/亮度/音量/seek 预览）
            if let hudText {
                VStack(spacing: 4) {
                    if let hudIcon { Image(systemName: hudIcon).font(.title2) }
                    Text(hudText).font(.subheadline.bold().monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color.black.opacity(0.55))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .allowsHitTesting(false)
            }
            // 右上角快捷按钮：锁定/字幕/画中画/截图
            VStack {
                HStack(spacing: 14) {
                    Spacer()
                    if controlsVisible || locked {
                        Button {
                            locked.toggle()
                            showHUD(icon: locked ? "lock.fill" : "lock.open.fill",
                                    text: locked ? "已锁定" : "已解锁")
                            pokeControls()
                        } label: {
                            Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                        }
                    }
                    if controlsVisible, !locked {
                        captionQuickMenu
                        Button {
                            videoRotation = (videoRotation + 90) % 360
                            showHUD(icon: "rotate.right", text: "画面旋转 \(videoRotation)°")
                            pokeControls()
                        } label: { Image(systemName: "rotate.right") }
                        .accessibilityLabel("画面旋转 90°")
                        Button {
                            videoMirrored.toggle()
                            showHUD(icon: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                                    text: videoMirrored ? "镜像开" : "镜像关")
                            pokeControls()
                        } label: {
                            Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        }
                        .accessibilityLabel("水平镜像")
                        Button { vm.togglePictureInPicture() } label: {
                            Image(systemName: "pip.enter")
                        }
                        Button {
                            vm.captureScreenshot { message in
                                showHUD(icon: "camera.fill", text: message)
                            }
                        } label: {
                            Image(systemName: "camera.fill")
                        }
                    }
                }
                .foregroundStyle(.white)
                .shadow(radius: 3)
                .padding(.horizontal, 14).padding(.top, fullscreen ? 44 : 10)
                Spacer()
            }
            // 播放控制叠加层：单击显隐、播放中 4 秒自动隐藏，
            // 不再占视频下方整行把画面挤小
            if (controlsVisible || !vm.isPlaying), !locked {
                VStack(spacing: 0) {
                    Spacer()
                    if !vm.isPlaying {
                        Button { vm.togglePlay(); pokeControls() } label: {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 56))
                                .foregroundStyle(.white.opacity(0.9))
                                .shadow(radius: 6)
                        }
                        Spacer()
                    }
                    controlBar
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.top, 18).padding(.bottom, fullscreen ? 18 : 8)
                        .background(
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.55)],
                                startPoint: .top, endPoint: .bottom))
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controlsVisible)
    }

    private func showHUD(icon: String, text: String, sticky: Bool = false) {
        hudIcon = icon
        hudText = text
        hudTask?.cancel()
        guard !sticky, !longPressing else { return }
        hudTask = Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            if !longPressing { hudText = nil }
        }
    }

    private func pokeControls() {
        controlsVisible = true
        scheduleControlsHide()
    }

    private func scheduleControlsHide() {
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if vm.isPlaying, !locked { controlsVisible = false }
        }
    }

    private var fullscreenView: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            videoArea(fullscreen: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    captionQuickMenu.foregroundStyle(.white)
                    Button {
                        // 按实际方向切换，状态脱节时也不会点一次没反应
                        fullscreenLandscape = !OrientationController.isLandscapeNow
                        OrientationController.set(fullscreenLandscape ? .landscape : .portrait)
                        showHUD(icon: "rectangle.portrait.rotate",
                                text: fullscreenLandscape ? "横屏" : "竖屏")
                        pokeControls()
                    } label: {
                        Image(systemName: "rectangle.portrait.rotate").font(.title3)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }.foregroundStyle(.white)
                    .accessibilityLabel("切换横竖屏")
                    Button { showFullscreen = false } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2)
                    }.foregroundStyle(.white)
                }
                .padding(.horizontal, 16).padding(.top, 8)
                Spacer()
            }
            .zIndex(10)
        }
        .onAppear {
            fullscreenLandscape = true
            OrientationController.set(.landscape)
        }
        .onDisappear { OrientationController.set(.portrait) }
    }

    // MARK: - 控制条

    private var controlBar: some View {
        HStack(spacing: 10) {
            Button { vm.seek(by: -10); pokeControls() } label: {
                Image(systemName: "gobackward.10")
            }
            Button { vm.togglePlay(); pokeControls() } label: {
                Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill").font(.title3)
            }
            Button { vm.seek(by: 10); pokeControls() } label: {
                Image(systemName: "goforward.10")
            }
            Text(format(scrubbing ? scrubValue : vm.currentTime)).font(.caption.monospacedDigit())
            Slider(value: Binding(
                get: { scrubbing ? scrubValue : vm.currentTime },
                set: { scrubValue = $0 }
            ), in: 0...max(vm.duration, 1)) { editing in
                scrubbing = editing
                if editing {
                    showHUD(icon: "arrow.left.and.right",
                            text: "\(format(scrubValue)) / \(format(vm.duration))",
                            sticky: true)
                } else {
                    vm.seek(to: scrubValue)
                    hudText = nil
                    pokeControls()
                }
            }
            .onChange(of: scrubValue) { _, value in
                if scrubbing {
                    showHUD(icon: "arrow.left.and.right",
                            text: "\(format(value)) / \(format(vm.duration))",
                            sticky: true)
                }
            }
            Text(format(vm.duration)).font(.caption.monospacedDigit())
            Menu("\(vm.rate, specifier: "%.2g")x") {
                ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                    Button("\(r, specifier: "%.2g")x") { vm.setRate(r) }
                }
            }.font(.caption)
            Button { showFullscreen = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
        }
    }

    // MARK: - 字幕快速菜单（播放时切换）

    private var captionQuickMenu: some View {
        Menu {
            Toggle("字幕开关", isOn: $captionsOn)
            Picker("显示模式", selection: $displayModeRaw) {
                ForEach(CaptionDisplayMode.allCases) { Text($0.rawValue).tag($0.rawValue) }
            }
            Picker("字幕位置", selection: $positionRaw) {
                ForEach(CaptionPosition.allCases) { Text($0.rawValue).tag($0.rawValue) }
            }
            Picker("识别语言", selection: $languageRaw) {
                ForEach(CaptionLanguage.allCases) { Text($0.rawValue).tag($0.rawValue) }
            }
            Button { selectedTab = 4 } label: { Label("更多字幕设置", systemImage: "gearshape") }
        } label: {
            Image(systemName: captionsOn ? "captions.bubble.fill" : "captions.bubble")
        }
    }

    // MARK: - 模型状态卡片

    private var modelCard: some View {
        Group {
            switch captions.modelState {
            case .ready:
                EmptyView()
            case .idle:
                HStack {
                    Label("模型未下载", systemImage: "arrow.down.circle").font(.footnote)
                    Spacer()
                    Button("下载") { retryModel(force: true) }.font(.footnote)
                }
            case .downloading(_, let fraction, let done, let total):
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: fraction)
                    Text(total > 0
                         ? "下载模型 \(Int(fraction * 100))%（约 \(mb(done))/\(mb(total)) MB）"
                         : "下载模型 \(Int(fraction * 100))%…")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            case .loading(let m, _):
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载 \(m.shortName)…")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            case .failed(let message, let detail):
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(message).font(.footnote).foregroundStyle(.red).lineLimit(2)
                        Spacer()
                        Button("重试") { retryModel(force: true) }
                            .buttonStyle(.borderedProminent).font(.footnote)
                    }
                    DisclosureGroup("错误详情") {
                        Text(detail).font(.caption2).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }.font(.footnote)
                }
            }
        }
        .padding(captions.isReady ? 0 : 10)
        .background(captions.isReady ? Color.clear : Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 调试面板

    private var debugPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("调试", systemImage: "ladybug").font(.footnote.bold())
                Spacer()
                Button(copiedLog ? "已复制" : "复制日志") {
                    UIPasteboard.general.string = captions.debugLogText
                    copiedLog = true
                }.font(.footnote)
                ShareLink(item: captions.debugLogText) {
                    Label("分享", systemImage: "square.and.arrow.up").font(.footnote)
                }
                Button("清空") { captions.clearDebugLog(); copiedLog = false }
                    .font(.footnote)
            }

            DisclosureGroup(isExpanded: $debugExpanded) {
            // 参考字幕对照（按当前播放时间）
            if reference.isLoaded {
                VStack(alignment: .leading, spacing: 2) {
                    Text("参考字幕 @\(format(vm.currentTime))")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text(reference.currentOriginal(at: vm.currentTime) ?? "（无）")
                        .font(.footnote)
                    Text(reference.currentTranslated(at: vm.currentTime) ?? "（无）")
                        .font(.footnote.bold())
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.blue.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 6) {
                TextField("原文 SRT 链接", text: $refOriginalURL)
                    .textFieldStyle(.roundedBorder).font(.caption2)
                    .autocapitalization(.none).autocorrectionDisabled()
                TextField("译文 SRT 链接", text: $refTranslatedURL)
                    .textFieldStyle(.roundedBorder).font(.caption2)
                    .autocapitalization(.none).autocorrectionDisabled()
            }
            HStack(spacing: 8) {
                Button(reference.isLoading ? "加载中…" : "加载参考字幕") {
                    Task { await reference.load(originalURL: refOriginalURL,
                                                translatedURL: refTranslatedURL) }
                }.font(.footnote).disabled(reference.isLoading)
                Button("artplayer 示例字幕") {
                    refOriginalURL = ReferenceSubtitles.artplayerOriginalURL
                    refTranslatedURL = ReferenceSubtitles.artplayerTranslatedURL
                    Task { await reference.loadArtplayerSample() }
                }.font(.footnote)
                Text(reference.status).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(captions.debugLog) { entry in
                            Text(entry.text)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(entry.id)
                        }
                        if captions.debugLog.isEmpty {
                            Text("暂无日志，播放后识别结果会记录在这里")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(height: 120)
                .onChange(of: captions.debugLog.count) { _, _ in
                    if let last = captions.debugLog.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            } label: {
                Text(debugExpanded ? "收起日志" : "展开日志（\(captions.debugLog.count) 条）")
                    .font(.footnote)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12).padding(.top, 8)
    }

    // MARK: - 历史记录

    @ViewBuilder
    private var historyList: some View {
        if history.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.title2).foregroundStyle(.secondary)
                Text("暂无播放记录，粘贴直链开始播放")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 36)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text("历史记录").font(.footnote.bold()).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 4)
                ForEach(history, id: \.self) { item in
                    HStack(spacing: 8) {
                        Button {
                            urlText = item; play(item)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "play.circle.fill").foregroundStyle(SublyTheme.accent)
                                Text(item).lineLimit(1).font(.footnote)
                                    .foregroundStyle(.primary)
                            }
                        }
                        Spacer()
                        Button {
                            history.removeAll { $0 == item }
                            UserDefaults.standard.set(history, forKey: "urlHistory")
                        } label: {
                            Image(systemName: "trash").font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Color.secondary.opacity(0.07),
                                in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 12).padding(.bottom, 6)
                }
            }
        }
    }


    /// 模型管理紧凑行：名称一行截断 + 小字（说明·大小·状态），右侧小按钮，进度贴行内
    @ViewBuilder
    private func modelRow(_ model: WhisperModel) -> some View {
        let size = captions.modelSizes[model] ?? 0
        let downloaded = size > 0
        let inUse = captions.activeModel == model
        var downloading: (fraction: Double, done: Int64, total: Int64)? {
            if case .downloading(let m, let f, let d, let t) = captions.modelState, m == model {
                return (f, d, t)
            }
            return nil
        }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        if inUse {
                            Circle().fill(.green).frame(width: 7, height: 7)
                        }
                        Text(model.shortName)
                            .font(.subheadline.weight(inUse ? .semibold : .regular))
                            .lineLimit(1).truncationMode(.tail)
                    }
                    Text(downloading != nil
                         ? "\(model.detail) · 下载中"
                         : inUse ? "\(model.detail) · \(mb(size)) MB · 使用中"
                         : downloaded ? "\(model.detail) · \(mb(size)) MB · 已下载"
                         : "\(model.detail) · 约\(Int(model.approxMB)) MB · 未下载")
                        .font(.caption2)
                        .foregroundStyle(inUse ? .green : .secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if downloading == nil {
                    if !downloaded {
                        Button("下载") {
                            let endpoint = DownloadEndpoint(rawValue: endpointRaw) ?? .mirror
                            Task { await captions.downloadModel(model, endpoint: endpoint) }
                        }
                        .buttonStyle(.bordered).controlSize(.small).font(.footnote)
                    } else if !inUse {
                        Button("切换") {
                            modelRaw = model.rawValue
                            retryModel(force: true)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.small).font(.footnote)
                    }
                    if downloaded && !inUse {
                        Button(role: .destructive) {
                            modelToDelete = model
                        } label: { Image(systemName: "trash").font(.footnote) }
                        .buttonStyle(.borderless)
                    }
                }
            }
            if let d = downloading {
                HStack(spacing: 8) {
                    ProgressView(value: d.fraction)
                    Text(d.total > 0
                         ? "\(Int(d.fraction * 100))% \(mb(d.done))/\(mb(d.total))MB"
                         : "\(Int(d.fraction * 100))%")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func updateBanner(version: String, url: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.orange)
                Text("Subly 有新版本 v\(version)").font(.subheadline)
                Spacer()
                updateDownloadButton
                Button(copiedUpdateLink ? "已复制" : "复制链接") {
                    UIPasteboard.general.string = url.absoluteString
                    copiedUpdateLink = true
                }
                .font(.subheadline)
            }
            updateDownloadProgress
        }
        .padding(10)
        .background(Color.orange.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10))
    }

    /// App 内下载 IPA 按钮（横幅与设置共用）：下载中显示百分比，失败可重试，
    /// 下完自动弹共享表单选 LC/SideStore 安装。
    @ViewBuilder
    private var updateDownloadButton: some View {
        switch updateChecker.downloadState {
        case .idle:
            Button("下载更新") { updateChecker.downloadUpdate() }
                .font(.subheadline).buttonStyle(.borderedProminent)
        case let .downloading(fraction):
            Text("下载中 \(Int(fraction * 100))%")
                .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        case .downloaded:
            Button("分享安装") { updateChecker.downloadUpdate() }
                .font(.subheadline).buttonStyle(.borderedProminent)
        case .failed:
            Button("重试下载") { updateChecker.downloadUpdate() }
                .font(.subheadline).buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private var updateDownloadProgress: some View {
        switch updateChecker.downloadState {
        case let .downloading(fraction):
            ProgressView(value: fraction)
        case .failed:
            Text("下载失败，请检查网络后重试").font(.footnote).foregroundStyle(.red)
        default:
            EmptyView()
        }
    }


    // MARK: - 文件管理

    struct LocalFile: Identifiable {
        let url: URL
        var id: String { url.path }
        var name: String { url.lastPathComponent }
        var size: Int64 {
            (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        }
        var isVideo: Bool {
            ["mp4", "mov", "m4v", "mkv", "avi", "webm", "ts"]
                .contains(url.pathExtension.lowercased())
        }
    }

    private var filesDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Videos", isDirectory: true)
    }
    private var updatesDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Updates", isDirectory: true)
    }

    private func refreshLocalFiles() {
        let fm = FileManager.default
        try? fm.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
        var all: [LocalFile] = []
        for dir in [filesDirectory, updatesDirectory] {
            let items = (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
            all += items.filter { !$0.hasDirectoryPath }.map(LocalFile.init)
        }
        localFiles = all.sorted { $0.name < $1.name }
    }

    private var sandboxRoots: [(name: String, url: URL)] {
        let fm = FileManager.default
        var roots: [(String, URL)] = []
        if let u = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            roots.append(("Documents", u))
        }
        if let u = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            roots.append(("Library/Application Support", u))
        }
        if let u = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            roots.append(("Library/Caches", u))
        }
        roots.append(("tmp", fm.temporaryDirectory))
        return roots
    }

    private var filesTab: some View {
        NavigationStack {
            List {
                Section("沙盒目录") {
                    ForEach(sandboxRoots, id: \.name) { root in
                        NavigationLink {
                            DirectoryView(title: root.name, directory: root.url,
                                          onPlay: { url in
                                              play(url.absoluteString)
                                              showFullscreen = true
                                          },
                                          onShare: { shareItem = ShareItem(url: $0) })
                        } label: {
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(SublyTheme.accent)
                                Text(root.name)
                                Spacer()
                                DirSizeText(url: root.url)
                            }
                        }
                    }
                }
                Section {
                    Button { showFileImporter = true } label: {
                        Label("导入本地视频", systemImage: "square.and.arrow.down")
                    }
                } footer: {
                    Text("导入的视频存 Documents/Videos；下载的 IPA 在 Documents/Updates。视频点击播放，任意文件可共享/删除，模型目录删除需二次确认。")
                }
            }
            .navigationTitle("文件")
            .fileImporter(isPresented: $showFileImporter,
                          allowedContentTypes: [.movie, .video, .mpeg4Movie,
                                                .quickTimeMovie, .item],
                          allowsMultipleSelection: true) { result in
                if case let .success(urls) = result {
                    for src in urls {
                        let scoped = src.startAccessingSecurityScopedResource()
                        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
                        let dest = filesDirectory.appendingPathComponent(src.lastPathComponent)
                        try? FileManager.default.removeItem(at: dest)
                        try? FileManager.default.copyItem(at: src, to: dest)
                    }
                    refreshLocalFiles()
                }
            }
        }
    }

    private func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - 设置

    private var settingsTab: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Hero 状态卡：App + 版本 + 就绪 + 当前模型（原型设置首页）
                    SectionCard {
                        SettingsCardRow {
                            HStack(spacing: 12) {
                                Image(systemName: "captions.bubble.fill")
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 44, height: 44)
                                    .background(LinearGradient(
                                        colors: [SublyTheme.accent,
                                                 SublyTheme.accent.opacity(0.75)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing),
                                        in: RoundedRectangle(cornerRadius: 14))
                                    .shadow(color: SublyTheme.accent.opacity(0.3),
                                            radius: 6, y: 2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Subly").font(.system(size: 15, weight: .bold))
                                    Text("实时字幕播放器 · \(appVersion)")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if captions.isReady {
                                    HStack(spacing: 5) {
                                        Circle().fill(SublyTheme.ready)
                                            .frame(width: 6, height: 6)
                                        Text("就绪")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(SublyTheme.ready)
                                    }
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(SublyTheme.ready.opacity(0.12),
                                                in: Capsule())
                                    .overlay(Capsule().strokeBorder(
                                        SublyTheme.ready.opacity(0.25),
                                        lineWidth: SublyTheme.hairlineWidth))
                                }
                            }
                        }
                        SettingsCardRow(isLast: true) {
                            HStack(spacing: 8) {
                                Image(systemName: "cpu")
                                    .font(.system(size: 13))
                                    .foregroundStyle(SublyTheme.accent)
                                Text("当前模型").foregroundStyle(.secondary)
                                Spacer()
                                Text((WhisperModel(rawValue: modelRaw) ?? .small).label)
                                    .fontWeight(.medium)
                                    .multilineTextAlignment(.trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.system(size: 12))
                        }
                    }
                    SectionCard(title: "字幕识别") {
                        SettingsCardRow {
                            Toggle("字幕开关", isOn: $captionsOn)
                        }
                        SettingsCardRow {
                            Picker("识别语言", selection: $languageRaw) {
                                ForEach(CaptionLanguage.allCases) { Text($0.rawValue).tag($0.rawValue) }
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow(isLast: true) {
                            Toggle("幻听过滤", isOn: $hallucinationFilter)
                        }
                    }
                    SectionCard(title: "预识别与缓存") {
                        SettingsCardRow {
                            Toggle("预识别", isOn: $prefetchOn)
                        }
                        SettingsCardRow {
                            Picker("预识别提前量（基准）", selection: $prefetchAhead) {
                                Text("15 秒").tag(15.0)
                                Text("30 秒").tag(30.0)
                                Text("60 秒").tag(60.0)
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow {
                            Text("提前量自适应：识别快自动扩大（最高 120 秒）备足字幕与译文，识别慢自动收紧防落后；下一段音频与当前段识别并行预取。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        SettingsCardRow {
                            Toggle("字幕缓存", isOn: $captionCacheOn)
                        }
                        SettingsCardRow {
                            Text("预识别结果与译文按视频+模型持久保存（上限 50MB，自动淘汰最旧）；换模型自动失效，低质量段提前量充足时自动重识别。关闭后不读不写缓存。当前占用 \(byteText(captions.captionCacheBytes()))。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        SettingsCardRow {
                            Button("重新识别当前段") {
                                captionCacheNotice = captions.reRecognizeCurrentSegment()
                                    ? "已删除当前段缓存并重新识别" : "尚无正在播放的视频"
                            }
                        }
                        SettingsCardRow {
                            Button("清除当前视频字幕缓存") {
                                captionCacheNotice = captions.clearCurrentVideoCaptionCache()
                                    ? "已清除并重新预识别" : "尚无正在播放的视频"
                            }
                        }
                        SettingsCardRow(isLast: captionCacheNotice == nil) {
                            Button("清除全部字幕缓存", role: .destructive) {
                                captions.clearAllCaptionCache()
                                captionCacheNotice = "已清除全部字幕缓存"
                            }
                        }
                        if let captionCacheNotice {
                            SettingsCardRow(isLast: true) {
                                Text(captionCacheNotice)
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    SectionCard(title: "识别进阶") {
                        SettingsCardRow {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack { Text("识别窗口")
                                    Slider(value: Binding(get: { windowSeconds },
                                                      set: { windowSeconds = $0
                                                             windowManual = true }),
                                           in: 2...10, step: 0.5)
                                    Text(String(format: "%.1f秒", windowSeconds))
                                        .monospacedDigit() }
                                Text("快模型（SenseVoice/Zipformer）建议 6 秒长句更完整；慢模型（kotoba 原版/Qwen3）窗口即段长，建议 10 秒；改动即时生效")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        SettingsCardRow(isLast: true) {
                            Toggle("上下文识别", isOn: $contextOn)
                        }
                    }
                    SectionCard(title: "翻译") {
                        SettingsCardRow {
                            Picker("翻译引擎", selection: $translationEngineRaw) {
                                ForEach(TranslationEngine.allCases) { Text($0.rawValue).tag($0.rawValue) }
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow {
                            HStack {
                                SecureField(deeplKeySaved ? "DeepL API key（已保存）" : "DeepL API key",
                                            text: $deeplKeyInput)
                                    .autocapitalization(.none).autocorrectionDisabled()
                                Button("保存") {
                                    DeepLKeychain.save(deeplKeyInput)
                                    deeplKeySaved = DeepLKeychain.load() != nil
                                    deeplKeyInput = ""
                                }
                                .disabled(deeplKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                                if deeplKeySaved {
                                    Button("清除", role: .destructive) {
                                        DeepLKeychain.delete()
                                        deeplKeySaved = false
                                    }
                                }
                            }
                        }
                        SettingsCardRow {
                            HStack {
                                Button(deeplTesting ? "测试中…" : "测试 key") {
                                    deeplTesting = true
                                    deeplTestResult = nil
                                    Task {
                                        deeplTestResult = await DeepLTranslator.shared.testKey()
                                        deeplTesting = false
                                    }
                                }
                                .disabled(deeplTesting || !deeplKeySaved)
                                if deeplTesting { ProgressView() }
                            }
                        }
                        if let deeplTestResult {
                            SettingsCardRow {
                                Text(deeplTestResult)
                                    .font(.footnote)
                                    .foregroundStyle(deeplTestResult.hasPrefix("✓") ? .green : .red)
                            }
                        }
                        SettingsCardRow(isLast: true) {
                            Text("DeepL Free key 以 :fx 结尾自动走免费域名；无 key 时自动跳过走 Google。key 只存本机 Keychain。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    SectionCard(title: "字幕外观") {
                        SettingsCardRow {
                            Picker("显示模式", selection: $displayModeRaw) {
                                ForEach(CaptionDisplayMode.allCases) { Text($0.rawValue).tag($0.rawValue) }
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow {
                            Picker("字幕位置", selection: $positionRaw) {
                                ForEach(CaptionPosition.allCases) { Text($0.rawValue).tag($0.rawValue) }
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow {
                            Picker("保留句数", selection: $keepCount) {
                                Text("1 句（新句替换旧句）").tag(1)
                                Text("2 句").tag(2)
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow {
                            HStack { Text("字号").frame(width: 72, alignment: .leading); Slider(value: $fontSize, in: 13...28, step: 1)
                                Text("\(Int(fontSize))").monospacedDigit() }
                        }
                        SettingsCardRow {
                            HStack { Text("背景透明度").frame(width: 72, alignment: .leading)
                                Slider(value: $captionOpacity, in: 0...1, step: 0.05)
                                Text("\(Int(captionOpacity * 100))%").monospacedDigit() }
                        }
                        SettingsCardRow {
                            Picker("长按倍速", selection: $longPressRate) {
                                Text("2x").tag(2.0)
                                Text("3x").tag(3.0)
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow {
                            Button("字幕位置复位") { captionOffsetY = 0 }
                        }
                        SettingsCardRow(isLast: true) {
                            HStack { Text("字幕延迟").frame(width: 72, alignment: .leading)
                                Slider(value: $captionDelay, in: -2...2, step: 0.25)
                                Text(String(format: "%+.2gs", captionDelay)).monospacedDigit() }
                        }
                    }
                    SectionCard(title: "模型管理",
                                footer: "模型保存在本机，启动直接加载；使用中的模型需先切换才能删除。") {
                        SettingsCardRow {
                            Picker("下载源", selection: $endpointRaw) {
                                ForEach(DownloadEndpoint.allCases) { Text($0.rawValue).tag($0.rawValue) }
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        ForEach(Array(WhisperModel.allCases.enumerated()),
                                id: \.element.id) { index, model in
                            SettingsCardRow(
                                isLast: index == WhisperModel.allCases.count - 1) {
                                modelRow(model)
                            }
                        }
                    }
                    SectionCard(title: "调试",
                                footer: "开启后主页下方显示识别日志（时间戳/原文/译文/耗时），可一键复制或分享；可加载 SRT 参考字幕按播放时间对照。") {
                        SettingsCardRow(isLast: true) {
                            HStack(spacing: 10) {
                                SettingsIcon(systemName: "terminal")
                                Toggle("调试模式", isOn: $debugMode)
                            }
                        }
                    }
                    SectionCard(title: "关于 Subly") {
                        SettingsCardRow {
                            HStack {
                                Text("版本")
                                Spacer()
                                Text(appVersion).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        switch updateChecker.state {
                        case .checking:
                            SettingsCardRow {
                                HStack { ProgressView(); Text("正在检查更新…") }
                            }
                        case .upToDate:
                            SettingsCardRow {
                                Text("已是最新版本").foregroundStyle(.secondary)
                            }
                        case let .updateAvailable(version, url, _):
                            SettingsCardRow {
                                Text("有新版本 v\(version)").foregroundStyle(.orange)
                            }
                            SettingsCardRow {
                                HStack {
                                    updateDownloadButton
                                    Spacer()
                                    Button(copiedUpdateLink ? "已复制链接" : "复制 Release 链接") {
                                        UIPasteboard.general.string = url.absoluteString
                                        copiedUpdateLink = true
                                    }
                                }
                            }
                            SettingsCardRow {
                                updateDownloadProgress
                            }
                        case .failed:
                            SettingsCardRow {
                                Text("检查失败，请检查网络后重试")
                                    .foregroundStyle(.secondary)
                            }
                        case .idle:
                            EmptyView()
                        }
                        SettingsCardRow(isLast: true) {
                            Button("检查更新") { updateChecker.check(manual: true) }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(SublyTheme.canvas)
            .font(.subheadline)
            .onAppear { captions.refreshModelSizes() }
            .alert("删除模型？", isPresented: Binding(
                get: { modelToDelete != nil },
                set: { if !$0 { modelToDelete = nil } })) {
                Button("取消", role: .cancel) { modelToDelete = nil }
                Button("删除", role: .destructive) {
                    if let m = modelToDelete, let freed = captions.deleteModel(m) {
                        modelNotice = "已删除 \(m.shortName)，释放约 \(mb(freed)) MB"
                    }
                    modelToDelete = nil
                }
            } message: {
                Text("删除 \(modelToDelete?.shortName ?? "") 的本地文件释放空间，之后使用需重新下载。")
            }
            .alert("模型管理", isPresented: Binding(
                get: { modelNotice != nil },
                set: { if !$0 { modelNotice = nil } })) {
                Button("好") { modelNotice = nil }
            } message: { Text(modelNotice ?? "") }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
        }
    }

    // MARK: - 逻辑

    private func mb(_ bytes: Int64) -> String {
        String(format: "%.0f", Double(bytes) / 1_000_000)
    }

    private func retryModel(force: Bool = false) {
        let model = WhisperModel(rawValue: modelRaw) ?? .small
        let endpoint = DownloadEndpoint(rawValue: endpointRaw) ?? .mirror
        Task { await captions.loadModel(model, endpoint: endpoint, force: force) }
    }

    private func applySettings() {
        captions.language = CaptionLanguage(rawValue: languageRaw) ?? .japanese
        captions.enabled = captionsOn
        captions.displayDelay = captionDelay
        captions.keepCount = keepCount
        captions.hallucinationFilter = hallucinationFilter
        captions.prefetchEnabled = prefetchOn
        captions.prefetchAhead = prefetchAhead
        captions.captionCacheEnabled = captionCacheOn
        captions.selectedModel = WhisperModel(rawValue: modelRaw)
        captions.windowSeconds = windowSeconds
        captions.windowManuallySet = windowManual
        captions.contextEnabled = contextOn
        captions.translationEngineName = translationEngineRaw
        captions.displayModeName = displayModeRaw
        captions.draftTranslationSettingsChanged()
        captions.logEnvironmentChange()
        captions.resumePrefetchIfNeeded()
    }

    private func play(_ raw: String, headers: [String: String] = [:]) {
        let url = raw.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }
        vm.load(urlString: url, headers: headers)
        // 播放 artplayer 示例时自动加载官方参考字幕（调试对照）
        if url == ReferenceSubtitles.artplayerVideoURL, !reference.isLoaded {
            Task { await reference.loadArtplayerSample() }
        }
        // 带凭据的 URL（Emby api_key 等）不进历史，避免 token 落盘/展示
        if !url.lowercased().contains("api_key=") {
            history.removeAll { $0 == url }
            history.insert(url, at: 0)
            history = Array(history.prefix(20))
            UserDefaults.standard.set(history, forKey: "urlHistory")
        }
    }

    private func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}


struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// 系统共享表单：选 LC / SideStore 安装 IPA
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 文件行小字：大小 + 视频时长（异步加载）
private struct FileMetaText: View {
    let file: ContentView.LocalFile
    @State private var duration: Double?
    var body: some View {
        Text(meta).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            .task {
                guard file.isVideo else { return }
                let asset = AVURLAsset(url: file.url)
                if let d = try? await asset.load(.duration), d.seconds.isFinite {
                    duration = d.seconds
                }
            }
    }
    private var meta: String {
        let size = ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
        guard let duration else { return size }
        let s = Int(duration)
        let t = s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                          : String(format: "%d:%02d", s / 60, s % 60)
        return "\(size) · \(t)"
    }
}


/// 沙盒目录浏览：目录树逐级进入，文件显示大小/类型，视频点击播放，
/// 任意文件可共享，滑动删除（模型目录二次确认防误删使用中模型）。
private struct DirectoryView: View {
    let title: String
    let directory: URL
    let onPlay: (URL) -> Void
    let onShare: (URL) -> Void
    @State private var entries: [URL] = []
    @State private var pendingDelete: URL?

    var body: some View {
        List {
            if entries.isEmpty {
                Text("空目录").foregroundStyle(.secondary)
            }
            ForEach(entries, id: \.path) { url in
                row(url)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            if url.path.contains("WhisperModels") {
                                pendingDelete = url
                            } else {
                                delete(url)
                            }
                        } label: { Label("删除", systemImage: "trash") }
                        Button { onShare(url) } label: {
                            Label("共享", systemImage: "square.and.arrow.up")
                        }
                    }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .alert("删除模型目录？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } })) {
            Button("取消", role: .cancel) { pendingDelete = nil }
            Button("删除", role: .destructive) {
                if let u = pendingDelete { delete(u) }
                pendingDelete = nil
            }
        } message: {
            Text("这是模型文件，删除后需重新下载；使用中的模型请先在设置里切换。")
        }
    }

    @ViewBuilder
    private func row(_ url: URL) -> some View {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isDir {
            NavigationLink {
                DirectoryView(title: url.lastPathComponent, directory: url,
                              onPlay: onPlay, onShare: onShare)
            } label: {
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(.secondary)
                    Text(url.lastPathComponent).lineLimit(1)
                    Spacer()
                    DirSizeText(url: url)
                }
            }
        } else {
            Button {
                if isVideo(url) { onPlay(url) } else { onShare(url) }
            } label: {
                HStack {
                    Image(systemName: isVideo(url) ? "film" : "doc")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).lineLimit(1)
                            .foregroundStyle(.primary)
                        Text(meta(url)).font(.caption)
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    Spacer()
                }
            }
        }
    }

    private func isVideo(_ url: URL) -> Bool {
        ["mp4", "mov", "m4v", "mkv", "avi", "webm", "ts"]
            .contains(url.pathExtension.lowercased())
    }

    private func meta(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let ext = url.pathExtension.isEmpty ? "文件" : url.pathExtension.uppercased()
        return "\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) · \(ext)"
    }

    private func refresh() {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        entries = items.sorted {
            let da = (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let db = (try? $1.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if da != db { return da && !db }
            return $0.lastPathComponent < $1.lastPathComponent
        }
    }

    private func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        refresh()
    }
}

/// 目录占用大小（后台递归统计）
private struct DirSizeText: View {
    let url: URL
    @State private var text = "…"
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            .task {
                let total = await Task.detached(priority: .utility) {
                    Self.directorySize(url)
                }.value
                text = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            }
    }
    nonisolated static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: url,
                                     includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        var total: Int64 = 0
        for case let item as URL in en {
            let v = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if v?.isRegularFile == true { total += Int64(v?.fileSize ?? 0) }
        }
        return total
    }
}

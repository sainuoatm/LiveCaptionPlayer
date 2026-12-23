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
    /// 播放器 UI 协调器：四种形态共享旋转/镜像/锁定/标题/定时关闭
    @State private var coordinator = SublyPlayerCoordinator()
    @State private var scrubPreview: Double?
    @State private var hudText: String?
    @State private var hudIcon: String?
    /// HUD 形态：居中卡片 / 顶部胶囊（长按倍速）/ 中央进度条（亮度·音量）
    @State private var hudStyle: HUDStyle = .center
    @State private var hudBarValue: Double?
    @State private var hudBarColor: Color = .white
    enum HUDStyle { case center, topCapsule, bar }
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
    @State private var activeMountId = "local"
    @State private var nasEntries: [NASEntry] = []
    @State private var nasPath = "/"
    @State private var nasLoading = false
    @State private var nasError: String?
    @State private var fileSearch = ""
    @State private var fileFilter = "全部"
    @State private var showMountSheet = false
    @State private var showImportSheet = false
    @State private var editingMount: StorageMount?
    @State private var mountForm = MountForm()
    @State private var mountFormError: String?
    @State private var mountSaving = false
    @State private var importDirectURL = ""
    @AppStorage("videoAspectMode") private var aspectModeRaw = "适应"
    @State private var modelFilter = "全部"
    @State private var mountsList: [StorageMount] = {
        guard let data = UserDefaults.standard.data(forKey: "storageMounts"),
              let list = try? JSONDecoder().decode([StorageMount].self, from: data)
        else { return [] }
        return list
    }()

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

    private var videoGravity: AVLayerVideoGravity {
        switch aspectModeRaw {
        case "填充": return .resizeAspectFill
        case "拉伸": return .resize
        default: return .resizeAspect
        }
    }

    private func setSleepTimer(_ option: SleepOption) {
        let message = coordinator.setSleep(option)
        showHUD(icon: option.isActive ? "moon.zzz.fill" : "moon.zzz",
                text: message)
    }

    /// 导出双语 SRT 到 Documents 并弹共享表单（原型）
    private func exportBilingualSRT() {
        let entries = captions.timeline.sorted { $0.start < $1.start }
        guard !entries.isEmpty else {
            showHUD(icon: "doc.text", text: "暂无已识别字幕可导出")
            return
        }
        func stamp(_ s: Double) -> String {
            let ms = Int((s - floor(s)) * 1000)
            let total = Int(s)
            return String(format: "%02d:%02d:%02d,%03d",
                          total / 3600, (total / 60) % 60, total % 60, ms)
        }
        var out = ""
        for (i, e) in entries.enumerated() {
            out += "\(i + 1)\n\(stamp(e.start)) --> \(stamp(max(e.end, e.start + 0.5)))\n"
            out += e.original + "\n"
            if let tr = e.translated { out += tr + "\n" }
            out += "\n"
        }
        let dir = FileManager.default.urls(for: .documentDirectory,
                                           in: .userDomainMask)[0]
            .appendingPathComponent("Videos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Subly-双语字幕.srt")
        do {
            try out.write(to: url, atomically: true, encoding: .utf8)
            shareItem = ShareItem(url: url)
            refreshLocalFiles()
        } catch {
            showHUD(icon: "doc.text", text: "导出失败：\(error.localizedDescription)")
        }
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
            EmbyTabView { url, headers, diagnostic in
                // 统一全屏直开：不跳 Tab，退出停留在 Emby 页
                // 协商诊断（成败/选用 URL/探活 HTTP）先进调试日志，
                // 播不了时日志能直接定位卡在哪一段
                captions.logCapture(
                    key: "emby-negotiate-\(Int(Date().timeIntervalSince1970 * 1000))",
                    message: diagnostic)
                urlText = url
                play(url, headers: headers, source: "Emby")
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
        // 全局跨页 PiP：5 个 Tab 持续悬浮，顶层叠加不挤压下层页面
        if showMiniPlayer {
            GlobalPiPOverlay(
                vm: vm, captions: captions, title: coordinator.title,
                gravity: videoGravity, captionsOn: captionsOn,
                onExpand: {
                    showMiniPlayer = false
                    showFullscreen = true
                },
                onClose: {
                    showMiniPlayer = false
                    if vm.isPlaying { vm.togglePlay() }
                })
                .padding(.trailing, 12).padding(.bottom, 64)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
        }
        .animation(.easeInOut(duration: 0.25), value: showMiniPlayer)
        .fullScreenCover(isPresented: $showFullscreen) { fullscreenView }
        .onChange(of: showFullscreen) { _, presented in
            // 呈现动画开始前就锁方向，全屏直接横屏展示，
            // 不等 onAppear 才转（会先竖屏闪一下再旋转）
            OrientationController.set(presented ? .landscape : .portrait)
            if presented { fullscreenLandscape = true }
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
                // pending 带上屏时刻：按截止时间排序，先译马上要显示的。
                // 旧版先塞 debugLog 里所有未译的已播句、再逐句串行请求，
                // 一窗十几句要译十几秒，译文永远追不上画面（只剩日语）
                var pending: [(id: UUID, original: String,
                               context: String?, at: Double)] = []
                func consider(id: UUID, original: String,
                              translated: String?, at: Double,
                              context: String? = nil) {
                    guard seen.insert(id).inserted else { return }
                    if translated == nil && resolved[id] != original {
                        pending.append((id, original, context, at))
                    }
                }
                for line in captions.lines {
                    consider(id: line.id, original: line.original,
                             translated: line.translated, at: line.videoTime,
                             context: captions.translationContext(
                                for: line.id, original: line.original))
                }
                // 翻译预取：只译未来 45 秒内、且还没播完的预识别句，
                // 已播完的不再补译堵队列；译文回填时间线+字幕缓存
                for entry in captions.timeline
                where entry.start <= vm.currentTime + 45
                    && entry.end >= vm.currentTime - 2 {
                    consider(id: entry.id, original: entry.original,
                             translated: entry.translated, at: entry.start,
                             context: captions.translationContext(
                                for: entry.id, original: entry.original))
                }
                pending.sort { $0.at < $1.at }
                // DeepL 整批一次请求（text 数组），一窗句子同时回来
                var remaining = pending
                if deeplFirst, !pending.isEmpty {
                    remaining = []
                    var idx = 0
                    while idx < pending.count {
                        let chunk = Array(pending[idx..<min(idx + 24, pending.count)])
                        let texts = await DeepLTranslator.shared.translateBatch(
                            chunk.map(\.original),
                            context: chunk.first?.context)
                        for (j, line) in chunk.enumerated() {
                            if j < texts.count, let text = texts[j] {
                                resolved[line.id] = line.original
                                captions.applyTranslation(
                                    id: line.id, translated: text, source: "DeepL")
                            } else {
                                remaining.append(line)
                            }
                        }
                        idx += chunk.count
                    }
                }
                for line in remaining {
                    resolved[line.id] = line.original
                    var fallbackReason: String? = deeplFirst ? "DeepL失败" : nil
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
        .sheet(isPresented: $coordinator.showQuickSheet) { quickSheet }
        .sheet(isPresented: $coordinator.showDebugSheet) {
            PlayerDebugLogView(captions: captions, reference: reference,
                               currentTime: vm.currentTime) {
                coordinator.showDebugSheet = false
            }
        }
        .onChange(of: vm.currentTime) { _, time in
            coordinator.checkSleepAtFinish(currentTime: time,
                                           duration: vm.duration)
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

                engineStatusRow
                    .padding(.horizontal, 12).padding(.top, 8)
                // 调试模式开=日志面板，关=双语时间轴（二选一，提示词 §7）
                if debugMode {
                    debugPanel
                } else if !captions.timeline.isEmpty {
                    timelineCard
                }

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
            .onAppear {
                vm.captions = captions
                captions.videoTimeProvider = { [weak vm] in vm?.currentTime ?? 0 }
                coordinator.bind(player: vm, captions: captions)
                browser.onPlayVideo = { url, headers in
                    showMiniPlayer = false
                    urlText = url
                    play(url, headers: headers, source: "浏览器嗅探")
                    showFullscreen = true
                }
                browser.onFloatVideo = { url, headers in
                    urlText = url
                    play(url, headers: headers, source: "浏览器嗅探")
                    showMiniPlayer = true
                }
                browser.onFullscreenVideo = { url, headers in
                    showMiniPlayer = false
                    urlText = url
                    play(url, headers: headers, source: "浏览器嗅探")
                    showFullscreen = true
                }
                applySettings()
                retryModel()
                updateChecker.check()  // 启动自动检查更新，失败静默
            }
        }
    }

    // MARK: - 播放舞台（嵌入 / 全屏共用，EmbeddedPlayerStageView）

    @ViewBuilder
    private func videoArea(fullscreen: Bool) -> some View {
        ZStack(alignment: position == .bottom ? .bottom : .top) {
            // 视频渲染层：独立承接旋转/镜像/比例变换
            GeometryReader { geo in
                PlayerLayerView(player: vm.player, gravity: videoGravity) { layer in
                    vm.registerPlayerLayer(layer)
                }
                .frame(width: coordinator.rotation % 180 == 0
                       ? geo.size.width : geo.size.height,
                       height: coordinator.rotation % 180 == 0
                       ? geo.size.height : geo.size.width)
                .rotationEffect(.degrees(Double(coordinator.rotation)))
                .scaleEffect(x: coordinator.mirrored ? -1 : 1, y: 1)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
            .background(Color.black)

            // 手势层（锁屏态禁用，单击只提示已锁定）
            PlayerGestureOverlay(
                onSingleTap: {
                    if coordinator.locked {
                        showHUD(icon: "lock.fill", text: "已锁定")
                    } else {
                        coordinator.controlsVisible.toggle()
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
                            text: "\(String(format: "%.2g", longPressRate))x 倍速播放中 >>",
                            style: .topCapsule)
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
                    // 中央 HUD：图标 + 进度条（亮度琥珀 / 音量靛蓝）+ 百分比
                    showHUD(icon: isBrightness ? "sun.max.fill" : "speaker.wave.2.fill",
                            text: "\(isBrightness ? "亮度" : "音量") \(Int(value * 100))%",
                            style: .bar, barValue: value,
                            barColor: isBrightness ? .orange : SublyTheme.accent)
                },
                isLocked: coordinator.locked
            )

            // 字幕叠加层：在变换层之外，旋转/镜像不影响，始终正向
            if captionsOn, !captions.lines.isEmpty || !captions.streamDraft.isEmpty {
                SubtitleOverlayView(
                    lines: captions.lines,
                    draft: captions.streamDraft,
                    draftTranslation: captions.streamDraftTranslation,
                    displayMode: displayMode,
                    fontSize: fontSize, opacity: captionOpacity)
                .animation(.easeInOut(duration: 0.35),
                           value: captions.lines.map(\.id))
                .padding(position == .bottom ? .bottom : .top,
                         position == .bottom
                             ? ((coordinator.controlsVisible || !vm.isPlaying) && !coordinator.locked ? 118 : 10)
                             : (fullscreen && coordinator.controlsVisible && !coordinator.locked ? 64 : 10))
                .padding(.horizontal, 20)
                .animation(.easeInOut(duration: 0.2),
                           value: coordinator.controlsVisible)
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

            // HUD（倍速顶部胶囊 / 亮度音量中央条 / 其余居中卡片）
            if let hudText {
                hudView(text: hudText)
                    .allowsHitTesting(false)
            }

            // 截屏快门闪烁
            if coordinator.screenshotFlash {
                Color.white.opacity(0.85)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            // 左侧防误触锁屏：垂直居中，锁定态只留此钮
            if coordinator.controlsVisible || coordinator.locked {
                HStack {
                    GlassIconButton(
                        systemName: coordinator.locked ? "lock.fill" : "lock.open.fill",
                        active: coordinator.locked,
                        label: coordinator.locked ? "解锁" : "锁定屏幕") {
                        coordinator.locked.toggle()
                        showHUD(icon: coordinator.locked ? "lock.fill" : "lock.open.fill",
                                text: coordinator.locked ? "已锁定" : "已解锁")
                        pokeControls()
                    }
                    .padding(.leading, 12)
                    Spacer()
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }

            // 顶部栏：全屏为完整 HUD，嵌入为精简版
            if coordinator.controlsVisible, !coordinator.locked {
                VStack(spacing: 0) {
                    if fullscreen {
                        fullscreenTopBar
                    } else {
                        embeddedTopBar
                    }
                    Spacer()
                }
                .transition(.opacity)
            }

            // 底部 HUD：引擎状态行 + 三层进度 + 播控行
            if (coordinator.controlsVisible || !vm.isPlaying), !coordinator.locked {
                VStack(spacing: 0) {
                    Spacer()
                    if !vm.isPlaying {
                        Button { vm.togglePlay(); pokeControls() } label: {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 56))
                                .foregroundStyle(.white.opacity(0.9))
                                .shadow(radius: 6)
                        }
                        .accessibilityLabel("播放")
                        Spacer()
                    }
                    bottomHUD(fullscreen: fullscreen)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: coordinator.controlsVisible)
        .animation(.easeOut(duration: 0.15), value: coordinator.screenshotFlash)
    }

    @ViewBuilder
    private func hudView(text: String) -> some View {
        switch hudStyle {
        case .topCapsule:
            VStack {
                HStack(spacing: 6) {
                    if let hudIcon { Image(systemName: hudIcon) }
                    Text(text).font(.subheadline.bold().monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.12),
                                                lineWidth: 0.5))
                Spacer()
            }
            .padding(.top, 56)
            .frame(maxWidth: .infinity)
        case .bar:
            VStack(spacing: 8) {
                if let hudIcon {
                    Image(systemName: hudIcon).font(.title2)
                }
                if let value = hudBarValue {
                    Capsule().fill(Color.white.opacity(0.25))
                        .frame(width: 140, height: 5)
                        .overlay(alignment: .leading) {
                            Capsule().fill(hudBarColor)
                                .frame(width: 140 * min(max(value, 0), 1),
                                       height: 5)
                        }
                }
                Text(text).font(.subheadline.bold().monospacedDigit())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Color.black.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        case .center:
            VStack(spacing: 4) {
                if let hudIcon { Image(systemName: hudIcon).font(.title2) }
                Text(text).font(.subheadline.bold().monospacedDigit())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Color.black.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    /// 全屏顶部 HUD：返回 + 标题/来源 + 旋转/方向/日志/PiP/定时/截屏
    private var fullscreenTopBar: some View {
        HStack(spacing: 8) {
            Button { showFullscreen = false } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(
                        Color.white.opacity(0.12), lineWidth: 0.5))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出全屏并返回原页面")

            VStack(alignment: .leading, spacing: 1) {
                Text(coordinator.title.isEmpty ? "Subly" : coordinator.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white).lineLimit(1)
                if !coordinator.sourceLabel.isEmpty || vm.duration > 0 {
                    Text(sourceSubtitle)
                        .font(.caption2).foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
            .shadow(radius: 3)

            Spacer()

            GlassIconButton(
                systemName: "rotate.right",
                active: coordinator.rotation != 0,
                badge: coordinator.rotation == 0 ? nil : "\(coordinator.rotation)°",
                label: "画面旋转 90 度") {
                coordinator.rotate90()
                showHUD(icon: "rotate.right",
                        text: "画面旋转 \(coordinator.rotation)°")
                pokeControls()
            }
            GlassIconButton(
                systemName: fullscreenLandscape
                    ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate",
                label: "切换横竖屏") {
                fullscreenLandscape = !OrientationController.isLandscapeNow
                OrientationController.set(fullscreenLandscape ? .landscape : .portrait)
                showHUD(icon: "rectangle.portrait.rotate",
                        text: fullscreenLandscape ? "横屏" : "竖屏")
                pokeControls()
            }
            GlassIconButton(systemName: "terminal", label: "识别调试日志") {
                coordinator.showDebugSheet = true
                pokeControls()
            }
            GlassIconButton(systemName: "pip.enter", label: "画中画小窗") {
                // 收缩为全局可拖拽小窗，退出全屏停留在原页面
                showFullscreen = false
                showMiniPlayer = true
            }
            sleepMenuButton
            GlassIconButton(systemName: "camera", label: "截屏") {
                takeScreenshot()
                pokeControls()
            }
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 18)
        .background(LinearGradient(
            colors: [.black.opacity(0.85), .clear],
            startPoint: .top, endPoint: .bottom))
    }

    private var sourceSubtitle: String {
        var parts: [String] = []
        if !coordinator.sourceLabel.isEmpty { parts.append(coordinator.sourceLabel) }
        if vm.duration > 0 { parts.append(format(vm.duration)) }
        return parts.joined(separator: " · ")
    }

    /// 嵌入态顶栏：字幕开关 + 更多（与底部行不重复的入口）
    private var embeddedTopBar: some View {
        HStack(spacing: 8) {
            Spacer()
            GlassIconButton(
                systemName: captionsOn ? "captions.bubble.fill" : "captions.bubble",
                active: captionsOn, label: "字幕开关") {
                captionsOn.toggle()
                showHUD(icon: captionsOn ? "captions.bubble.fill" : "captions.bubble",
                        text: captionsOn ? "字幕开" : "字幕关")
                pokeControls()
            }
            Menu {
                Button { coordinator.showQuickSheet = true } label: {
                    Label("字幕与模型微调", systemImage: "slider.horizontal.3")
                }
                Button { coordinator.showDebugSheet = true } label: {
                    Label("识别调试日志", systemImage: "terminal")
                }
                Divider()
                Button { showMiniPlayer = true } label: {
                    Label("画中画小窗", systemImage: "pip.enter")
                }
                Button { takeScreenshot() } label: {
                    Label("截屏（含字幕）", systemImage: "camera")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(
                        Color.white.opacity(0.12), lineWidth: 0.5))
                    .contentShape(Circle())
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 18)
        .background(LinearGradient(
            colors: [.black.opacity(0.55), .clear],
            startPoint: .top, endPoint: .bottom))
    }

    private var sleepMenuButton: some View {
        Menu {
            ForEach([SleepOption.off, .minutes(15), .minutes(30), .atFinish],
                    id: \.label) { option in
                Button {
                    setSleepTimer(option)
                    pokeControls()
                } label: {
                    if coordinator.sleepOption == option {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "clock")
                    .font(.system(size: 16, weight: .medium))
                if let countdown = coordinator.sleepCountdownLabel {
                    Text(countdown).font(.caption2.bold().monospacedDigit())
                }
            }
            .foregroundStyle(coordinator.sleepOption.isActive
                             ? SublyTheme.accent : .white)
            .frame(minWidth: 40, minHeight: 40)
            .padding(.horizontal, coordinator.sleepOption.isActive ? 6 : 0)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(
                Color.white.opacity(coordinator.sleepOption.isActive ? 0.35 : 0.12),
                lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .accessibilityLabel("定时关闭")
    }

    /// 截屏：快门闪烁 + 合成当前双语字幕存相册 + Toast
    private func takeScreenshot() {
        coordinator.screenshotFlash = true
        Task {
            try? await Task.sleep(nanoseconds: 160_000_000)
            coordinator.screenshotFlash = false
        }
        var captionTexts: [String] = []
        if captionsOn, let line = captions.lines.last {
            if displayMode != .chineseOnly || line.translated == nil {
                captionTexts.append(line.original)
            }
            if displayMode != .originalOnly, let translated = line.translated {
                captionTexts.append(translated)
            }
        }
        vm.captureScreenshot(captionLines: captionTexts) { message in
            showHUD(icon: "camera.fill", text: message)
        }
    }

    /// 底部 HUD：引擎状态行 + 三层进度 + 播控操作行
    private func bottomHUD(fullscreen: Bool) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Circle().fill(captions.isReady ? SublyTheme.ready : Color.orange)
                    .frame(width: 7, height: 7)
                Text((WhisperModel(rawValue: modelRaw) ?? .small).shortName)
                    .font(.caption.weight(.semibold)).lineLimit(1)
                if prefetchOn, vm.duration > 0 {
                    Text("预识别 +\(max(0, Int(captions.coveredUntil - vm.currentTime)))s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(SublyTheme.ready)
                }
                Text("双击±10s · 长按倍速 · 横拖进度")
                    .font(.caption2).foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                Spacer()
                Text("\(format(scrubPreview ?? vm.currentTime)) / \(format(vm.duration))")
                    .font(.caption.monospacedDigit())
            }
            .foregroundStyle(.white)

            ThreeLayerSeekBar(
                duration: vm.duration,
                currentTime: vm.currentTime,
                bufferedUntil: vm.bufferedUntil,
                coveredUntil: captions.coveredUntil,
                onScrubPreview: { target in
                    scrubPreview = target
                    showHUD(icon: "arrow.left.and.right",
                            text: "\(format(target)) / \(format(vm.duration))",
                            sticky: true)
                },
                onSeek: { target in
                    scrubPreview = nil
                    vm.seek(to: target)
                    hudText = nil
                    pokeControls()
                })

            HStack(spacing: 14) {
                Button { vm.seek(by: -10); pokeControls() } label: {
                    Image(systemName: "gobackward.10").font(.title3)
                }
                .accessibilityLabel("后退 10 秒")
                Button { vm.togglePlay(); pokeControls() } label: {
                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(width: 44, height: 44)
                        .background(Color.white, in: Circle())
                }
                .accessibilityLabel(vm.isPlaying ? "暂停" : "播放")
                Button { vm.seek(by: 10); pokeControls() } label: {
                    Image(systemName: "goforward.10").font(.title3)
                }
                .accessibilityLabel("前进 10 秒")

                Spacer()

                Button {
                    coordinator.rotate90()
                    showHUD(icon: "rotate.right",
                            text: "画面旋转 \(coordinator.rotation)°")
                    pokeControls()
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "rotate.right")
                        if coordinator.rotation != 0 {
                            Text("\(coordinator.rotation)°")
                                .font(.caption2.bold().monospacedDigit())
                        }
                    }
                    .foregroundStyle(coordinator.rotation != 0
                                     ? SublyTheme.accent : .white)
                }
                .accessibilityLabel("画面旋转 90 度")

                Button {
                    let modes = ["适应", "填充", "拉伸"]
                    let next = modes[((modes.firstIndex(of: aspectModeRaw) ?? 0) + 1) % modes.count]
                    aspectModeRaw = next
                    showHUD(icon: "aspectratio", text: "画面比例：\(next)")
                    pokeControls()
                } label: {
                    Text(aspectModeRaw).font(.caption.weight(.semibold))
                }
                .accessibilityLabel("画面比例")

                Button {
                    coordinator.mirrored.toggle()
                    showHUD(icon: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                            text: coordinator.mirrored ? "镜像开" : "镜像关")
                    pokeControls()
                } label: {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .foregroundStyle(coordinator.mirrored
                                         ? SublyTheme.accent : .white)
                }
                .accessibilityLabel("水平镜像")

                Button {
                    let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
                    let idx = rates.firstIndex { abs($0 - vm.rate) < 0.01 } ?? 1
                    let next = rates[(idx + 1) % rates.count]
                    vm.setRate(next)
                    showHUD(icon: "gauge.with.dots.needle.50percent",
                            text: "倍速 \(String(format: "%.2g", next))x")
                    pokeControls()
                } label: {
                    Text("\(vm.rate, specifier: "%.2g")x")
                        .font(.caption.bold().monospacedDigit())
                }
                .accessibilityLabel("倍速切换")

                Button {
                    captionsOn.toggle()
                    showHUD(icon: captionsOn
                            ? "captions.bubble.fill" : "captions.bubble",
                            text: captionsOn ? "字幕开" : "字幕关")
                    pokeControls()
                } label: {
                    Image(systemName: captionsOn
                          ? "captions.bubble.fill" : "captions.bubble")
                        .foregroundStyle(captionsOn ? SublyTheme.accent : .white)
                }
                .accessibilityLabel("字幕开关")

                Button {
                    coordinator.showQuickSheet = true
                    pokeControls()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("字幕与模型快捷微调")

                if !fullscreen {
                    Button { showFullscreen = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .accessibilityLabel("全屏")
                }
            }
            .foregroundStyle(.white)
            .font(.body)
        }
        .padding(.horizontal, 14)
        .padding(.top, 22).padding(.bottom, fullscreen ? 14 : 8)
        .background(LinearGradient(
            colors: [.clear, .black.opacity(0.85)],
            startPoint: .top, endPoint: .bottom))
    }

    private func showHUD(icon: String, text: String, sticky: Bool = false,
                         style: HUDStyle = .center,
                         barValue: Double? = nil, barColor: Color = .white) {
        hudIcon = icon
        hudText = text
        hudStyle = style
        hudBarValue = barValue
        hudBarColor = barColor
        hudTask?.cancel()
        guard !sticky, !longPressing else { return }
        hudTask = Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            if !longPressing { hudText = nil }
        }
    }

    private func pokeControls() {
        coordinator.controlsVisible = true
        scheduleControlsHide()
    }

    private func scheduleControlsHide() {
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if vm.isPlaying, !coordinator.locked {
                coordinator.controlsVisible = false
            }
        }
    }


    /// 已下载模型快捷胶囊：一键热切换，不退出播放
    @ViewBuilder
    private var modelCapsules: some View {
        let downloaded = WhisperModel.allCases.filter {
            (captions.modelSizes[$0] ?? 0) > 0
        }
        if downloaded.isEmpty {
            Text("暂无已下载模型，去设置页下载")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(downloaded) { model in
                        modelCapsule(model)
                    }
                }
            }
        }
    }

    private func modelCapsule(_ model: WhisperModel) -> some View {
        let active = captions.activeModel == model || modelRaw == model.rawValue
        return Button {
            modelRaw = model.rawValue
            retryModel(force: true)
        } label: {
            HStack(spacing: 4) {
                if active {
                    Circle().fill(SublyTheme.ready).frame(width: 6, height: 6)
                }
                Text(model.shortName)
                    .font(.footnote.weight(active ? .semibold : .regular))
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(active ? SublyTheme.accent.opacity(0.16)
                        : Color.primary.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(
                active ? SublyTheme.accent.opacity(0.5)
                    : Color.primary.opacity(0.08), lineWidth: 0.5))
            .foregroundStyle(active ? SublyTheme.accent : .primary)
        }
        .buttonStyle(.plain)
    }

    /// 字幕与模型快捷微调（PlayerQuickAdjustSheet）：不离开画面调整
    private var quickSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    SectionCard(title: "字幕") {
                        SettingsCardRow { Toggle("字幕开关", isOn: $captionsOn) }
                        SettingsCardRow {
                            Picker("显示模式", selection: $displayModeRaw) {
                                ForEach(CaptionDisplayMode.allCases) {
                                    Text($0.rawValue).tag($0.rawValue)
                                }
                            }.pickerStyle(.segmented)
                        }
                        SettingsCardRow {
                            Picker("字幕位置", selection: $positionRaw) {
                                ForEach(CaptionPosition.allCases) {
                                    Text($0.rawValue).tag($0.rawValue)
                                }
                            }.pickerStyle(.segmented)
                        }
                        SettingsCardRow {
                            HStack { Text("字幕延迟").frame(width: 72, alignment: .leading)
                                Slider(value: $captionDelay, in: -5...5, step: 0.5)
                                Text(String(format: "%+.1fs", captionDelay))
                                    .monospacedDigit().frame(width: 52, alignment: .trailing)
                                Button("归零") { captionDelay = 0 }
                                    .font(.footnote)
                                    .disabled(captionDelay == 0) }
                        }
                        SettingsCardRow {
                            HStack { Text("字号").frame(width: 72, alignment: .leading)
                                Slider(value: $fontSize, in: 12...32, step: 1)
                                Text("\(Int(fontSize))").monospacedDigit() }
                        }
                        SettingsCardRow(isLast: true) {
                            HStack { Text("背景透明度").frame(width: 72, alignment: .leading)
                                Slider(value: $captionOpacity, in: 0...1, step: 0.05)
                                Text("\(Int(captionOpacity * 100))%").monospacedDigit() }
                        }
                    }
                    SectionCard(title: "识别模型（已下载，点按热切换）") {
                        SettingsCardRow(isLast: true) { modelCapsules }
                    }
                    SectionCard(title: "识别") {
                        SettingsCardRow {
                            Picker("识别语言", selection: $languageRaw) {
                                ForEach(CaptionLanguage.allCases) {
                                    Text($0.rawValue).tag($0.rawValue)
                                }
                            }.pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow {
                            Toggle("预识别", isOn: $prefetchOn)
                        }
                        SettingsCardRow {
                            Button("重新识别当前段") {
                                _ = captions.reRecognizeCurrentSegment()
                                coordinator.showQuickSheet = false
                            }
                        }
                        SettingsCardRow(isLast: true) {
                            Button("导出双语 SRT") {
                                coordinator.showQuickSheet = false
                                exportBilingualSRT()
                            }
                        }
                    }
                    SectionCard(title: "画面") {
                        SettingsCardRow {
                            Picker("画面比例", selection: $aspectModeRaw) {
                                ForEach(["适应", "填充", "拉伸"], id: \.self) {
                                    Text($0).tag($0)
                                }
                            }.pickerStyle(.segmented)
                        }
                        SettingsCardRow(isLast: true) {
                            Picker("定时关闭", selection: Binding(
                                get: { coordinator.sleepOption },
                                set: { setSleepTimer($0) })) {
                                Text("关闭").tag(SleepOption.off)
                                Text("15 分").tag(SleepOption.minutes(15))
                                Text("30 分").tag(SleepOption.minutes(30))
                                Text("播完").tag(SleepOption.atFinish)
                            }.pickerStyle(.segmented)
                        }
                    }
                }
                .padding(16)
            }
            .background(SublyTheme.canvas)
            .navigationTitle("字幕与模型快捷微调")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { coordinator.showQuickSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var fullscreenView: some View {
        FullScreenPlayerView(errorMessage: vm.errorMessage) {
            videoArea(fullscreen: true)
        }
        .onAppear { fullscreenLandscape = true }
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

    /// 引擎状态+动作行（原型）：模型 · 预识别领先 · 重识别/参考SRT/导出
    private var engineStatusRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(captions.isReady ? SublyTheme.ready : Color.orange)
                    .frame(width: 7, height: 7)
                Text("\((WhisperModel(rawValue: modelRaw) ?? .small).shortName)")
                    .font(.footnote.weight(.semibold)).lineLimit(1)
                if prefetchOn, vm.duration > 0 {
                    Text("预识别 +\(max(0, Int(captions.coveredUntil - vm.currentTime)))s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(SublyTheme.ready)
                }
                Spacer()
                Text("双击±10s · 长按倍速 · 横拖进度")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button {
                    _ = captions.reRecognizeCurrentSegment()
                    showHUD(icon: "arrow.clockwise", text: "已重新识别当前段")
                } label: { Label("重识别当前段", systemImage: "arrow.clockwise") }
                Button {
                    if reference.isLoaded {
                        reference.clear()
                    } else {
                        Task { await reference.loadArtplayerSample() }
                    }
                    debugMode = true
                } label: {
                    Label(reference.isLoaded ? "关闭参考 SRT" : "加载参考 SRT",
                          systemImage: "doc.text")
                }
                Button { exportBilingualSRT() } label: {
                    Label("导出 SRT", systemImage: "square.and.arrow.up")
                }
            }
            .font(.caption).buttonStyle(.bordered).controlSize(.small)
        }
        .padding(10)
        .background(SublyTheme.surfaceCard,
                    in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(Color.primary.opacity(0.07),
                          lineWidth: SublyTheme.hairlineWidth))
    }

    /// 双语时间轴卡片（原型）：点击跳转，当前句高亮
    private var timelineCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("双语时间轴（\(captions.timeline.count) 句）")
                .font(.footnote.bold()).foregroundStyle(.secondary)
                .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 6)
            ForEach(captions.timeline.sorted { $0.start < $1.start }.suffix(30)) { entry in
                let isCurrent = vm.currentTime >= entry.start
                    && vm.currentTime < entry.end
                Button { vm.seek(to: entry.start) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Text(format(entry.start))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(isCurrent ? SublyTheme.accent : .secondary)
                            .frame(width: 52, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.original).font(.footnote)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let tr = entry.translated {
                                Text(tr).font(.footnote.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if isCurrent {
                            Text("播放中").font(.caption2.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(SublyTheme.accent, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(isCurrent ? SublyTheme.accent.opacity(0.10)
                                : Color.clear,
                                in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
            }
        }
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

    // MARK: - 文件页（原型：挂载卡片 + 搜索筛选 + 文件列表）

    private var mounts: [StorageMount] { mountsList }

    private func saveMounts(_ list: [StorageMount]) {
        mountsList = list
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: "storageMounts")
        }
    }

    private var filesTab: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    mountCards
                    statusBar
                    searchAndFilters
                    if let nasError {
                        Text(nasError).font(.footnote).foregroundStyle(.red)
                    }
                    if nasLoading {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在连接并读取目录…")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if activeMountId != "local", nasPath != "/" {
                        Button {
                            nasPath = (nasPath as NSString).deletingLastPathComponent
                            if nasPath.isEmpty { nasPath = "/" }
                            Task { await loadNAS() }
                        } label: {
                            Label("返回上级（\(nasPath)）", systemImage: "chevron.left")
                                .font(.footnote)
                        }
                    }
                    fileRows
                    sandboxSection
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(SublyTheme.canvas)
            .navigationTitle("文件")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 8) {
                        Button {
                            editingMount = nil
                            mountForm = MountForm()
                            showMountSheet = true
                        } label: {
                            Label("挂载 NAS", systemImage: "server.rack")
                                .font(.footnote)
                        }
                        Button { showImportSheet = true } label: {
                            Label("导入", systemImage: "plus").font(.footnote)
                        }
                    }
                }
            }
            .onAppear {
                refreshLocalFiles()
                if activeMountId != "local" { Task { await loadNAS() } }
            }
            .sheet(isPresented: $showMountSheet) { mountSheet }
            .sheet(isPresented: $showImportSheet) { importSheet }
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

    private var activeMount: StorageMount? {
        mounts.first { $0.id == activeMountId }
    }

    private var mountCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                mountCard(id: "local", badge: "LOCAL", name: "本机存储",
                          detail: "On My iPhone · Documents", editable: nil)
                ForEach(mounts) { mount in
                    mountCard(id: mount.id, badge: mount.proto.rawValue,
                              name: mount.name,
                              detail: mount.displayHost, editable: mount)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func mountCard(id: String, badge: String, name: String,
                           detail: String, editable: StorageMount?) -> some View {
        let active = activeMountId == id
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(badge)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(SublyTheme.accent)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(SublyTheme.accent.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 5))
                Spacer()
                if let editable {
                    Menu {
                        Button {
                            editingMount = editable
                            mountForm = MountForm(mount: editable)
                            showMountSheet = true
                        } label: { Label("编辑", systemImage: "pencil") }
                        Button(role: .destructive) {
                            var list = mounts
                            list.removeAll { $0.id == editable.id }
                            saveMounts(list)
                            NASKeychain.delete(editable.id)
                            SMBClient.shared.invalidate(editable.id)
                            if activeMountId == editable.id {
                                activeMountId = "local"
                            }
                        } label: { Label("删除挂载", systemImage: "trash") }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 144, alignment: .leading)
        .padding(10)
        .background(active ? SublyTheme.accent.opacity(0.12)
                    : SublyTheme.surfaceCard,
                    in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16)
            .strokeBorder(active ? SublyTheme.accent.opacity(0.6)
                          : Color.primary.opacity(0.07),
                          lineWidth: SublyTheme.hairlineWidth))
        .contentShape(Rectangle())
        .onTapGesture {
            activeMountId = id
            nasPath = "/"
            nasError = nil
            if id != "local" { Task { await loadNAS() } }
            else { refreshLocalFiles() }
        }
    }

    private var statusBar: some View {
        HStack {
            Text(activeMountId == "local"
                 ? "Documents/Videos"
                 : (activeMount?.displayHost ?? "") + (nasPath == "/" ? "" : nasPath))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Text("字幕缓存 \(byteText(captions.captionCacheBytes()))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(SublyTheme.ready)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(SublyTheme.surfaceCard,
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(Color.primary.opacity(0.06),
                          lineWidth: SublyTheme.hairlineWidth))
    }

    private var searchAndFilters: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索文件名…", text: $fileSearch)
                    .autocapitalization(.none).autocorrectionDisabled()
                if !fileSearch.isEmpty {
                    Button { fileSearch = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(SublyTheme.surfaceCard,
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.06),
                              lineWidth: SublyTheme.hairlineWidth))
            HStack(spacing: 6) {
                ForEach(["全部", "视频", "字幕 SRT"], id: \.self) { tag in
                    Button {
                        fileFilter = tag
                    } label: {
                        Text(tag).font(.caption.weight(.medium))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(fileFilter == tag
                                        ? SublyTheme.accent
                                        : Color.primary.opacity(0.06),
                                        in: Capsule())
                            .foregroundStyle(fileFilter == tag
                                             ? Color.white : Color.secondary)
                    }
                }
                Spacer()
                if activeMountId != "local" {
                    Button {
                        Task { await loadNAS() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                }
            }
        }
    }

    private func matchesFilter(name: String, isVideo: Bool, isSRT: Bool) -> Bool {
        if !fileSearch.isEmpty,
           !name.localizedCaseInsensitiveContains(fileSearch) { return false }
        switch fileFilter {
        case "视频": return isVideo
        case "字幕 SRT": return isSRT
        default: return true
        }
    }

    @ViewBuilder
    private var fileRows: some View {
        if activeMountId == "local" {
            let shown = localFiles.filter {
                matchesFilter(name: $0.name, isVideo: $0.isVideo,
                              isSRT: $0.url.pathExtension.lowercased() == "srt")
            }
            if shown.isEmpty {
                emptyFilesHint("暂无本地文件，点右上角「导入」添加视频")
            } else {
                VStack(spacing: 8) {
                    ForEach(shown) { file in
                        fileRow(name: file.name,
                                meta: byteText(file.size),
                                isDirectory: false, isVideo: file.isVideo,
                                isSRT: file.url.pathExtension.lowercased() == "srt") {
                            if file.isVideo {
                                play(file.url.absoluteString, source: "本地文件")
                                showFullscreen = true
                            } else if file.url.pathExtension.lowercased() == "srt" {
                                setLocalSRTReference(file.url)
                            } else {
                                shareItem = ShareItem(url: file.url)
                            }
                        }
                        .contextMenu {
                            Button { shareItem = ShareItem(url: file.url) } label: {
                                Label("共享", systemImage: "square.and.arrow.up")
                            }
                            Button(role: .destructive) {
                                try? FileManager.default.removeItem(at: file.url)
                                refreshLocalFiles()
                            } label: { Label("删除", systemImage: "trash") }
                        }
                    }
                }
            }
        } else {
            let shown = nasEntries.filter {
                $0.isDirectory || matchesFilter(name: $0.name,
                                                isVideo: $0.isVideo,
                                                isSRT: $0.isSRT)
            }
            if shown.isEmpty && !nasLoading && nasError == nil {
                emptyFilesHint("此目录为空或没有匹配文件")
            } else {
                VStack(spacing: 8) {
                    ForEach(shown) { entry in
                        fileRow(name: entry.name, meta: entry.meta,
                                isDirectory: entry.isDirectory,
                                isVideo: entry.isVideo, isSRT: entry.isSRT) {
                            openNASEntry(entry)
                        }
                    }
                }
            }
        }
    }

    private func emptyFilesHint(_ text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "folder").font(.title2).foregroundStyle(.secondary)
            Text(text).font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 28)
    }

    private func fileRow(name: String, meta: String, isDirectory: Bool,
                         isVideo: Bool, isSRT: Bool,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isDirectory ? "folder.fill"
                      : isVideo ? "film" : isSRT ? "doc.text" : "doc")
                    .font(.system(size: 17))
                    .foregroundStyle(isDirectory ? Color.orange
                                     : isVideo ? SublyTheme.accent
                                     : SublyTheme.ready)
                    .frame(width: 40, height: 40)
                    .background((isDirectory ? Color.orange
                                 : isVideo ? SublyTheme.accent
                                 : SublyTheme.ready).opacity(0.13),
                                in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline).foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(meta).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if isVideo {
                    Image(systemName: "play.fill")
                        .font(.footnote).foregroundStyle(SublyTheme.accent)
                } else if isSRT {
                    Text("设对照").font(.caption.weight(.medium))
                        .foregroundStyle(SublyTheme.ready)
                }
            }
            .padding(12)
            .background(SublyTheme.surfaceCard,
                        in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.primary.opacity(0.07),
                              lineWidth: SublyTheme.hairlineWidth))
        }
        .buttonStyle(.plain)
    }

    private var sandboxSection: some View {
        SectionCard(title: "沙盒目录",
                    footer: "导入的视频存 Documents/Videos；下载的 IPA 在 Documents/Updates。模型目录删除需二次确认。") {
            ForEach(Array(sandboxRoots.enumerated()), id: \.element.name) { index, root in
                SettingsCardRow(isLast: index == sandboxRoots.count - 1) {
                    NavigationLink {
                        DirectoryView(title: root.name, directory: root.url,
                                      onPlay: { url in
                                          play(url.absoluteString, source: "本地文件")
                                          showFullscreen = true
                                      },
                                      onShare: { shareItem = ShareItem(url: $0) })
                    } label: {
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(SublyTheme.accent)
                            Text(root.name).foregroundStyle(.primary)
                            Spacer()
                            DirSizeText(url: root.url)
                            Image(systemName: "chevron.right")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: NAS 操作

    private func loadNAS() async {
        guard let mount = activeMount else { return }
        nasLoading = true
        nasError = nil
        defer { nasLoading = false }
        do {
            switch mount.proto {
            case .webdav:
                let path = nasPath == "/"
                    ? (mount.share.hasPrefix("/") ? mount.share : "/" + mount.share)
                    : nasPath
                nasEntries = try await WebDAVClient.list(mount, path: path)
            case .smb:
                nasEntries = try await SMBClient.shared.list(mount, path: nasPath)
            }
        } catch {
            nasEntries = []
            nasError = error.localizedDescription
        }
    }

    private func openNASEntry(_ entry: NASEntry) {
        guard let mount = activeMount else { return }
        if entry.isDirectory {
            nasPath = entry.path
            Task { await loadNAS() }
            return
        }
        if entry.isSRT {
            Task { await setNASSRTReference(mount: mount, entry: entry) }
            return
        }
        guard entry.isVideo else {
            nasError = "暂不支持播放此文件类型"
            return
        }
        switch mount.proto {
        case .webdav:
            guard let url = WebDAVClient.fileURL(mount, path: entry.path) else {
                nasError = "WebDAV 文件地址无效"
                return
            }
            play(url.absoluteString, headers: WebDAVClient.authHeaders(mount),
                 source: "WebDAV NAS")
            showFullscreen = true
        case .smb:
            Task {
                do {
                    let manager = try await SMBClient.shared.manager(for: mount)
                    let loader = SMBResourceLoader(manager: manager,
                                                   path: entry.path,
                                                   size: entry.size)
                    let asset = loader.makeAsset(fileName: entry.name)
                    coordinator.setMedia(title: entry.name, source: "SMB NAS")
                    vm.loadSMB(asset: asset, loader: loader,
                               displayURL: "smb://\(mount.host)\(entry.path)")
                    showFullscreen = true
                } catch {
                    nasError = error.localizedDescription
                }
            }
        }
    }

    private func setLocalSRTReference(_ url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            nasError = "SRT 读取失败"
            return
        }
        reference.translated = SRTParser.parse(text)
        reference.status = "已加载本地参考 SRT：\(url.lastPathComponent)（\(reference.translated.count) 条）"
        debugMode = true
    }

    private func setNASSRTReference(mount: StorageMount, entry: NASEntry) async {
        do {
            let data: Data
            switch mount.proto {
            case .webdav:
                guard let url = WebDAVClient.fileURL(mount, path: entry.path)
                else { throw NASError.message("WebDAV 文件地址无效") }
                var req = URLRequest(url: url, timeoutInterval: 20)
                for (k, v) in WebDAVClient.authHeaders(mount) {
                    req.setValue(v, forHTTPHeaderField: k)
                }
                let (d, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                guard code == 200 else {
                    throw NASError.message("SRT 下载失败（HTTP \(code)）")
                }
                data = d
            case .smb:
                let manager = try await SMBClient.shared.manager(for: mount)
                data = try await manager.contents(atPath: entry.path)
            }
            reference.translated = SRTParser.parse(String(decoding: data, as: UTF8.self))
            reference.status = "已加载 NAS 参考 SRT：\(entry.name)（\(reference.translated.count) 条）"
            debugMode = true
        } catch {
            nasError = error.localizedDescription
        }
    }

    // MARK: 挂载 / 导入 Sheet

    struct MountForm {
        var name = ""
        var proto: StorageProtocol = .smb
        var host = ""
        var port = "445"
        var share = "/Media"
        var username = ""
        var password = ""
        init() {}
        init(mount: StorageMount) {
            name = mount.name; proto = mount.proto; host = mount.host
            port = mount.port; share = mount.share; username = mount.username
        }
    }

    private var mountSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Picker("协议", selection: $mountForm.proto) {
                        ForEach(StorageProtocol.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: mountForm.proto) { _, proto in
                        if mountForm.port == "445" || mountForm.port == "5244"
                            || mountForm.port.isEmpty {
                            mountForm.port = proto.defaultPort
                        }
                    }
                    SectionCard(footer: mountForm.proto == .smb
                        ? "共享目录路径第一段为共享名，如 /Anime_RAW 或 /Media/动画。密码只存本机 Keychain。"
                        : "主机可填 https://dav.example.com，共享目录如 /dav/动画。密码只存本机 Keychain，播放走 Basic 鉴权。") {
                        SettingsCardRow {
                            TextField("存储备注名，如 群晖 DS923+", text: $mountForm.name)
                        }
                        SettingsCardRow {
                            TextField(mountForm.proto == .smb
                                      ? "主机 IP 或域名，如 192.168.1.102"
                                      : "主机，如 https://dav.example.com",
                                      text: $mountForm.host)
                                .autocapitalization(.none).autocorrectionDisabled()
                                .keyboardType(.URL)
                        }
                        SettingsCardRow {
                            HStack {
                                Text("端口").foregroundStyle(.secondary)
                                Spacer()
                                TextField(mountForm.proto.defaultPort,
                                          text: $mountForm.port)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 90)
                            }
                        }
                        SettingsCardRow {
                            TextField("共享目录路径，如 /Anime_RAW",
                                      text: $mountForm.share)
                                .autocapitalization(.none).autocorrectionDisabled()
                        }
                        SettingsCardRow {
                            TextField("账号（留空为匿名/访客）",
                                      text: $mountForm.username)
                                .autocapitalization(.none).autocorrectionDisabled()
                        }
                        SettingsCardRow(isLast: true) {
                            SecureField(editingMount == nil ? "密码"
                                        : "密码（留空保持不变）",
                                        text: $mountForm.password)
                        }
                    }
                    if let mountFormError {
                        Text(mountFormError).font(.footnote).foregroundStyle(.red)
                    }
                    Button {
                        saveMount()
                    } label: {
                        Text(mountSaving ? "连接测试中…" : "连接并保存挂载")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(mountSaving)
                }
                .padding(16)
            }
            .background(SublyTheme.canvas)
            .navigationTitle(editingMount == nil ? "挂载 NAS / SMB / WebDAV" : "编辑网络存储")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showMountSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func saveMount() {
        let name = mountForm.name.trimmingCharacters(in: .whitespaces)
        let host = mountForm.host.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !host.isEmpty else {
            mountFormError = "请填写备注名和主机"
            return
        }
        var mount = editingMount ?? StorageMount(name: name, proto: mountForm.proto,
                                                 host: host, port: mountForm.port,
                                                 share: mountForm.share,
                                                 username: mountForm.username)
        mount.name = name; mount.proto = mountForm.proto; mount.host = host
        mount.port = mountForm.port.trimmingCharacters(in: .whitespaces)
        mount.share = mountForm.share.trimmingCharacters(in: .whitespaces)
        if mount.share.isEmpty { mount.share = "/" }
        mount.username = mountForm.username.trimmingCharacters(in: .whitespaces)
        if !mountForm.password.isEmpty || editingMount == nil {
            NASKeychain.save(mount.id, mountForm.password)
        }
        SMBClient.shared.invalidate(mount.id)
        mountSaving = true
        mountFormError = nil
        Task {
            // 保存前真实连接测试：列根目录，失败不保存并显示原因
            do {
                switch mount.proto {
                case .webdav:
                    let path = mount.share.hasPrefix("/")
                        ? mount.share : "/" + mount.share
                    _ = try await WebDAVClient.list(mount, path: path)
                case .smb:
                    _ = try await SMBClient.shared.list(mount, path: "/")
                }
                var list = mounts
                if let idx = list.firstIndex(where: { $0.id == mount.id }) {
                    list[idx] = mount
                } else {
                    list.append(mount)
                }
                saveMounts(list)
                activeMountId = mount.id
                nasPath = "/"
                showMountSheet = false
                await loadNAS()
            } catch {
                mountFormError = error.localizedDescription
            }
            mountSaving = false
        }
    }

    private var importSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    Button {
                        showImportSheet = false
                        showFileImporter = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder")
                                .foregroundStyle(SublyTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("从“文件”App 导入").foregroundStyle(.primary)
                                Text("支持 MP4 / MKV / MOV 与 SRT 字幕")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(14)
                        .background(SublyTheme.surfaceCard,
                                    in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                    SectionCard(title: "直链 URL 全屏播放") {
                        SettingsCardRow(isLast: true) {
                            HStack(spacing: 8) {
                                TextField("https://example.com/video.m3u8",
                                          text: $importDirectURL)
                                    .autocapitalization(.none)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                                Button("播放") {
                                    let url = importDirectURL
                                        .trimmingCharacters(in: .whitespaces)
                                    guard !url.isEmpty else { return }
                                    showImportSheet = false
                                    play(url)
                                    showFullscreen = true
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(SublyTheme.canvas)
            .navigationTitle("导入与直链播放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showImportSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - 设置

    /// 实时字幕预览（原型设置页）：按当前字号/透明度/位置/模式渲染样例
    private var filteredModels: [WhisperModel] {
        WhisperModel.allCases.filter { model in
            switch modelFilter {
            case "已下载": return (captions.modelSizes[model] ?? 0) > 0
            case "日语专用":
                return model.label.contains("日语") || model.label.contains("Haas")
                    || model.label.contains("kotoba") || model.label.contains("Zipformer")
            case "流式": return model.label.contains("流式")
            default: return true
            }
        }
    }

    private var captionPreviewCard: some View {
        SectionCard(title: "实时字幕预览") {
            SettingsCardRow(isLast: true) {
                ZStack(alignment: position == .bottom ? .bottom : .top) {
                    LinearGradient(colors: [Color(red: 0.08, green: 0.09, blue: 0.22),
                                            Color(red: 0.16, green: 0.12, blue: 0.38),
                                            Color.black],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    VStack {
                        HStack(spacing: 5) {
                            Circle().fill(SublyTheme.ready).frame(width: 6, height: 6)
                            Text("实时字幕预览 · \(String(format: "%+.2gs", captionDelay))")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(10)
                    VStack(spacing: 1) {
                        if displayMode != .chineseOnly {
                            Text("ねえ、この街の夜ってこんなに静かだったっけ。")
                                .font(.system(size: max(fontSize - 4, 11)))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        if displayMode != .originalOnly {
                            Text("我说，这座城市的夜晚原来这么安静的吗。")
                                .font(.system(size: fontSize, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.black.opacity(captionOpacity),
                                in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 14)
                    .padding(position == .bottom ? .bottom : .top, 14)
                }
                .frame(height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.white.opacity(0.12),
                                  lineWidth: SublyTheme.hairlineWidth))
            }
        }
    }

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
                    captionPreviewCard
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
                                Text("90 秒").tag(90.0)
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
                                           in: 3...15, step: 0.5)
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
                                Text("3 句").tag(3)
                            }
                            .pickerStyle(.menu).frame(maxWidth: .infinity)
                        }
                        SettingsCardRow {
                            HStack { Text("字号").frame(width: 72, alignment: .leading); Slider(value: $fontSize, in: 12...32, step: 1)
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
                                Slider(value: $captionDelay, in: -5...5, step: 0.25)
                                Text(String(format: "%+.2gs", captionDelay)).monospacedDigit()
                                Button("归零") { captionDelay = 0 }.font(.footnote) }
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
                        SettingsCardRow {
                            HStack(spacing: 6) {
                                ForEach(["全部", "已下载", "日语专用", "流式"], id: \.self) { tag in
                                    Button { modelFilter = tag } label: {
                                        Text(tag).font(.caption.weight(.medium))
                                            .padding(.horizontal, 9).padding(.vertical, 4)
                                            .background(modelFilter == tag
                                                        ? SublyTheme.accent
                                                        : Color.primary.opacity(0.06),
                                                        in: Capsule())
                                            .foregroundStyle(modelFilter == tag
                                                             ? Color.white : Color.secondary)
                                    }
                                }
                                Spacer()
                                Text("已装 \(captions.modelSizes.values.filter { $0 > 0 }.count) 个 · \(String(format: "%.2f", Double(captions.modelSizes.values.reduce(0, +)) / 1_000_000_000)) GB")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(Array(filteredModels.enumerated()),
                                id: \.element.id) { index, model in
                            SettingsCardRow(
                                isLast: index == filteredModels.count - 1) {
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

    private func play(_ raw: String, headers: [String: String] = [:],
                      source: String = "直链") {
        let url = raw.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }
        if let u = URL(string: url) {
            let file = u.lastPathComponent.removingPercentEncoding ?? u.lastPathComponent
            coordinator.setMedia(
                title: file.isEmpty ? (u.host ?? url) : file, source: source)
        }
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

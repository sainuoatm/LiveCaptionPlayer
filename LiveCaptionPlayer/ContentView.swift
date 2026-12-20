import SwiftUI
import Translation

struct ContentView: View {
    @StateObject private var vm = PlayerViewModel()
    @StateObject private var captions = CaptionEngine()
    @State private var urlText = ""
    @State private var history: [String] = UserDefaults.standard.stringArray(forKey: "urlHistory") ?? []
    @AppStorage("model") private var modelRaw = WhisperModel.small.rawValue
    @AppStorage("language") private var languageRaw = CaptionLanguage.japanese.rawValue
    @AppStorage("displayMode") private var displayModeRaw = CaptionDisplayMode.bilingual.rawValue
    @AppStorage("captionsOn") private var captionsOn = true
    @AppStorage("fontSize") private var fontSize = 20.0
    @AppStorage("downloadEndpoint") private var endpointRaw = DownloadEndpoint.mirror.rawValue
    @State private var showSettings = false
    @State private var scrubbing = false
    @State private var scrubValue = 0.0

    private var displayMode: CaptionDisplayMode {
        CaptionDisplayMode(rawValue: displayModeRaw) ?? .bilingual
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                ZStack(alignment: .bottom) {
                    PlayerLayerView(player: vm.player)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .background(Color.black)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    if captionsOn, !captions.lines.isEmpty {
                        VStack(spacing: 2) {
                            ForEach(captions.lines) { line in
                                VStack(spacing: 1) {
                                    if displayMode != .chineseOnly || line.translated == nil {
                                        Text(line.original)
                                            .font(.system(size: max(fontSize - 5, 12)))
                                            .foregroundStyle(.white.opacity(0.85))
                                    }
                                    if displayMode != .originalOnly, let translated = line.translated {
                                        Text(translated)
                                            .font(.system(size: fontSize, weight: .semibold))
                                            .foregroundStyle(.white)
                                    }
                                }
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 10).padding(.vertical, 3)
                                .background(Color.black.opacity(0.65))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                        }
                        .padding(.bottom, 10).padding(.horizontal, 8)
                    }
                }

                HStack {
                    Button { vm.togglePlay() } label: {
                        Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill").font(.title2)
                    }
                    Text(format(scrubbing ? scrubValue : vm.currentTime)).font(.caption.monospacedDigit())
                    Slider(value: Binding(
                        get: { scrubbing ? scrubValue : vm.currentTime },
                        set: { scrubValue = $0 }
                    ), in: 0...max(vm.duration, 1)) { editing in
                        scrubbing = editing
                        if !editing { vm.seek(to: scrubValue) }
                    }
                    Text(format(vm.duration)).font(.caption.monospacedDigit())
                    Menu("\(vm.rate, specifier: "%.2g")x") {
                        ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                            Button("\(r, specifier: "%.2g")x") { vm.setRate(r) }
                        }
                    }
                }

                HStack {
                    TextField("粘贴视频直链（mp4 / m3u8）", text: $urlText)
                        .textFieldStyle(.roundedBorder)
                        .autocapitalization(.none).autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button("播放") { play(urlText) }.buttonStyle(.borderedProminent)
                }

                if let error = vm.errorMessage {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
                modelStatusView

                if !history.isEmpty {
                    List {
                        Section("历史记录") {
                            ForEach(history, id: \.self) { item in
                                Button(item) { urlText = item; play(item) }
                                    .lineLimit(1).font(.footnote)
                            }
                            .onDelete { idx in
                                history.remove(atOffsets: idx)
                                UserDefaults.standard.set(history, forKey: "urlHistory")
                            }
                        }
                    }
                    .listStyle(.plain)
                }
                Spacer()
            }
            .padding()
            .navigationTitle("实时字幕播放器")
            .toolbar {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
            .onChange(of: captionsOn) { _, _ in applySettings() }
            .translationTask(
                source: Locale.Language(identifier: "ja"),
                target: Locale.Language(identifier: "zh-Hans")
            ) { session in
                // 首次会提示下载日→中语言包，之后离线翻译
                try? await session.prepareTranslation()
                while !Task.isCancelled {
                    let pending = captions.lines.filter { $0.translated == nil }
                    for line in pending {
                        if let response = try? await session.translate(line.original),
                           let idx = captions.lines.firstIndex(where: { $0.id == line.id }) {
                            captions.lines[idx].translated = response.targetText
                        }
                    }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            .sheet(isPresented: $showSettings) { settings }
            .onAppear {
                vm.captions = captions
                applySettings()
                retryModel()
            }
        }
    }

    private var settings: some View {
        NavigationStack {
            Form {
                Section("字幕") {
                    Toggle("显示字幕", isOn: $captionsOn)
                    HStack { Text("字号"); Slider(value: $fontSize, in: 14...34, step: 1)
                        Text("\(Int(fontSize))").monospacedDigit() }
                    Picker("识别语言", selection: $languageRaw) {
                        ForEach(CaptionLanguage.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    Picker("字幕显示", selection: $displayModeRaw) {
                        ForEach(CaptionDisplayMode.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                }
                Section("模型（切换后重新下载/加载）") {
                    Picker("Whisper 模型", selection: $modelRaw) {
                        ForEach(WhisperModel.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Picker("下载源", selection: $endpointRaw) {
                        ForEach(DownloadEndpoint.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    modelStatusView
                }
            }
            .navigationTitle("设置")
            .toolbar { Button("完成") { showSettings = false; applySettings()
                retryModel() } }
        }
    }

    @ViewBuilder
    private var modelStatusView: some View {
        switch captions.modelState {
        case .idle:
            HStack {
                Text("模型未下载").font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("下载模型") { retryModel(force: true) }.font(.footnote)
            }
        case .downloading(let fraction, let done, let total):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: fraction)
                Text(total > 0
                     ? "正在下载模型 \(Int(fraction * 100))%（\(mb(done))/\(mb(total)) MB）"
                     : "正在连接下载服务器…")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载模型…").font(.footnote).foregroundStyle(.secondary)
            }
        case .ready:
            Text("模型就绪").font(.footnote).foregroundStyle(.secondary)
        case .failed(let message, let detail):
            VStack(alignment: .leading, spacing: 6) {
                Text(message).font(.footnote).foregroundStyle(.red)
                Button("重试下载") { retryModel(force: true) }
                    .buttonStyle(.borderedProminent).font(.footnote)
                DisclosureGroup("错误详情") {
                    Text(detail).font(.caption2).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }.font(.footnote)
            }
        }
    }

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
    }

    private func play(_ raw: String) {
        let url = raw.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }
        vm.load(urlString: url)
        history.removeAll { $0 == url }
        history.insert(url, at: 0)
        history = Array(history.prefix(20))
        UserDefaults.standard.set(history, forKey: "urlHistory")
    }

    private func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

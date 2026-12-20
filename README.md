# 实时字幕播放器（LiveCaptionPlayer）

自制 iOS 播放器：播放视频直链的同时，用本地 Whisper 模型（WhisperKit / CoreML，跑在神经引擎上）实时识别**日语原文**，再用 Apple Translation framework 本地译成中文，双语字幕显示（不用 Whisper 的 translate 任务，它只能译成英文）。无需会员、无需上传音频。

## 功能

- 输入 mp4 / m3u8 直链播放：播放/暂停、进度条拖动、0.5–2x 倍速
- 本地实时字幕：视频底部显示最近两行，字幕开关、字号可调
- 识别语言：日语（默认，译中文）/ 中文 / 英文 / 自动
- 字幕显示：双语（上行日语小字、下行中文大字）/ 仅中文 / 仅原文
- 模型可选：tiny（约75MB）/ base（约145MB）/ small（约465MB，中文较好，默认）
- 历史 URL 记录（本地保存，最多 20 条）

## 架构

```
AVPlayer ──音频──> MTAudioProcessingTap（抓 PCM）
                        │ 下混单声道 + 重采样 16kHz Float32
                        ▼
                   CaptionEngine：4 秒窗口 + 0.8 秒重叠，能量 VAD 跳过静音段
                        │
                        ▼
                   WhisperKit transcribe（日语原文）→ Apple Translation 日→中 → 双语字幕（保留最近两行）
```

- `AudioTap.swift`：MTAudioProcessingTap 挂在 `AVPlayerItem.audioMix` 上捕获音频
- `CaptionEngine.swift`：缓冲、切分、WhisperKit 推理
- `PlayerViewModel.swift` / `ContentView.swift`：播放器与 SwiftUI 界面
- 工程由 XcodeGen 生成（`project.yml`），deployment target iOS 17.4（Translation framework 要求），WhisperKit 通过 Swift Package 引入

## 构建与安装（SideStore）

### 方式一：GitHub Actions（推荐，无需 Mac 编译）

1. 把本目录推到 GitHub 仓库
2. Actions 页手动运行 `Build unsigned IPA`（或 push 到 main 自动跑）
3. 下载 artifact 里的 `LiveCaptionPlayer-unsigned.ipa`
4. 传到 iPhone，用 SideStore 打开该 ipa 签名安装（免费 Apple ID 签名 7 天有效，SideStore 可自动续签）

### 方式二：本地 Mac Xcode

```bash
brew install xcodegen
cd LiveCaptionPlayer
xcodegen generate
open LiveCaptionPlayer.xcodeproj
```

在 Xcode 里选自己的 Team 签名，连 iPhone 直接 Run；或 Archive 后导出 ipa 再用 SideStore 装。

## 模型下载

首次启动（及切换模型时）会联网从 Hugging Face 下载对应 Whisper CoreML 模型并缓存到 App 沙盒，之后离线可用。small 约 465MB，建议 Wi-Fi 下首次打开。界面上会显示「正在下载/加载模型… / 模型就绪」。

## 直链用法（含 Emby）

- 普通直链：粘贴 mp4/m3u8 地址即可
- Emby：可用带 api_key 的直链，例如
  `http://你的Emby地址:8096/Videos/{ItemId}/stream.mp4?api_key={你的ApiKey}&Static=true`
  （ItemId 和 ApiKey 在 Emby 后台获取；注意 api_key 不要分享给别人）
- WebDAV：多数 WebDAV 服务可直接用文件 URL（带账号密码的 URL 形式 `https://user:pass@host/path.mp4` AVPlayer 支持有限，优先用无鉴权直链或 Emby 直链）

## 日→中语言包

首次打开 App 时，系统会弹窗提示下载日语→简体中文翻译语言包（与系统「翻译」App 共用，约几十 MB），点下载后即可离线翻译；也可以提前在系统「翻译」App → 已下载语言里先下好。翻译在本地完成，不上传文本。

效果预期：日常对话、综艺、剧集台词翻译基本通顺；专有名词、俚语、省略主语的句子偶有偏差，配合上行日语原文看更准。识别+翻译总延迟约 2–5 秒。

## 已知限制

- DRM 加密视频（Netflix、Apple TV+ 等）无法播放，更无法抓音频
- 字幕延迟约 1–4 秒（4 秒窗口 + 推理时间），small 模型延迟略高；嫌慢可换 base/tiny
- 持续推理耗电明显，长视频建议插电；发热时系统可能降频导致字幕变慢
- 识别准确率受背景音乐、多人重叠说话、口音影响；中文推荐 small 模型
- 倍速播放时音频同步变速，识别质量会下降
- 本工程在 Linux 上编写、未在本机编译验证；首次 CI 构建如有报错，把日志发回即可修

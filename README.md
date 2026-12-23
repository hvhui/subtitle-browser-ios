# Curtain（iPhone 侧载版）

Curtain 是带实时翻译字幕的浏览器：在内置浏览器里打开日语/英语影片链接，戴耳机看，自动出中文翻译字幕叠在画面下方。

- 不用屏幕共享，不用外放，不用麦克风听声音，不用注册账号，免费。
- 字幕样式按已确认的原型：字号 12–48px 滑杆细调（带 −/＋ 和 px 显示）、背景贴着文字且不透明度 0–100% 可调（默认 55%）、没有左上角/右上角提示、可切只要中文/双语/只要原文、字幕快慢延迟可调。

> 显示名是 **Curtain**；工程内部 target / scheme / IPA 文件名仍为 `SubtitleBrowser`，Bundle ID 仍为 `com.cenjianing.subtitlebrowser`，避免改名影响签名和云端构建。界面按苹果官方 HIG《Materials》与《Applying Liquid Glass to custom views》：液态玻璃只用在浮于内容之上的导航/控制层、克制使用——底部 Safari 式悬浮地址/工具栏（regular 变体 + interactive，GlassEffectContainer 包裹，胶囊/圆形同心形状）和设置页的控制按钮；不用 clear 变体。内容层（网页、起始页、字幕）不用玻璃，起始页用标准材质与系统颜色，字幕文字背景仍是可调不透明度的实色（默认 55%）保证看得清。按钮点击区至少 44pt，文字用 Dynamic Type 文本样式，深色模式自动。

## 原理

1. 内置浏览器（WKWebView）打开影片页面，正常播放。
2. 注入脚本找页面里的 `<video>` 和 `.m3u8` 视频流地址，报给原生层。
3. 原生层下载即将播放的 HLS 分片，提取音频，用苹果本机语音识别（日语 ja-JP / 英语 en-US 可选）转文字。
4. 用苹果翻译框架翻成简体中文，按分片时间轴叠加显示，可用延迟校准对齐。

## 拿到 IPA 并用自己的证书签名（主路径）

这个工程交付的是**未签名 IPA**，你用自己的证书签名后安装，不受免费账号 7 天过期限制（有效期跟你的证书走）。

### 方法一：GitHub Actions 云端构建（不用 Mac）

1. 把本目录推到你的 GitHub 仓库（私有仓库也可以）。
2. 打开仓库的 **Actions** 页，选 **Build unsigned IPA**，点 **Run workflow**（推到 main 分支也会自动跑）。构建机需要带 Xcode 26 的 macOS runner（workflow 里已自动选 Xcode_26）。
3. 跑完后在该次运行的 **Artifacts** 里下载 `SubtitleBrowser-unsigned-ipa`，解压得到 `SubtitleBrowser-unsigned.ipa`。
4. 用你自己的证书给这个 IPA 签名（你平时用的签名工具即可，Bundle ID 是 `com.cenjianing.subtitlebrowser`，签名时按你的证书/描述文件要求改也可以）。
5. 签好后用你平时的方式安装到 iPhone。**需要 iOS 26.0 以上**（用了液态玻璃 API，部署目标已升到 26.0；你的 26.3 没问题，iOS 25 及以下的设备装不了）。签名方式不变，仍用你自己的证书；注意描述文件/证书要允许这个 Bundle ID，且构建需要 Xcode 26（GitHub Actions 已加选 Xcode 26 的步骤）。

### 方法二：有 Mac 时本地构建

```sh
brew install xcodegen
xcodegen generate
open SubtitleBrowser.xcodeproj
```

在 Xcode 里选你的签名团队/证书，直接 Run 到手机，或 Archive 后导出 IPA 再签名。

### 没有证书时（备选）

也可以用 AltStore / SideStore / Sideloadly 用自己的 Apple ID 侧载未签名 IPA：免费账号签名 7 天过期、最多同时装 3 个侧载 App，到期要重新签；装完若提示不受信任，去「设置 → 通用 → VPN 与设备管理」里信任开发者。你有证书的话不用走这条。

## 使用

1. 打开 App，把影片链接粘到顶部地址栏，点「打开」。
2. 在页面里点播放（戴耳机正常听）。
3. 第一次会弹语音识别权限，允许。翻译语言包没下时系统会提示下载，下载完才有中文；没下载好之前先显示原文。
4. 字幕一般在播放后几秒到十几秒开始出。点右下角字号图标调字号、背景透明度、双语、延迟；点信息图标看当前状态（有没有检测到视频流、识别到哪了）。

## 已知限制（说实话）

- **还没在真机上验证过。** 这个工程是在没有 Mac/Xcode 的环境里写的，代码按苹果公开 API 写、尽量保证能编译，但第一次构建如果有编译错误，把 Actions 的报错日志发回来修。
- **不是每个站都能出字幕。** 只有页面暴露 `.m3u8` 流、且 CDN 允许 App 直接下载分片时才行。Cloudflare 验证、DRM 加密、流地址带一次性 token 绑定浏览器会话的站，可能检测不到流或下载分片被拒（状态里会写原因）。
- **有延迟。** 字幕要等分片下载+识别+翻译，通常比原声晚几秒到一个分片时长；提前下载后面的分片能减小，但做不到零延迟。延迟校准可以微调对齐。
- **识别和翻译质量看苹果本机模型。** 日语口语、背景音乐、多人同时说话时识别会出错；翻译是苹果翻译框架的水平，语言包要先下载。
- **音频提取可能失败。** 有些站的 TS 分片 AVFoundation 读不了，那一段字幕会跳过。
- 长时间播放会持续下载分片做识别，耗电和流量都比单纯看视频多；识别用的是最低画质分片，尽量省流量。

## 工程结构

```
project.yml                  XcodeGen 工程定义（Bundle ID、权限、部署版本）
.github/workflows/build-ios.yml  GitHub Actions：构建未签名 IPA
SubtitleBrowser/
  SubtitleBrowserApp.swift   App 入口
  ContentView.swift          地址栏 + 浏览器 + 字幕叠加 + 底部栏
  BrowserView.swift          WKWebView + 注入脚本（找 video / m3u8）
  BrowserModel.swift         导航状态、JS 消息处理
  SubtitleEngine.swift       HLS 分片下载、音频提取、语音识别、字幕队列
  TranslationService.swift   苹果翻译框架封装（不可用时降级显示原文）
  SettingsView.swift         字号/透明度/双语/延迟/语言设置
  Models.swift               数据模型
```

无第三方依赖。部署目标 iOS 26.0（Liquid Glass 界面），构建需要 Xcode 26 SDK。

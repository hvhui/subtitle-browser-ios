# Curtain（iPhone 侧载版）

Curtain 是带实时翻译字幕的浏览器：在内置浏览器里打开日语/英语影片链接，戴耳机看，自动出中文翻译字幕叠在画面下方。

- 不用屏幕共享，不用外放，不用麦克风听声音，免费。默认本机识别不用注册账号；云端引擎可选，需要自己的 Worker/Key。
- 字幕样式按已确认的原型：字号 12–48px 滑杆细调（带 −/＋ 和 px 显示）、背景贴着文字且不透明度 0–100% 可调（默认 55%）、没有左上角/右上角提示、可切只要中文/双语/只要原文、字幕快慢延迟可调。

> 显示名是 **Curtain**；工程内部 target / scheme / IPA 文件名仍为 `SubtitleBrowser`，Bundle ID 仍为 `com.cenjianing.subtitlebrowser`，避免改名影响签名和云端构建。界面按苹果官方 HIG《Materials》与《Applying Liquid Glass to custom views》：液态玻璃只用在浮于内容之上的导航/控制层、克制使用——底部 Safari 式悬浮地址/工具栏（regular 变体 + interactive，GlassEffectContainer 包裹，胶囊/圆形同心形状）和设置页的控制按钮；不用 clear 变体。内容层（网页、起始页、字幕）不用玻璃，起始页用标准材质与系统颜色，字幕文字背景仍是可调不透明度的实色（默认 55%）保证看得清。按钮点击区至少 44pt，文字用 Dynamic Type 文本样式，深色模式自动。

## 原理

1. 内置浏览器（WKWebView）打开影片页面，正常播放。
2. 注入脚本找页面里的 `<video>` 和 `.m3u8` 视频流地址，报给原生层。
3. 原生层下载即将播放的 HLS 分片，提取音频，用选定的识别引擎转文字（见下）。
4. 用苹果翻译框架翻成简体中文，按分片时间轴叠加显示，可用延迟校准对齐。

## 识别引擎（设置里可切换，默认 Whisper 日语）

- **Whisper 日语（最好，默认）**：日语专用 kotoba-whisper-v2.2（由 Whisper large-v3 日语蒸馏，Apache-2.0），CoreML 版来自 Hugging Face `yslinear/kotoba-whisper-v2.2-coreml`，经 WhisperKit（Argmax，MIT）在本机神经引擎运行。第一次用要下载模型（较大，可能上 GB 级，建议 Wi-Fi；设置页有下载进度），之后缓存在本机、离线识别。下载或识别失败会自动退回苹果系统识别，不会没字幕。
- **Whisper large-v3-turbo**：Argmax 压缩版 `large-v3-v20240930_626MB`（约 626MB，官方推荐的最高准确率档），日语英语都能识别，同样首次下载后缓存。
- **云端 Cloudflare Whisper**：音频片段上传到你自己的 Cloudflare Worker，用 Workers AI 的 `@cf/openai/whisper-large-v3-turbo` 识别。不用下载模型、手机不发热；免费额度约每天 10,000 neurons（该模型约 46.63 neurons/音频分钟，约 3.5 小时/天），用完自动退回苹果识别。部署：把 `cloudflare-worker/worker.js` 粘到一个新 Worker，给它加 Workers AI 绑定（变量名 `AI`）和一个长随机密钥变量 `WORKER_TOKEN`，然后在 App 设置里选这个引擎、填 Worker 地址和同一个令牌（令牌存钥匙串）。接口约定：App 以 POST 原始音频字节调用，带 `Authorization: Bearer <令牌>` 和 `X-Language: ja`，Worker 返回 JSON `{"text": "..."}`（App 也能读 Workers AI 风格的 `{"result": {"text": ...}}`）。
- **云端 Groq Whisper**：音频片段上传 Groq 的 `whisper-large-v3`（OpenAI 兼容接口），速度快。需要自己的 Groq API Key，在设置里填、存钥匙串，不写进工程。免费额度有限（次数和音频时长都有限），到限自动退回苹果识别。
- **苹果系统识别（快）**：不用下载、速度最快，日语准确率不如 Whisper。

选云端引擎时音频片段会离开手机上传到对应服务；选 Whisper/苹果时识别全在本机。工程里没有硬编码任何 Key、令牌或 Worker 地址。

翻译始终用苹果翻译框架翻成简体中文，默认只显示中文（可切双语/只要原文）。选择会记住。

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

1. 打开 App，把影片链接粘到底部地址栏回车。地址栏和 Safari 一样：完整链接、裸域名（如 example.com）直接打开，输入文字会用所选搜索引擎搜索（默认必应，可在设置或地址栏页面菜单（滑杆图标）里换百度/Google/DuckDuckGo/搜狗）。打不开会显示错误原因和「重新载入」。
2. 在页面里点播放（戴耳机正常听）。
3. 第一次会弹语音识别权限，允许。翻译语言包没下时系统会提示下载，下载完才有中文；没下载好之前先显示原文。
4. 字幕一般在播放后几秒到十几秒开始出。点字幕图标调字号、背景透明度、双语、延迟和识别引擎，设置页底部能看当前状态。

## 标签页 / 无痕 / 书签（仿 Safari）

- **网页引擎**：WKWebView，就是 Safari 用的 WebKit 引擎；User-Agent 已更新为 iPhone iOS 26 Safari，减少被站点机器人检测拦下的情况。
- **标签页**：底部右下角标签按钮（带数量）打开卡片总览，每张卡有页面快照、标题和域名，点卡片切换、点 × 关闭、右上角 + 新建。每个标签页有自己独立的网页，切换不丢页面；字幕只跟当前标签页走，切换时字幕引擎会重置并重新检测流。
- **无痕模式**：标签总览底部切到「无痕」再点 +，新建无痕标签页。无痕页用非持久化网站数据存储（Cookie/缓存只在内存、关标签即清除），不记历史记录，界面变深色、起始页有隐私说明。
- **书签与历史**：底部书本按钮打开书签/历史。当前页面可加入书签（持久保存），起始页显示「个人收藏」网格和最近浏览；历史记录可打开、可一键清除（无痕页不记录）。
- **地址栏**：网址（锁+域名）居中显示，和 Safari 一样；点地址栏编辑时上方出补全列表——刚打开显示最近浏览和书签，输入时匹配书签/历史，并给出「打开网址」和所选搜索引擎的搜索建议，点一条直接打开。
- **搜索引擎**：必应（默认）/百度/Google/DuckDuckGo/搜狗，在字幕设置页「浏览器」一节或地址栏左侧页面菜单（滑杆图标）里选，选择会记住。
- **手机版/电脑版网站**：地址栏左侧页面菜单（滑杆图标）切换（或长按地址栏）。电脑版用 Mac Safari 标识+桌面内容模式并重新载入，手机版用 iPhone Safari 标识；每个标签页独立，选择同时记为新标签页默认值（设置页也可改默认值）。电脑版时地址栏域名旁有电脑小图标。
- **防强制跳 App**：网站自动或点按钮跳转 `bilibili://`、`intent://`、`itms-apps://` 等 App 链接会被拦截，留在网页版（状态里会提示）；正常网页跳转、登录流程不受影响。

## 已知限制（说实话）

- **还没在真机上验证过。** 这个工程是在没有 Mac/Xcode 的环境里写的，代码按苹果公开 API 写、尽量保证能编译，但第一次构建如果有编译错误，把 Actions 的报错日志发回来修。
- **不是每个站都能出字幕。** 只有页面暴露 `.m3u8` 流、且 CDN 允许 App 直接下载分片时才行。Cloudflare 验证、DRM 加密、流地址带一次性 token 绑定浏览器会话的站，可能检测不到流或下载分片被拒（状态里会写原因）。
- **有延迟。** 字幕要等分片下载+识别+翻译，通常比原声晚几秒到一个分片时长；提前下载后面的分片能减小，但做不到零延迟。延迟校准可以微调对齐。
- **识别质量看引擎。** Whisper 日语版明显好于苹果识别，但日语口语、背景音乐、多人同时说话仍会出错；翻译是苹果翻译框架的水平（偏直译），语言包要先下载。Whisper 模型下载失败/没下完时自动退回苹果识别。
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
  SettingsView.swift         字号/透明度/双语/延迟/语言/识别引擎设置
  WhisperService.swift       WhisperKit 模型下载（进度）/加载/识别
  CloudRecognitionService.swift  云端引擎（Cloudflare Worker / Groq）+ 钥匙串存 Key
cloudflare-worker/worker.js  Cloudflare Worker 示例（Workers AI Whisper，Bearer 令牌校验）
  Models.swift               数据模型
```

第三方依赖：WhisperKit Swift Package（Argmax，MIT，`argmaxinc/argmax-oss-swift`），构建时由 Xcode 自动拉取；模型首次运行时从 Hugging Face 下载。部署目标 iOS 26.0（Liquid Glass 界面），构建需要 Xcode 26 SDK。

## 本次大修（首页/AA/粘贴网址/防跳转/视频流/全屏字幕）

- **首页**：去掉「最近浏览/最近搜索」区块；地址栏点开时不显示任何补全列表，开始输入后才出建议；建议列表和编辑区背景全不透明，起始页不再透出来叠影。
- **页面菜单图标**：滑杆图标（slider.horizontal.3），里面是手机版/电脑版和搜索引擎；不用 AA，避免误以为是字号设置。
- **粘贴网址直接打开、绝不走搜索**：点地址栏先清空编辑区，粘贴不会拼到旧网址后面。解析器从粘贴文本里提取第一个网址，处理 http/https、www.、裸域名带路径/查询/锚点/端口、百分号编码、中文路径、末尾中英文标点。例子：`看这个 https://example.com/a?b=1。`、`www.bilibili.com/video/BV1xx/`、`bilibili.com:443/video`、`example.com/%E4%B8%AD%E6%96%87` 都直接打开；只有纯文字（有空格或没有域名后缀）才走所选搜索引擎。
- **防强制跳 App（加强）**：原生导航策略取消一切非 http(s) scheme；页面内再拦点击、window.open、location.assign/replace、location.href 赋值（尽力）、表单 action、iframe src、meta refresh 跳 App；拦截时状态里提示。正常网页跳转/登录不受影响。注：https 通用链接在 WKWebView 内本来就页内打开。
- **视频流检测（大改）**：注入脚本钩 fetch/XHR（相对地址自动补全）、performance 资源、`<video>/<source>` src、media src 赋值、MediaSource/blob（MSE 会如实提示）、扫描 DOM 与内联脚本里的流地址；支持 .m3u8（HLS）、直链 .mp4/.m4a/.mp3（AVAsset 范围请求按 15 秒切片提取音频，不用整片下载）、.mpd（DASH 仅显式分片列表，模板/加密不支持）。播放视频时画面下方有状态条：检测视频流中/已检测到/识别中/具体失败原因，点按打开字幕快速调整。Whisper 模型准备会触发且进度/错误可见，失败自动退回苹果识别。
- **全屏字幕**：字幕层和「字幕」按钮注入页面 DOM，点全屏改为页内全屏（视频铺满、字幕和按钮都在），不再进原生全屏把字幕藏掉。按钮打开页内快速面板：字号、背景不透明度、延迟、显示模式、识别引擎、退出全屏，与 App 设置同步。

诚实限制：DRM 加密、MSE/blob 且不暴露流地址、CDN token 绑定浏览器会话/拒范围请求、Cloudflare 人机验证的站，仍可能检测不到流或下载失败——状态条会写明卡在哪一步，而不是假装在识别。


## 直链音频提取修复（gaze.red 类站点）

- 所有流/分片下载都带页面上下文：与标签页手机/电脑模式一致的 User-Agent、Referer（页面地址）、Origin，以及标签页 Cookie（无痕标签用其内存 Cookie）。HLS 分片同样处理。
- 直链提取回退链：远程 AVAsset 导出 → HEAD 探活报真实 HTTP 状态 → 整片下载（≤300MB，带进度提示，缓存复用）本地切片 → 超大文件手动 Range 分段下载（上限 128MB）切片。
- 页面暴露多个流地址时全部记为候选（HLS > 直链 > DASH）；当前流连续失败自动换下一个，不再死等。
- 失败状态写明具体原因：HTTP 代码、无权限（需 Referer/Cookie/链接过期）、不支持范围请求、文件过大、读不出音轨等。
- 地址栏左侧菜单图标改为滑杆（页面菜单），不再用 AA。

## 页面内抓取（CDN 对原生下载 403 时）+ App 图标

- 有些 CDN（如 gaze.red）对原生 URLSession/AVFoundation 一律 403（带 Referer/Cookie/UA 也拒），但页面自己的播放器能播。此时改让**页面自己抓流**：原生通过 JS bridge 发命令，页面用 `fetch(credentials:'include')`（带 Range）/ XHR arraybuffer / 整片 fetch 依次尝试，no-cors 只做 opaque 探测；数据以约 256KB base64 分块传回原生拼成临时文件再提取音频。状态条会写明用的哪条路（页面内 fetch/XHR、主框架/子框架）。
- 命令先发给报告流地址的那个框架（播放器常在子框架/iframe 里，注入脚本跑在所有框架，顶层用 postMessage 路由进子框架）；2.5 秒没回应就广播所有框架，先开始的赢、其余取消。
- 直链、HLS 分片列表、HLS 分片都接了页面内抓取作为主要回退；原生下载链保留在后面。直链整片上限 300MB（截断也会先试切片），分片上限 64MB。
- 最后手段：页面内 `captureStream()+MediaRecorder` 实时录正在播放的音频，captureStream 不可用时试 WebAudio 路由。注意 iOS WKWebView 对 captureStream 的支持不确定，DRM/跨域 taint 时可能录到 0 字节，状态会写明；录音是实时的，只在片段接近当前播放位置时用。
- 地址栏左侧页面菜单滑杆图标改为 primary 深色（与其它图标一致），不再是淡色。
- App 图标：`Assets.xcassets/AppIcon.appiconset`（1024 图标 + Contents.json），`project.yml` 已配置 `ASSETCATALOG_COMPILER_APPICON_NAME=AppIcon` 并把 Assets.xcassets 加入 sources，XcodeGen/Codemagic 直接打包。

## 2026-12-23 修复（UI/全屏/声音/卡死）
- 地址栏去掉多余线条感，编辑时有「取消」；点键盘上方页面/起始页或滚动即收键盘。
- 底部无整条白背景：地址胶囊与工具按钮各自玻璃浮在页面上，网页内容透到最底部（Safari 式）。
- 全屏：所有入口（webkitEnterFullscreen/FullScreen、requestFullscreen 变体、容器按钮、原生 fullscreenchange）都转到页内 CSS 全屏容器，视频+字幕框+字幕按钮+调整面板同在容器内，带 safe-area；视频在 iframe 时顶层把 iframe 撑满、字幕浮在其上。原生全屏不再绕过字幕。
- 声音：彻底禁用 WebAudio（createMediaElementSource 会偷走/静音播放声音）；页面内录音只用 captureStream 且必须有音轨，不动播放输出。
- 识别不卡死：Whisper 模型未就绪时不阻塞片段，先用苹果识别并显示下载进度；Whisper 25s/云端 20s/苹果 20s/翻译 8s 超时，超时或失败立即退回苹果/原文；每阶段更新状态，状态条单行紧凑并显示停留秒数。录音文件按实际容器（webm/mp4）命名，能转 m4a 则转。

## 字幕自检 + 诊断日志

- 起始页和设置页（「诊断与自检」一节）都有「测试字幕」按钮：不用打开任何网站，用系统语音合成一段日语样本（原声语言选英语时合成英语样本）渲染成音频文件，走和视频片段完全相同的识别（当前所选引擎，Whisper 模型未就绪时先用苹果识别并在日志里写明）+ 翻译链路，结果以字幕样式显示在设置页，并作为一条字幕发布。合成失败时改用提示音+已知文字验证翻译和显示。
- 自检结果含阶段日志（每阶段耗时、引擎、识别原文、翻译中文、错误）。自检通过但某个站没字幕，问题在取那个站的音频（流检测/403/DRM）；自检失败，日志写明卡在权限、识别还是翻译（语言包）。
- 诊断日志记录最近 50 条带时间的状态变化，设置页可查看、复制（附页面/引擎/Whisper/翻译状态和自检结果）、清空，方便把日志发回来定位。

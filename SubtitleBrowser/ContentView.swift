import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// Curtain — Safari-like browser with subtitle overlay.
/// Apple HIG Liquid Glass: glass is ONLY the navigation/control
/// layer floating above content (bottom address capsule + toolbar
/// in a GlassEffectContainer, regular variant + interactive).
/// Content — web page, start page, tab cards, subtitle overlay —
/// uses standard materials / system colors, never glass.
/// Private tabs force dark chrome like Safari. iOS 26.
struct ContentView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var translator: TranslationService

    @AppStorage("subtitleFontSize") private var fontSize: Double = 21
    @AppStorage("subtitleBackgroundOpacity") private var backgroundOpacity: Double = 0.55
    @AppStorage("subtitleMode") private var modeRaw: String = SubtitleMode.chineseOnly.rawValue
    @AppStorage("subtitleDelay") private var delay: Double = 0
    @AppStorage("sourceLanguage") private var sourceLanguageRaw: String = SourceLanguage.japanese.rawValue
    @AppStorage("recognitionEngine") private var engineRaw: String = RecognitionEngine.whisperJapanese.rawValue

    @State private var showSettings = false
    @State private var autoRunSelfTest = false
    @State private var showTabs = false
    @State private var showLibrary = false
    @State private var isEditingAddress = false
    /// Separate editing buffer: tapping the pill starts EMPTY so a
    /// pasted URL replaces (never appends to the current URL and
    /// turns into a search). Suggestions appear only after typing.
    @State private var editingText = ""
    @FocusState private var addressFocused: Bool

    private var mode: SubtitleMode {
        SubtitleMode(rawValue: modeRaw) ?? .chineseOnly
    }

    private var sourceLanguage: SourceLanguage {
        SourceLanguage(rawValue: sourceLanguageRaw) ?? .japanese
    }

    private var currentCue: SubtitleCue? {
        model.engine.cue(at: model.videoState.currentTime + delay)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // All tabs stay alive; only the active one is visible.
            ForEach(model.tabs) { tab in
                BrowserView(tab: tab)
                    .ignoresSafeArea()
                    .opacity(tab.id == model.activeTabID ? 1 : 0)
                    .allowsHitTesting(tab.id == model.activeTabID)
            }

            if !model.activeTab.hasStartedNavigation {
                startPage
            } else if let error = model.activeTab.errorMessage, !model.isLoading {
                errorPage(error)
            }

            if isEditingAddress {
                // Tap anywhere above the keyboard dismisses it.
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture { dismissKeyboard() }
            }

            // Subtitle text itself lives in the page DOM overlay
            // (visible in in-page fullscreen too); native layer
            // only shows the detection status pill.
            VStack {
                Spacer()
                if model.videoState.hasVideo && !isEditingAddress {
                    statusPill
                        .padding(.bottom, 6)
                }
                bottomChrome
            }
        }
        .preferredColorScheme(model.isPrivate ? .dark : nil)
        .sheet(isPresented: $showSettings) {
            SettingsView(fontSize: $fontSize,
                         backgroundOpacity: $backgroundOpacity,
                         modeRaw: $modeRaw,
                         delay: $delay,
                         sourceLanguageRaw: $sourceLanguageRaw,
                         engineRaw: $engineRaw,
                         autoRunSelfTest: $autoRunSelfTest)
                .environmentObject(model)
                .environmentObject(translator)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showLibrary) {
            LibraryView()
                .environmentObject(model)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: $showTabs) {
            TabOverviewView()
                .environmentObject(model)
        }
        .onChange(of: sourceLanguageRaw) { _ in
            model.engine.sourceLanguage = sourceLanguage
        }
        .onChange(of: engineRaw) { _ in
            applyEngine()
        }
        .sheet(isPresented: $model.showQuickSettings) {
            QuickSubtitleSettingsView(fontSize: $fontSize,
                                      backgroundOpacity: $backgroundOpacity,
                                      modeRaw: $modeRaw,
                                      delay: $delay,
                                      engineRaw: $engineRaw)
                .environmentObject(model)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: model.videoState) { _ in pushSubtitle() }
        .onChange(of: fontSize) { _ in pushSubtitle() }
        .onChange(of: backgroundOpacity) { _ in pushSubtitle() }
        .onChange(of: delay) { _ in pushSubtitle() }
        .onChange(of: modeRaw) { _ in pushSubtitle() }
        .onAppear {
            model.engine.sourceLanguage = sourceLanguage
            applyEngine()
            model.onQuickSetting = { key, value in
                switch key {
                case "fontSize": fontSize = Double(value) ?? fontSize
                case "opacity": backgroundOpacity = (Double(value) ?? 55) / 100
                case "delay": delay = Double(value) ?? delay
                case "mode": modeRaw = value
                case "engine": engineRaw = value
                default: break
                }
            }
        }
        .modifier(TranslationTaskModifier(sourceLanguage: sourceLanguage,
                                         translator: translator))
    }

    private func dismissKeyboard() {
        addressFocused = false
        isEditingAddress = false
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil)
    }

    private func applyEngine() {
        let engine = RecognitionEngine(rawValue: engineRaw) ?? .whisperJapanese
        model.engine.recognitionEngine = engine
        if engine.isWhisper {
            Task { try? await model.engine.whisper.prepare(engine: engine) }
        }
    }

    private var cueText: String {
        guard let cue = currentCue else { return "" }
        switch mode {
        case .chineseOnly: return cue.chinese.isEmpty ? cue.original : cue.chinese
        case .japaneseOnly: return cue.original
        case .bilingual:
            return [cue.original, cue.chinese].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private func pushSubtitle() {
        model.pushSubtitleToPage(text: cueText, fontSize: fontSize,
                                 opacity: backgroundOpacity, delay: delay,
                                 mode: modeRaw, engine: engineRaw,
                                 buttonVisible: model.videoState.hasVideo)
    }

    /// Visible while a video is on screen: detection phase +
    /// specific failure reason. Tap = quick subtitle settings.
    private var statusPill: some View {
        Button { model.showQuickSettings = true } label: {
            HStack(spacing: 6) {
                Image(systemName: model.engine.cues.isEmpty
                      ? "captions.bubble" : "captions.bubble.fill")
                Text(statusPillText)
                    .font(.caption2)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: 300, minHeight: 32)
            .background(Color(.systemBackground).opacity(0.92),
                        in: Capsule())
            .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("字幕状态，点按打开字幕调整")
    }

    private var statusPillText: String {
        // Elapsed seconds make a stuck stage visible at a glance.
        let elapsed = Int(Date().timeIntervalSince(model.engine.statusSince))
        let suffix = elapsed >= 10 ? "（\(elapsed)s）" : ""
        return baseStatusPillText + suffix
    }

    private var baseStatusPillText: String {
        let engine = model.engine
        if engine.recognitionEngine.isWhisper,
           engine.whisper.downloadProgress != nil {
            let pct = Int((engine.whisper.downloadProgress ?? 0) * 100)
            return "Whisper 模型下载中 \(pct)%（先用苹果识别）· 点按调整"
        }
        return "\(engine.phase)：\(engine.status) · 点按调整"
    }

    // MARK: - Start page (favorites + private note)

    private var startPage: some View {
        ZStack {
            (model.isPrivate ? Color.black : Color(.systemBackground))
                .ignoresSafeArea()
            ScrollView {
                VStack(spacing: 20) {
                    Spacer(minLength: 48)
                    Image(systemName: model.isPrivate ? "eyeglasses" : "captions.bubble.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.tint)
                        .frame(width: 96, height: 96)
                        .background(Color(.secondarySystemBackground), in: Circle())
                        .accessibilityHidden(true)
                    Text(model.isPrivate ? "无痕浏览" : "Curtain")
                        .font(.largeTitle.bold())
                    Text(model.isPrivate
                         ? "这个标签页不会保存历史记录，关闭后 Cookie 和网站数据会被清除。"
                         : "打开影片，字幕自动跟上")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)

                    if !model.isPrivate {
                        Button {
                            autoRunSelfTest = true
                            showSettings = true
                        } label: {
                            Label("测试字幕", systemImage: "captions.bubble")
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.glass)
                        .accessibilityHint("不用打开网站，用合成日语样本检查识别和翻译是否正常")
                    }

                    if !model.isPrivate && !model.bookmarks.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("个人收藏")
                                .font(.headline)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 16)],
                                      spacing: 16) {
                                ForEach(model.bookmarks.prefix(12)) { item in
                                    Button {
                                        if let url = item.url { model.open(url: url) }
                                    } label: {
                                        VStack(spacing: 6) {
                                            Text(String(item.host.prefix(1)).uppercased())
                                                .font(.title3.bold())
                                                .frame(width: 56, height: 56)
                                                .background(Color(.secondarySystemBackground),
                                                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                            Text(item.title)
                                                .font(.caption)
                                                .lineLimit(1)
                                                .foregroundStyle(.primary)
                                        }
                                        .frame(width: 72)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 24)
                    }

                    Spacer(minLength: 180)
                }
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.immediately)
            .onTapGesture { if isEditingAddress { dismissKeyboard() } }
        }
    }

    // MARK: - Error page

    private func errorPage(_ message: String) -> some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("打不开这个页面")
                    .font(.title3.bold())
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                if let host = model.currentURL?.host {
                    Text(host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("重新载入") { model.reload() }
                    .buttonStyle(.glassProminent)
                    .frame(minHeight: 44)
            }
            .padding(.bottom, 140)
        }
    }

    // MARK: - Safari-style bottom chrome (address + toolbar)

    private var bottomChrome: some View {
        VStack(spacing: 8) {
            if model.isLoading {
                ProgressView()
                    .progressViewStyle(.linear)
                    .padding(.horizontal, 24)
            }
            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 8) {
                    if isEditingAddress {
                        suggestionList
                    }
                    addressPill
                        .glassEffect(.regular.interactive(), in: Capsule())
                    if !isEditingAddress {
                    HStack(spacing: 10) {
                        HStack(spacing: 0) {
                            chromeButton("chevron.left", label: "后退", enabled: model.canGoBack) {
                                model.goBack()
                            }
                            chromeButton("chevron.right", label: "前进", enabled: model.canGoForward) {
                                model.goForward()
                            }
                        }
                        .glassEffect(.regular.interactive(), in: Capsule())

                        Spacer()

                        if let url = model.currentURL {
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.body.weight(.medium))
                                    .frame(width: 52, height: 52)
                                    .contentShape(Circle())
                            }
                            .glassEffect(.regular.interactive(), in: Circle())
                            .accessibilityLabel("分享")
                        }

                        chromeCircleButton(model.isCurrentBookmarked ? "book.fill" : "book",
                                           label: "书签与历史", enabled: true) {
                            showLibrary = true
                        }
                        chromeCircleButton("captions.bubble", label: "字幕设置", enabled: true) {
                            showSettings = true
                        }
                        tabsButton
                    }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            // Safari-style: NO strip/background behind the chrome.
            // Address capsule and toolbar buttons float as their
            // own glass shapes; page content shows through to the
            // very bottom edge.
        }
    }

    private var tabsButton: some View {
        Button {
            model.captureActiveSnapshot()
            showTabs = true
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "square.on.square")
                    .font(.body.weight(.medium))
                    .frame(width: 52, height: 52)
                    .contentShape(Circle())
                Text("\(model.tabs.count)")
                    .font(.caption2.bold())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.accentColor, in: Capsule())
                    .foregroundStyle(.white)
                    .offset(x: -2, y: 4)
            }
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel("标签页，共 \(model.tabs.count) 个")
    }

    private func chromeCircleButton(_ symbol: String, label: String, enabled: Bool,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .frame(width: 52, height: 52)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    private func chromeButton(_ symbol: String, label: String, enabled: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .frame(width: 44, height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    private var addressBinding: Binding<String> {
        $editingText
    }

    /// Page menu: mobile/desktop site + search engine choice.
    /// Icon is sliders (settings), not AA — AA implies text size,
    /// which this menu does not contain.
    private var pageMenu: some View {
        Menu {
            Picker("网站版本", selection: Binding(
                get: { model.activeTab.siteMode },
                set: { model.setSiteMode($0) })) {
                ForEach(SiteMode.allCases) { mode in
                    Label(mode.label,
                          systemImage: mode == .desktop ? "desktopcomputer" : "iphone")
                        .tag(mode)
                }
            }
            Picker("搜索引擎", selection: $model.searchEngine) {
                ForEach(SearchEngine.allCases) { engine in
                    Text(engine.label).tag(engine)
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
            .frame(width: 44, height: 52)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("页面菜单")
    }

    /// Autocomplete above the chrome while editing: direct/search,
    /// matching bookmarks + history; on first opening, recents.
    private var suggestionList: some View {
        // Only after typing; empty field shows nothing at all.
        let items = editingText.trimmingCharacters(in: .whitespaces).isEmpty
            ? [] : model.suggestions(for: editingText)
        return Group {
            if !items.isEmpty {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        Button {
                            isEditingAddress = false
                            addressFocused = false
                            model.open(url: item.url)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.symbol)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.title).font(.body).lineLimit(1)
                                    Text(item.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .frame(minHeight: 48)
                            .padding(.horizontal, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if item.id != items.last?.id {
                            Divider().padding(.leading, 50)
                        }
                    }
                }
                // Fully opaque: no start-page/chrome bleed-through.
                .background(Color(.systemBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.22), radius: 16, y: 4)
            }
        }
    }

    private var addressPill: some View {
        ZStack {
            if isEditingAddress {
                HStack(spacing: 2) {
                    pageMenu
                    TextField("搜索或输入网址", text: addressBinding)
                        .font(.body)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($addressFocused)
                        .onSubmit {
                            isEditingAddress = false
                            model.activeTab.addressText = editingText
                            model.openAddress()
                        }
                    if !editingText.isEmpty {
                        Button {
                            editingText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 36, height: 52)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("清除")
                    }
                    Button("取消") { dismissKeyboard() }
                        .font(.body)
                        .frame(minWidth: 44, minHeight: 52)
                        .contentShape(Rectangle())
                        .accessibilityLabel("取消编辑")
                }
                .padding(.horizontal, 8)
            } else {
                // Lock + host truly centered like Safari; page menu
                // leading, reload trailing, neither shifts the center.
                Button {
                    editingText = ""
                    isEditingAddress = true
                    addressFocused = true
                } label: {
                    HStack(spacing: 5) {
                        if model.isPrivate {
                            Image(systemName: "eyeglasses")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if model.currentURL?.scheme == "https" {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(addressLabel)
                            .font(.body)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if model.activeTab.siteMode == .desktop {
                            Image(systemName: "desktopcomputer")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("地址，点按编辑")
                .contextMenu {
                    Button {
                        model.setSiteMode(model.activeTab.siteMode == .desktop ? .mobile : .desktop)
                    } label: {
                        Label(model.activeTab.siteMode == .desktop ? "切换手机版网站" : "切换电脑版网站",
                              systemImage: model.activeTab.siteMode == .desktop ? "iphone" : "desktopcomputer")
                    }
                }

                HStack {
                    pageMenu
                    Spacer()
                    Button {
                        if model.isLoading { model.stopLoading() } else { model.reload() }
                    } label: {
                        Image(systemName: model.isLoading ? "xmark" : "arrow.clockwise")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 44, height: 52)
                            .contentShape(Rectangle())
                    }
                    .disabled(!model.activeTab.hasStartedNavigation)
                    .opacity(model.activeTab.hasStartedNavigation ? 1 : 0.35)
                    .accessibilityLabel(model.isLoading ? "停止" : "重新载入")
                }
                .padding(.horizontal, 8)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 52)
        .onChange(of: addressFocused) { focused in
            if !focused { isEditingAddress = false }
        }
    }

    private var addressLabel: String {
        guard let url = model.currentURL, let host = url.host, !host.isEmpty else {
            return "搜索或输入网址"
        }
        return host
    }

    // MARK: - Subtitle overlay

    @ViewBuilder
    private var subtitleOverlay: some View {
        if let cue = currentCue {
            VStack(spacing: 2) {
                if mode != .chineseOnly, !cue.original.isEmpty {
                    subtitleText(cue.original, size: fontSize * 0.8)
                }
                if mode != .japaneseOnly {
                    if !cue.chinese.isEmpty {
                        subtitleText(cue.chinese, size: fontSize)
                    } else if mode == .chineseOnly, !cue.original.isEmpty {
                        subtitleText(cue.original, size: fontSize)
                    }
                }
            }
            .multilineTextAlignment(.center)
            .allowsHitTesting(false)
        }
    }

    private func subtitleText(_ text: String, size: Double) -> some View {
        Text(text)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.8), radius: 2, x: 0, y: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.black.opacity(backgroundOpacity))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Quick subtitle settings (status pill tap)

struct QuickSubtitleSettingsView: View {
    @EnvironmentObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @Binding var fontSize: Double
    @Binding var backgroundOpacity: Double
    @Binding var modeRaw: String
    @Binding var delay: Double
    @Binding var engineRaw: String

    var body: some View {
        NavigationStack {
            Form {
                Section("状态") {
                    Text(model.engine.phase).font(.headline)
                    Text(model.engine.status).font(.body)
                    Text(model.engine.whisper.modelStatus).font(.body)
                        .foregroundStyle(.secondary)
                    if let progress = model.engine.whisper.downloadProgress {
                        ProgressView(value: progress) {
                            Text("Whisper 模型下载中 \(Int(progress * 100))%")
                        }
                    }
                }
                Section("字幕") {
                    HStack {
                        Text("字号 \(Int(fontSize))px").frame(width: 96, alignment: .leading)
                        Slider(value: $fontSize, in: 12...48, step: 1)
                    }
                    HStack {
                        Text("背景 \(Int(backgroundOpacity * 100))%").frame(width: 96, alignment: .leading)
                        Slider(value: $backgroundOpacity, in: 0...1, step: 0.01)
                    }
                    HStack {
                        Text("延迟 \(String(format: "%+.2f", delay))s").frame(width: 96, alignment: .leading)
                        Slider(value: $delay, in: -10...10, step: 0.25)
                    }
                    Picker("显示", selection: $modeRaw) {
                        ForEach(SubtitleMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section("识别引擎") {
                    Picker("引擎", selection: $engineRaw) {
                        ForEach(RecognitionEngine.allCases) { engine in
                            Text(engine.label).tag(engine.rawValue)
                        }
                    }
                }
            }
            .navigationTitle("字幕调整")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
    }
}

// MARK: - Tab overview (Safari card grid)

struct TabOverviewView: View {
    @EnvironmentObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var showPrivate = false

    private var visibleTabs: [BrowserTab] {
        model.tabs.filter { $0.isPrivate == showPrivate }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                (showPrivate ? Color.black : Color(.systemGroupedBackground))
                    .ignoresSafeArea()
                ScrollView {
                    if visibleTabs.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: showPrivate ? "eyeglasses" : "square.on.square")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text(showPrivate ? "没有无痕标签页" : "没有标签页")
                                .font(.headline)
                            Text(showPrivate ? "无痕标签页不会保存历史，关闭后数据清除。" : "点下方 + 新建标签页")
                                .font(.body)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 80)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 16),
                                            GridItem(.flexible(), spacing: 16)],
                                  spacing: 16) {
                            ForEach(visibleTabs) { tab in
                                tabCard(tab)
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .navigationTitle(showPrivate ? "无痕标签页" : "标签页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.newTab(isPrivate: showPrivate)
                        dismiss()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(showPrivate ? "新建无痕标签页" : "新建标签页")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Picker("模式", selection: $showPrivate) {
                    Text("普通").tag(false)
                    Text("无痕").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 40)
                .padding(.vertical, 10)
                .background(.regularMaterial)
            }
            .preferredColorScheme(showPrivate ? .dark : nil)
            .onAppear { showPrivate = model.isPrivate }
        }
    }

    private func tabCard(_ tab: BrowserTab) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let snapshot = tab.snapshot {
                        Image(uiImage: snapshot)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            Color(.secondarySystemBackground)
                            Image(systemName: tab.isPrivate ? "eyeglasses" : "globe")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(height: 190)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(tab.id == model.activeTabID ? Color.accentColor : Color.clear,
                                lineWidth: 3)
                )

                Button {
                    model.closeTab(tab)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.bold())
                        .frame(width: 32, height: 32)
                        .background(.regularMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .padding(6)
                .accessibilityLabel("关闭标签页")
            }
            HStack(spacing: 4) {
                if tab.isPrivate {
                    Image(systemName: "eyeglasses").font(.caption)
                }
                Text(tab.displayTitle)
                    .font(.subheadline)
                    .lineLimit(1)
            }
            if let host = tab.currentURL?.host {
                Text(host)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            model.activate(tab)
            dismiss()
        }
    }
}

// MARK: - Bookmarks & history

struct LibraryView: View {
    @EnvironmentObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var section = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("分类", selection: $section) {
                    Text("书签").tag(0)
                    Text("历史记录").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if section == 0 {
                    List {
                        if model.currentURL != nil {
                            Button {
                                model.addBookmark()
                            } label: {
                                Label(model.isCurrentBookmarked ? "已加入书签" : "把当前页面加入书签",
                                      systemImage: model.isCurrentBookmarked ? "book.fill" : "book")
                            }
                            .disabled(model.isCurrentBookmarked)
                        }
                        ForEach(model.bookmarks) { item in
                            Button {
                                if let url = item.url { model.open(url: url) }
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.body).lineLimit(1)
                                    Text(item.host).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    model.removeBookmark(item)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                        if model.bookmarks.isEmpty {
                            Text("还没有书签。打开页面后在这里加入，起始页会显示个人收藏。")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    List {
                        ForEach(model.history) { item in
                            Button {
                                if let url = item.url { model.open(url: url) }
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.body).lineLimit(1)
                                    Text(item.host).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if model.history.isEmpty {
                            Text("还没有历史记录（无痕标签页不会记录）。")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("书签与历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                if section == 1 && !model.history.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("清除", role: .destructive) { model.clearHistory() }
                    }
                }
            }
        }
    }
}

/// Attaches Apple's TranslationSession (iOS 17.4+) when available.
private struct TranslationTaskModifier: ViewModifier {
    let sourceLanguage: SourceLanguage
    let translator: TranslationService

    @ViewBuilder
    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 17.4, *) {
            content.translationTask(
                TranslationSession.Configuration(
                    source: Locale.Language(identifier: sourceLanguage.translationCode),
                    target: Locale.Language(identifier: "zh-Hans")
                )
            ) { session in
                translator.attach(session: session)
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// Curtain — Apple HIG Liquid Glass (Materials + Applying Liquid
/// Glass to custom views): glass is ONLY the navigation/control
/// layer floating above content, used sparingly. The bottom
/// Safari-style chrome (back/forward capsule, address capsule,
/// circular share/captions buttons in a GlassEffectContainer) uses
/// the regular variant with .interactive() for legibility; clear
/// glass is not used. Content — web page, start page, subtitle
/// overlay — uses standard materials / system colors / the user's
/// adjustable solid subtitle background, never glass. Concentric
/// capsule/circle shapes, 44pt+ targets, Dynamic Type text styles,
/// automatic dark mode. No corner badges. Requires iOS 26.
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
    @State private var isEditingAddress = false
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
            BrowserView()
                .ignoresSafeArea(edges: .top)

            if model.currentURL == nil && !model.isLoading {
                startPage
            }

            subtitleOverlay
                .padding(.horizontal, 16)
                .padding(.bottom, 104)

            bottomChrome
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(fontSize: $fontSize,
                         backgroundOpacity: $backgroundOpacity,
                         modeRaw: $modeRaw,
                         delay: $delay,
                         sourceLanguageRaw: $sourceLanguageRaw,
                         engineRaw: $engineRaw)
                .environmentObject(model)
                .environmentObject(translator)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: sourceLanguageRaw) { _ in
            model.engine.sourceLanguage = sourceLanguage
        }
        .onChange(of: engineRaw) { _ in
            applyEngine()
        }
        .onAppear {
            model.engine.sourceLanguage = sourceLanguage
            applyEngine()
        }
        .modifier(TranslationTaskModifier(sourceLanguage: sourceLanguage,
                                         translator: translator))
    }

    private func applyEngine() {
        let engine = RecognitionEngine(rawValue: engineRaw) ?? .whisperJapanese
        model.engine.recognitionEngine = engine
        if engine.isWhisper {
            // First-launch model download with progress in settings;
            // failure falls back to Apple recognition per segment.
            Task { try? await model.engine.whisper.prepare(engine: engine) }
        }
    }

    // MARK: - Start page (Safari start-page feel)

    private var startPage: some View {
        // Content layer: standard material / system colors only.
        // Per HIG, Liquid Glass does not belong in the content layer,
        // so the start page has no glass icon or glass card.
        ZStack {
            Color(.systemBackground)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Spacer()
                Image(systemName: "captions.bubble.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.tint)
                    .frame(width: 96, height: 96)
                    .background(Color(.secondarySystemBackground), in: Circle())
                    .accessibilityHidden(true)
                Text("Curtain")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.primary)
                Text("打开影片，字幕自动跟上")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("在下方地址栏粘贴影片链接，日语或英语原声会识别并翻译成中文，叠在画面下方。戴耳机看也可以。")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .padding(.horizontal, 28)
                Spacer()
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Safari-style bottom chrome

    private var bottomChrome: some View {
        VStack(spacing: 0) {
            if model.isLoading {
                ProgressView()
                    .progressViewStyle(.linear)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 6)
            }
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    // Back / forward glass capsule
                    HStack(spacing: 0) {
                        chromeButton("chevron.left", label: "后退", enabled: model.canGoBack) {
                            model.goBack()
                        }
                        chromeButton("chevron.right", label: "前进", enabled: model.canGoForward) {
                            model.goForward()
                        }
                    }
                    .glassEffect(.regular.interactive(), in: Capsule())

                    addressPill
                        .glassEffect(.regular.interactive(), in: Capsule())

                    if let url = model.currentURL {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.body.weight(.medium))
                                .frame(width: 52, height: 52)
                                .contentShape(Circle())
                        }
                        .glassEffect(.regular.interactive(), in: Circle())
                        .accessibilityLabel("分享")
                    } else {
                        chromeCircleButton("square.and.arrow.up", label: "分享", enabled: false) {}
                    }

                    chromeCircleButton("captions.bubble", label: "字幕设置", enabled: true) {
                        showSettings = true
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    /// Circular Liquid Glass toolbar button (share / captions).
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

    /// Center address pill: lock + host when browsing (tap to edit),
    /// full text field while editing, reload/stop on the trailing edge.
    private var addressPill: some View {
        HStack(spacing: 6) {
            if isEditingAddress {
                TextField("搜索或输入网址", text: $model.addressText)
                    .font(.body)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit {
                        isEditingAddress = false
                        model.openAddress()
                    }
                if !model.addressText.isEmpty {
                    Button {
                        model.addressText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 52)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("清除")
                }
            } else {
                Button {
                    isEditingAddress = true
                    addressFocused = true
                } label: {
                    HStack(spacing: 5) {
                        if model.currentURL?.scheme == "https" {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(addressLabel)
                            .font(.body)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("地址，点按编辑")

                Button {
                    model.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .frame(width: 44, height: 52)
                        .contentShape(Rectangle())
                }
                .disabled(model.currentURL == nil)
                .opacity(model.currentURL == nil ? 0.35 : 1)
                .accessibilityLabel("重新载入")
            }
        }
        .padding(.horizontal, 14)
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

    // MARK: - Subtitle overlay (approved prototype style)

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
                        // Translation unavailable: show original rather than nothing.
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

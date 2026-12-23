import SwiftUI
#if canImport(Translation)
import Translation
#endif

struct ContentView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var translator: TranslationService

    @AppStorage("subtitleFontSize") private var fontSize: Double = 21
    @AppStorage("subtitleBackgroundOpacity") private var backgroundOpacity: Double = 0.55
    @AppStorage("subtitleMode") private var modeRaw: String = SubtitleMode.chineseOnly.rawValue
    @AppStorage("subtitleDelay") private var delay: Double = 0
    @AppStorage("sourceLanguage") private var sourceLanguageRaw: String = SourceLanguage.japanese.rawValue

    @State private var showSettings = false
    @State private var showStatus = false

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
        VStack(spacing: 0) {
            addressBar
            ZStack(alignment: .bottom) {
                BrowserView()
                subtitleOverlay
                    .padding(.horizontal, 12)
                    .padding(.bottom, 18)
            }
            if showStatus {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.pageStatus)
                    Text(model.engine.status)
                    Text(translator.statusNote)
                }
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.thinMaterial)
            }
            bottomBar
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(fontSize: $fontSize,
                         backgroundOpacity: $backgroundOpacity,
                         modeRaw: $modeRaw,
                         delay: $delay,
                         sourceLanguageRaw: $sourceLanguageRaw)
                .environmentObject(model)
                .environmentObject(translator)
        }
        .onChange(of: sourceLanguageRaw) { _ in
            model.engine.sourceLanguage = sourceLanguage
        }
        .onAppear {
            model.engine.sourceLanguage = sourceLanguage
        }
        .modifier(TranslationTaskModifier(sourceLanguage: sourceLanguage,
                                         translator: translator))
    }

    // MARK: - Bars

    private var addressBar: some View {
        HStack(spacing: 8) {
            TextField("粘贴影片链接", text: $model.addressText)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit { model.openAddress() }
            Button("打开") { model.openAddress() }
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            Button { model.goBack() } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }
            .disabled(!model.canGoBack)

            Button { model.goForward() } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }
            .disabled(!model.canGoForward)

            Button { model.reload() } label: {
                Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
            }

            Spacer()

            Button { showStatus.toggle() } label: {
                Image(systemName: "info.circle").frame(width: 44, height: 44)
            }

            Button { showSettings = true } label: {
                Image(systemName: "textformat.size").frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 8)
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

import Foundation
import WebKit
import Combine

@MainActor
final class BrowserModel: NSObject, ObservableObject {
    @Published var addressText: String = ""
    @Published var currentURL: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var videoState = VideoState()
    @Published var pageStatus: String = "粘贴影片链接，点「打开」"

    let engine = SubtitleEngine()
    weak var translator: TranslationService? {
        didSet { engine.translator = translator }
    }

    private(set) var webView: WKWebView?
    private var cancellables: Set<AnyCancellable> = []

    override init() {
        super.init()
        engine.currentTimeProvider = { [weak self] in
            self?.videoState.currentTime ?? 0
        }
        engine.pageURLProvider = { [weak self] in
            self?.currentURL
        }
        // Re-publish engine changes so SwiftUI refreshes overlay/status.
        engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    func attach(webView: WKWebView) {
        self.webView = webView
    }

    func openAddress() {
        var text = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !text.contains("://") {
            text = "https://" + text
        }
        guard let url = URL(string: text) else {
            pageStatus = "链接格式不对"
            return
        }
        open(url: url)
    }

    func open(url: URL) {
        engine.reset()
        videoState = VideoState()
        pageStatus = "正在打开…"
        webView?.load(URLRequest(url: url))
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }

    func syncNavigationState() {
        canGoBack = webView?.canGoBack ?? false
        canGoForward = webView?.canGoForward ?? false
        isLoading = webView?.isLoading ?? false
        if let url = webView?.url {
            currentURL = url
            addressText = url.absoluteString
        }
    }

    // MARK: - Messages from injected JS

    func handle(message: [String: Any]) {
        guard let type = message["type"] as? String else { return }
        switch type {
        case "stream":
            if let raw = message["url"] as? String,
               let url = URL(string: raw),
               raw.lowercased().contains(".m3u8") {
                engine.setStream(url)
            }
        case "video":
            var state = videoState
            if let t = message["currentTime"] as? Double { state.currentTime = t }
            if let d = message["duration"] as? Double, d.isFinite { state.duration = d }
            if let p = message["paused"] as? Bool { state.paused = p }
            if let s = message["src"] as? String { state.src = s }
            videoState = state
            if let src = message["src"] as? String,
               src.lowercased().contains(".m3u8"),
               let url = URL(string: src) {
                engine.setStream(url)
            }
        default:
            break
        }
    }
}

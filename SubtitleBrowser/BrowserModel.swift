import Foundation
import WebKit
import Combine
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Bookmark / history records

struct BookmarkItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var title: String
    var urlString: String
    var date: Date = Date()
    var url: URL? { URL(string: urlString) }
    var host: String { url?.host ?? urlString }
}

struct HistoryItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var title: String
    var urlString: String
    var date: Date = Date()
    var url: URL? { URL(string: urlString) }
    var host: String { url?.host ?? urlString }
}

// MARK: - One tab (own WKWebView; private tabs get a non-persistent store)

@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    let isPrivate: Bool
    let webView: WKWebView

    @Published var title: String = ""
    @Published var currentURL: URL?
    @Published var addressText: String = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var hasStartedNavigation = false
    @Published var errorMessage: String?
    @Published var snapshot: UIImage?

    var videoState = VideoState()
    private var failedURL: URL?
    private var pendingURL: URL?
    private var isAttached = false

    /// Callbacks wired by BrowserModel.
    var onMessage: ((BrowserTab, [String: Any]) -> Void)?
    var onDidFinish: ((BrowserTab) -> Void)?
    var onStateChange: ((BrowserTab) -> Void)?

    init(isPrivate: Bool) {
        self.isPrivate = isPrivate
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsPictureInPictureMediaPlayback = true
        if isPrivate {
            // Incognito: cookies/cache/storage live only in memory and
            // are discarded with the tab.
            configuration.websiteDataStore = .nonPersistent()
        }
        let contentController = WKUserContentController()
        configuration.userContentController = contentController
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()

        contentController.add(self, name: "subtitleBridge")
        contentController.addUserScript(WKUserScript(
            source: BrowserView.injectedScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        // Current iPhone Safari UA (old iOS 17 UA tripped bot checks).
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        if let host = currentURL?.host, !host.isEmpty { return host }
        return isPrivate ? "无痕标签页" : "起始页"
    }

    func attach() {
        isAttached = true
        if let pendingURL {
            self.pendingURL = nil
            load(pendingURL)
        }
    }

    func load(_ url: URL) {
        hasStartedNavigation = true
        errorMessage = nil
        failedURL = nil
        currentURL = url
        addressText = url.absoluteString
        guard isAttached else {
            pendingURL = url
            return
        }
        webView.load(URLRequest(url: url))
    }

    func retry() {
        if let failedURL {
            load(failedURL)
        } else {
            errorMessage = nil
            webView.reload()
        }
    }

    func captureSnapshot() {
        guard hasStartedNavigation, webView.bounds.width > 10 else { return }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 400
        webView.takeSnapshot(with: config) { [weak self] image, _ in
            Task { @MainActor in self?.snapshot = image }
        }
    }

    fileprivate func syncState() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
        if let t = webView.title, !t.isEmpty { title = t }
        if let url = webView.url {
            currentURL = url
            addressText = url.absoluteString
        }
        onStateChange?(self)
    }

    fileprivate func fail(_ error: Error) {
        let ns = error as NSError
        // -999 = navigation cancelled (redirect / superseded load),
        // not a real failure; Safari does not show an error for it.
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
            syncState()
            return
        }
        failedURL = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? currentURL
        errorMessage = error.localizedDescription
        isLoading = false
        syncState()
    }
}

extension BrowserTab: WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        Task { @MainActor in self.onMessage?(self, body) }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url,
              let scheme = url.scheme?.lowercased() else {
            decisionHandler(.allow)
            return
        }
        if ["http", "https", "about", "data", "blob", "file"].contains(scheme) {
            decisionHandler(.allow)
        } else {
            // tel:/mailto:/app schemes: don't leave the browser silently.
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            self.hasStartedNavigation = true
            self.errorMessage = nil
            self.syncState()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor in self.syncState() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.errorMessage = nil
            self.syncState()
            self.onDidFinish?(self)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.fail(error) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.fail(error) }
    }

    // Popups / target=_blank stay in the same tab (Safari opens a new
    // tab; same-tab keeps subtitle stream detection on the active tab).
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            Task { @MainActor in self.load(url) }
        }
        return nil
    }
}

// MARK: - Browser model (tabs + bookmarks + history + subtitle engine)

@MainActor
final class BrowserModel: NSObject, ObservableObject {
    @Published var tabs: [BrowserTab] = []
    @Published var activeTabID: UUID?
    @Published var bookmarks: [BookmarkItem] = []
    @Published var history: [HistoryItem] = []
    @Published var videoState = VideoState()
    @Published var pageStatus: String = "粘贴影片链接，或输入网址/搜索"

    let engine = SubtitleEngine()
    weak var translator: TranslationService? {
        didSet { engine.translator = translator }
    }

    private var cancellables: Set<AnyCancellable> = []
    private static let bookmarksKey = "curtain.bookmarks"
    private static let historyKey = "curtain.history"

    var activeTab: BrowserTab {
        if let tab = tabs.first(where: { $0.id == activeTabID }) { return tab }
        // tabs is never empty after init; this is a safety net.
        let tab = makeTab(isPrivate: false)
        tabs = [tab]
        activeTabID = tab.id
        return tab
    }

    // Proxies so existing views keep working against the active tab.
    var currentURL: URL? { activeTab.currentURL }
    var canGoBack: Bool { activeTab.canGoBack }
    var canGoForward: Bool { activeTab.canGoForward }
    var isLoading: Bool { activeTab.isLoading }
    var isPrivate: Bool { activeTab.isPrivate }

    override init() {
        super.init()
        bookmarks = Self.load([BookmarkItem].self, key: Self.bookmarksKey) ?? []
        history = Self.load([HistoryItem].self, key: Self.historyKey) ?? []
        engine.currentTimeProvider = { [weak self] in
            self?.videoState.currentTime ?? 0
        }
        engine.pageURLProvider = { [weak self] in
            self?.activeTab.currentURL
        }
        engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        let first = makeTab(isPrivate: false)
        tabs = [first]
        activeTabID = first.id
    }

    private func makeTab(isPrivate: Bool) -> BrowserTab {
        let tab = BrowserTab(isPrivate: isPrivate)
        tab.onMessage = { [weak self] tab, message in
            self?.handle(tab: tab, message: message)
        }
        tab.onDidFinish = { [weak self] tab in
            guard let self else { return }
            if tab.id == self.activeTabID {
                self.pageStatus = "页面已打开，播放影片后自动检测字幕流"
            }
            self.recordHistory(tab: tab)
        }
        tab.onStateChange = { [weak self] tab in
            guard let self, tab.id == self.activeTabID else { return }
            self.objectWillChange.send()
        }
        tab.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        return tab
    }

    // MARK: Tabs

    @discardableResult
    func newTab(isPrivate: Bool, open url: URL? = nil) -> BrowserTab {
        activeTab.captureSnapshot()
        let tab = makeTab(isPrivate: isPrivate)
        tabs.append(tab)
        activate(tab)
        if let url { open(url: url) }
        return tab
    }

    func activate(_ tab: BrowserTab) {
        guard tab.id != activeTabID else { return }
        activeTab.captureSnapshot()
        activeTabID = tab.id
        engine.reset()
        videoState = tab.videoState
        pageStatus = tab.hasStartedNavigation
            ? "页面已打开，播放影片后自动检测字幕流"
            : "粘贴影片链接，或输入网址/搜索"
        objectWillChange.send()
    }

    func closeTab(_ tab: BrowserTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let wasActive = tab.id == activeTabID
        tabs.remove(at: index)
        if tabs.isEmpty {
            let fresh = makeTab(isPrivate: false)
            tabs = [fresh]
            activeTabID = fresh.id
            engine.reset()
            videoState = VideoState()
        } else if wasActive {
            let next = tabs[min(index, tabs.count - 1)]
            activeTabID = nil // force activate() to run its reset path
            activate(next)
        }
        objectWillChange.send()
    }

    func captureActiveSnapshot() {
        activeTab.captureSnapshot()
    }

    // MARK: Navigation

    func openAddress() {
        let text = activeTab.addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let url = Self.resolveAddress(text) else {
            pageStatus = "链接格式不对"
            return
        }
        open(url: url)
    }

    /// Safari-style address handling: full URL, bare host, or search.
    static func resolveAddress(_ raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text)
        }
        let hasSpace = text.contains(" ") || text.contains("\t")
        if !hasSpace {
            // Bare host like example.com/path or localhost:8080
            let hostPart = text.split(separator: "/").first.map(String.init) ?? text
            let hostOnly = hostPart.split(separator: ":").first.map(String.init) ?? hostPart
            let looksLikeHost = hostOnly == "localhost"
                || (hostOnly.contains(".")
                    && hostOnly.split(separator: ".").last.map { $0.count >= 2 && $0.allSatisfy { $0.isLetter } } == true)
            if looksLikeHost {
                return URL(string: "https://" + text)
            }
        }
        // Anything else is a web search, like Safari.
        let query = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
        return URL(string: "https://duckduckgo.com/?q=\(query)")
    }

    func open(url: URL) {
        engine.reset()
        activeTab.videoState = VideoState()
        videoState = VideoState()
        pageStatus = "正在打开…"
        activeTab.load(url)
    }

    func goBack() { activeTab.webView.goBack() }
    func goForward() { activeTab.webView.goForward() }
    func reload() {
        if activeTab.errorMessage != nil {
            activeTab.retry()
        } else if activeTab.hasStartedNavigation {
            activeTab.webView.reload()
        }
    }
    func stopLoading() { activeTab.webView.stopLoading() }

    // MARK: Bookmarks & history (private tabs never enter history)

    var isCurrentBookmarked: Bool {
        guard let url = activeTab.currentURL else { return false }
        return bookmarks.contains { $0.urlString == url.absoluteString }
    }

    func addBookmark() {
        guard let url = activeTab.currentURL, !isCurrentBookmarked else { return }
        let title = activeTab.title.isEmpty ? (url.host ?? url.absoluteString) : activeTab.title
        bookmarks.insert(BookmarkItem(title: title, urlString: url.absoluteString), at: 0)
        save(bookmarks, key: Self.bookmarksKey)
    }

    func removeBookmark(_ item: BookmarkItem) {
        bookmarks.removeAll { $0.id == item.id }
        save(bookmarks, key: Self.bookmarksKey)
    }

    func clearHistory() {
        history = []
        save(history, key: Self.historyKey)
    }

    private func recordHistory(tab: BrowserTab) {
        guard !tab.isPrivate, let url = tab.currentURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let title = tab.title.isEmpty ? (url.host ?? url.absoluteString) : tab.title
        history.removeAll { $0.urlString == url.absoluteString }
        history.insert(HistoryItem(title: title, urlString: url.absoluteString), at: 0)
        if history.count > 200 { history = Array(history.prefix(200)) }
        save(history, key: Self.historyKey)
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // MARK: - Messages from injected JS (active tab only drives subtitles)

    private func handle(tab: BrowserTab, message: [String: Any]) {
        guard let type = message["type"] as? String else { return }
        let isActive = tab.id == activeTabID
        switch type {
        case "stream":
            guard isActive,
                  let raw = message["url"] as? String,
                  let url = URL(string: raw),
                  raw.lowercased().contains(".m3u8") else { return }
            engine.setStream(url)
        case "video":
            var state = tab.videoState
            if let t = message["currentTime"] as? Double { state.currentTime = t }
            if let d = message["duration"] as? Double, d.isFinite { state.duration = d }
            if let p = message["paused"] as? Bool { state.paused = p }
            if let s = message["src"] as? String { state.src = s }
            tab.videoState = state
            guard isActive else { return }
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

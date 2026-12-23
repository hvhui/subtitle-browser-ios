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

struct AddressSuggestion: Identifiable, Equatable {
    enum Kind { case direct, search, bookmark, history }
    let id = UUID()
    var kind: Kind
    var title: String
    var subtitle: String
    var url: URL
    var symbol: String {
        switch kind {
        case .direct: return "globe"
        case .search: return "magnifyingglass"
        case .bookmark: return "book.fill"
        case .history: return "clock"
        }
    }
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
    @Published var siteMode: SiteMode

    static let mobileUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    var videoState = VideoState()
    private var failedURL: URL?
    private var pendingURL: URL?
    private var isAttached = false

    /// Callbacks wired by BrowserModel.
    var onMessage: ((BrowserTab, [String: Any]) -> Void)?
    var onDidFinish: ((BrowserTab) -> Void)?
    var onStateChange: ((BrowserTab) -> Void)?
    var onBlockedScheme: ((BrowserTab, String) -> Void)?

    init(isPrivate: Bool, siteMode: SiteMode = .mobile) {
        self.isPrivate = isPrivate
        self.siteMode = siteMode
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.preferredContentMode =
            siteMode == .desktop ? .desktop : .mobile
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
        applyUserAgent()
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

    private func applyUserAgent() {
        webView.customUserAgent = siteMode == .desktop
            ? Self.desktopUserAgent : Self.mobileUserAgent
    }

    /// Page-menu behaviour: switch UA + content mode, then reload
    /// so the site serves the other layout. No-op reload on start page.
    func setSiteMode(_ mode: SiteMode) {
        guard mode != siteMode else { return }
        siteMode = mode
        applyUserAgent()
        if hasStartedNavigation {
            errorMessage = nil
            webView.reloadFromOrigin()
        }
        onStateChange?(self)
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

    // Preferences overload: also pins mobile/desktop content mode.
    // (Implementing this replaces the plain decidePolicyFor variant.)
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.preferredContentMode = siteMode == .desktop ? .desktop : .mobile
        guard let url = navigationAction.request.url,
              let scheme = url.scheme?.lowercased() else {
            decisionHandler(.allow, preferences)
            return
        }
        if navigationAction.shouldPerformDownload {
            // Downloads would leave the page; stay put instead.
            decisionHandler(.cancel, preferences)
            return
        }
        if ["http", "https", "about", "data", "blob", "file"].contains(scheme) {
            // Normal web navigation (incl. http redirects / login
            // flows) is untouched. Note: universal links to https
            // URLs load in-page in WKWebView; only custom app
            // schemes can force-jump out, and those are cancelled.
            decisionHandler(.allow, preferences)
        } else {
            // bilibili://, intent://, itms-apps://, tel:, mailto: …
            // Sites love auto-redirecting to their app; cancel and
            // stay on the web page.
            Task { @MainActor in self.onBlockedScheme?(self, scheme) }
            decisionHandler(.cancel, preferences)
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
            let scheme = url.scheme?.lowercased() ?? ""
            if ["http", "https", "about", "data", "blob"].contains(scheme) {
                Task { @MainActor in self.load(url) }
            } else {
                Task { @MainActor in self.onBlockedScheme?(self, scheme) }
            }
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
    @Published var showQuickSettings = false
    /// Wired by ContentView (owns the AppStorage subtitle settings).
    var onQuickSetting: ((String, String) -> Void)?

    let engine = SubtitleEngine()
    let pageFetch = PageFetchBridge()
    weak var translator: TranslationService? {
        didSet { engine.translator = translator }
    }

    private var cancellables: Set<AnyCancellable> = []
    private static let bookmarksKey = "curtain.bookmarks"
    private static let historyKey = "curtain.history"
    private static let searchEngineKey = "curtain.searchEngine"
    private static let defaultSiteModeKey = "curtain.defaultSiteMode"

    @Published var searchEngine: SearchEngine = .bing {
        didSet { UserDefaults.standard.set(searchEngine.rawValue, forKey: Self.searchEngineKey) }
    }
    @Published var defaultSiteMode: SiteMode = .mobile {
        didSet { UserDefaults.standard.set(defaultSiteMode.rawValue, forKey: Self.defaultSiteModeKey) }
    }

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
        if let raw = UserDefaults.standard.string(forKey: Self.searchEngineKey),
           let engine = SearchEngine(rawValue: raw) { searchEngine = engine }
        if let raw = UserDefaults.standard.string(forKey: Self.defaultSiteModeKey),
           let mode = SiteMode(rawValue: raw) { defaultSiteMode = mode }
        bookmarks = Self.load([BookmarkItem].self, key: Self.bookmarksKey) ?? []
        history = Self.load([HistoryItem].self, key: Self.historyKey) ?? []
        engine.currentTimeProvider = { [weak self] in
            self?.videoState.currentTime ?? 0
        }
        engine.pageURLProvider = { [weak self] in
            self?.activeTab.currentURL
        }
        // Stream downloads must look like the page's own requests:
        // same UA as the tab's mobile/desktop mode, plus the tab's
        // cookies (private tabs use their non-persistent store).
        engine.userAgentProvider = { [weak self] in
            guard let self else { return BrowserTab.mobileUserAgent }
            return self.activeTab.siteMode == .desktop
                ? BrowserTab.desktopUserAgent : BrowserTab.mobileUserAgent
        }
        engine.cookieProvider = { [weak self] url in
            guard let self else { return [] }
            let store = self.activeTab.webView.configuration
                .websiteDataStore.httpCookieStore
            let cookies = await withCheckedContinuation { cont in
                store.getAllCookies { cont.resume(returning: $0) }
            }
            guard let host = url.host?.lowercased() else { return [] }
            return cookies.filter { cookie in
                let domain = cookie.domain.lowercased()
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return host == domain || host.hasSuffix("." + domain)
            }
        }
        // In-page fetching: page fetches the stream itself when
        // the CDN 403s native downloads (see PageFetch.swift).
        pageFetch.evaluate = { [weak self] js in
            self?.activeTab.webView.evaluateJavaScript(js, completionHandler: nil)
        }
        engine.pageFetchProvider = { [weak self] url, rangeStart, rangeEnd, maxBytes in
            guard let self else {
                throw NSError(domain: "PageFetch", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "页面已关闭"])
            }
            return try await self.pageFetch.fetch(
                url: url, rangeStart: rangeStart, rangeEnd: rangeEnd,
                maxBytes: maxBytes,
                fileExtension: url.pathExtension.isEmpty ? "bin" : url.pathExtension)
        }
        engine.pageCaptureProvider = { [weak self] seconds in
            guard let self else {
                throw NSError(domain: "PageFetch", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "页面已关闭"])
            }
            return try await self.pageFetch.captureAudio(seconds: seconds)
        }
        engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        let first = makeTab(isPrivate: false)
        tabs = [first]
        activeTabID = first.id
    }

    private func makeTab(isPrivate: Bool) -> BrowserTab {
        let tab = BrowserTab(isPrivate: isPrivate, siteMode: defaultSiteMode)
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
        tab.onBlockedScheme = { [weak self] tab, scheme in
            guard let self, tab.id == self.activeTabID else { return }
            self.pageStatus = "已拦截跳转到 App（\(scheme)://），留在网页版"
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
        pageFetch.cancelAll()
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
        guard let url = Self.resolveAddress(text, engine: searchEngine) else {
            pageStatus = "链接格式不对"
            return
        }
        open(url: url)
    }

    /// Safari-style address handling. A pasted URL must NEVER go
    /// to search. Examples (all open directly):
    ///   https://missav01.com/dm3/en/homa-077  -> as-is
    ///   看这个 https://example.com/a?b=1。     -> extracted, 。stripped
    ///   www.bilibili.com/video/BV1xx/         -> https://www.…
    ///   bilibili.com:443/video                -> https://bilibili.com:443/video
    ///   example.com/%E4%B8%AD%E6%96%87        -> percent-encoding kept
    ///   example.com/中文 路径                  -> encoded, opened
    ///   localhost:8080/x                      -> https://localhost:8080/x
    /// Only plain words (spaces, or no dot-TLD) become a search:
    ///   epic 游戏商城 / bilibili / 怎么下载     -> search engine
    static func looksLikeHost(_ text: String) -> Bool {
        extractURL(from: text) != nil
    }

    static func extractURL(from raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // 1) Full http(s) URL anywhere in pasted text wins.
        if let range = text.range(of: #"https?://[^\s<>"']+"#,
                                  options: [.regularExpression, .caseInsensitive]) {
            text = String(text[range])
        } else if text.contains(" ") || text.contains("\t") || text.contains("\n") {
            // 2) Multi-word paste: look for a bare domain token.
            let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let token = tokens.first(where: { isBareDomain($0) }) else { return nil }
            text = token
        } else if !isBareDomain(text) {
            return nil
        }
        // Strip trailing sentence punctuation (ASCII + CJK), but
        // keep a closing paren that balances an opening one.
        let trailing: Set<Character> = [".", ",", ";", ":", "!", "?",
                                        "。", "，", "；", "：", "！", "？",
                                        "、", "…", "\"", "'", "”", "’"]
        while let last = text.last, trailing.contains(last) { text.removeLast() }
        while text.hasSuffix(")") && !text.contains("(") { text.removeLast() }
        while text.hasSuffix("）") && !text.contains("（") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        if !text.lowercased().hasPrefix("http://") && !text.lowercased().hasPrefix("https://") {
            text = "https://" + text
        }
        if let url = URL(string: text), url.host != nil { return url }
        // Non-ASCII path/query etc: percent-encode unsafe chars only,
        // preserving existing %XX and URL structure characters.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: "%:@/[]")
        if let encoded = text.addingPercentEncoding(withAllowedCharacters: allowed),
           let url = URL(string: encoded), url.host != nil {
            return url
        }
        return nil
    }

    private static func isBareDomain(_ token: String) -> Bool {
        var hostPart = token.split(separator: "/").first.map(String.init) ?? token
        hostPart = hostPart.split(separator: "?").first.map(String.init) ?? hostPart
        hostPart = hostPart.split(separator: "#").first.map(String.init) ?? hostPart
        if let at = hostPart.lastIndex(of: "@") {
            hostPart = String(hostPart[hostPart.index(after: at)...])
        }
        let hostOnly = hostPart.split(separator: ":").first.map(String.init) ?? hostPart
        if hostOnly == "localhost" { return true }
        // IPv4
        let octets = hostOnly.split(separator: ".")
        if octets.count == 4 && octets.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
            return true
        }
        guard hostOnly.contains("."),
              let tld = hostOnly.split(separator: ".").last,
              tld.count >= 2,
              tld.allSatisfy({ $0.isLetter }) else { return false }
        // Host labels: letters/digits/hyphen/underscore, no leading dot.
        return !hostOnly.hasPrefix(".") && hostOnly.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_"
        }
    }

    static func resolveAddress(_ raw: String, engine: SearchEngine = .bing) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = extractURL(from: text) { return url }
        return engine.searchURL(query: text)
    }

    func open(url: URL) {
        pageFetch.cancelAll()
        engine.reset()
        activeTab.videoState = VideoState()
        videoState = VideoState()
        pageStatus = "正在打开…"
        activeTab.load(url)
    }

    /// Switch active tab mobile/desktop; also becomes the default
    /// for new tabs (persisted), like Safari remembering the choice.
    func setSiteMode(_ mode: SiteMode) {
        defaultSiteMode = mode
        activeTab.setSiteMode(mode)
        pageStatus = mode == .desktop ? "已切换电脑版网站" : "已切换手机版网站"
        objectWillChange.send()
    }

    /// Address-bar autocomplete. ONLY after the user types:
    /// empty field shows nothing (no recent searches/opens list).
    func suggestions(for rawQuery: String) -> [AddressSuggestion] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var result: [AddressSuggestion] = []
        var seen = Set<String>()
        func append(_ item: AddressSuggestion) {
            guard seen.insert(item.url.absoluteString).inserted else { return }
            result.append(item)
        }
        if let url = Self.extractURL(from: query) {
            append(AddressSuggestion(kind: .direct, title: query,
                                     subtitle: "直接打开网址", url: url))
        }
        if let url = searchEngine.searchURL(query: query) {
            append(AddressSuggestion(kind: .search, title: query,
                                     subtitle: "\(searchEngine.label)搜索", url: url))
        }
        let lower = query.lowercased()
        for item in bookmarks where item.title.lowercased().contains(lower)
            || item.host.lowercased().contains(lower)
            || item.urlString.lowercased().contains(lower) {
            if let url = item.url {
                append(AddressSuggestion(kind: .bookmark, title: item.title,
                                         subtitle: item.host, url: url))
            }
        }
        if !isPrivate {
            for item in history where item.title.lowercased().contains(lower)
                || item.host.lowercased().contains(lower)
                || item.urlString.lowercased().contains(lower) {
                if let url = item.url {
                    append(AddressSuggestion(kind: .history, title: item.title,
                                             subtitle: item.host, url: url))
                }
            }
        }
        return Array(result.prefix(8))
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
        if type.hasPrefix("fetch") {
            if isActive { pageFetch.handle(message: message) }
            return
        }
        if isActive, let frame = message["frameHref"] as? String, !frame.isEmpty {
            // Route page-fetch commands to the frame that reported
            // the stream/video (player may live in a subframe).
            pageFetch.targetFrameHref = frame
        }
        switch type {
        case "stream":
            guard isActive,
                  let raw = message["url"] as? String,
                  let url = URL(string: raw) else { return }
            engine.setStream(url)
        case "mse":
            if isActive { engine.noteMSEOnly() }
        case "blocked":
            guard isActive else { return }
            let scheme = message["scheme"] as? String ?? "app"
            pageStatus = "已拦截跳转到 App（\(scheme)://），留在网页版"
        case "quickSetting":
            guard isActive,
                  let key = message["key"] as? String,
                  let value = message["value"] as? String else { return }
            onQuickSetting?(key, value)
        case "video":
            var state = tab.videoState
            if let t = message["currentTime"] as? Double { state.currentTime = t }
            if let d = message["duration"] as? Double, d.isFinite { state.duration = d }
            if let p = message["paused"] as? Bool { state.paused = p }
            if let src = message["src"] as? String { state.src = src }
            if let has = message["hasVideo"] as? Bool { state.hasVideo = has }
            tab.videoState = state
            guard isActive else { return }
            videoState = state
            if let src = message["src"] as? String, !src.isEmpty,
               let url = URL(string: src) {
                engine.setStream(url)
            }
        default:
            break
        }
    }

    // MARK: - Push subtitle into page (fullscreen-safe overlay)

    func pushSubtitleToPage(text: String, fontSize: Double, opacity: Double,
                            delay: Double, mode: String, engine engineRaw: String,
                            buttonVisible: Bool) {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
        let js = """
        window.__curtainSetStyle && window.__curtainSetStyle(\(fontSize), \(opacity), \(delay), '\(mode)', '\(engineRaw)');
        window.__curtainSetSubtitle && window.__curtainSetSubtitle('\(escaped)');
        window.__curtainSetButtonVisible && window.__curtainSetButtonVisible(\(buttonVisible ? "true" : "false"));
        """
        activeTab.webView.evaluateJavaScript(js, completionHandler: nil)
    }
}

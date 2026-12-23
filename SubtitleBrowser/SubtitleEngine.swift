import Foundation
import AVFoundation
import Speech

struct HLSSegment {
    var index: Int
    var url: URL
    var start: Double
    var duration: Double
    var end: Double { start + duration }
}

/// Downloads HLS (.m3u8) segments (or time-slices of a direct
/// MP4/M4A/MP3 file) ahead of playback, extracts audio,
/// runs on-device speech recognition, translates, and publishes cues.
///
/// Honest limits:
/// - Only works when the page exposes an .m3u8 stream we can fetch
///   (no DRM, no Cloudflare/token wall on the CDN).
/// - AVFoundation may refuse some MPEG-TS segments; then that segment
///   is skipped and a note is shown in settings/status.
/// - Subtitles lag real time by at least one segment + recognition.
@MainActor
final class SubtitleEngine: ObservableObject {
    @Published var cues: [SubtitleCue] = []
    @Published var status: String = "还没检测到视频流" {
        didSet {
            statusSince = Date()
            if status != oldValue { appendDiagnostic(status) }
        }
    }
    /// Last 50 timestamped status events for the diagnostic log
    /// (settings → 诊断与自检, copyable). Lets the user send back
    /// exactly where the pipeline stopped instead of guessing.
    @Published private(set) var diagnosticEvents: [String] = []

    func appendDiagnostic(_ message: String) {
        let stamp = Self.diagnosticStamp.string(from: Date())
        let line = "[\(stamp)] \(message)"
        if diagnosticEvents.last == line { return }
        diagnosticEvents.append(line)
        if diagnosticEvents.count > 50 {
            diagnosticEvents.removeFirst(diagnosticEvents.count - 50)
        }
    }

    func clearDiagnosticLog() { diagnosticEvents = [] }

    private static let diagnosticStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    /// When `status` last changed; pill shows elapsed so a stuck
    /// stage is visible instead of silently hanging.
    private(set) var statusSince = Date()
    @Published var streamURL: URL?
    /// Short phase for the status pill: 检测视频流中 / 已检测到 /
    /// 识别中 / 失败原因. `status` keeps the longer explanation.
    @Published var phase: String = "检测视频流中"
    @Published var isMSEOnly = false

    var translator: TranslationService?
    var sourceLanguage: SourceLanguage = .japanese
    var recognitionEngine: RecognitionEngine = .whisperJapanese
    let whisper = WhisperService()
    /// Provided by BrowserModel: current video time in seconds.
    var currentTimeProvider: () -> Double = { 0 }
    var pageURLProvider: () -> URL? = { nil }
    /// UA matching the active tab's mobile/desktop mode.
    var userAgentProvider: () -> String = {
        "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
    }
    /// Cookies from the active tab's WKHTTPCookieStore for a URL.
    var cookieProvider: (URL) async -> [HTTPCookie] = { _ in [] }
    /// In-page fetch (page downloads the stream itself, chunks it
    /// back). Primary fallback when the CDN 403s native requests.
    var pageFetchProvider: (URL, Int64?, Int64?, Int64) async throws -> PageFetchResult = {
        _, _, _, _ in
        throw NSError(domain: "PageFetch", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "页面内抓取未接线"])
    }
    /// Last resort: in-page captureStream/MediaRecorder audio.
    var pageCaptureProvider: (Double) async throws -> PageFetchResult = { _ in
        throw NSError(domain: "PageFetch", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "页面内录音未接线"])
    }

    private var segments: [HLSSegment] = []
    private var processed: Set<Int> = []
    private var worker: Task<Void, Never>?
    private var speechAuthorized = false
    private var directDuration: Double = 0
    private var failedSegments = 0
    private var succeededSegments = 0
    /// All stream candidates seen on the page, best first. If the
    /// active one keeps failing extraction, fall through to the next
    /// instead of dead-ending (pages often expose several CDNs).
    private var candidates: [URL] = []
    private var triedCandidates: Set<URL> = []
    private var consecutiveFailures = 0
    /// Cached full download of a direct file (fallback path), keyed
    /// by stream URL. Reused for every slice; deleted on reset.
    private var cachedFile: (url: URL, file: URL)?

    var isDirectMedia: Bool {
        guard let streamURL else { return false }
        return ["mp4", "m4a", "mp3", "mov"].contains(streamURL.pathExtension.lowercased())
    }
    var isDASH: Bool { streamURL?.pathExtension.lowercased() == "mpd" }

    // MARK: - Public

    /// Priority: HLS > direct media > DASH. Every candidate is
    /// remembered; a better one takes over, and if the active one
    /// fails extraction repeatedly the next candidate is tried.
    func setStream(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "m4s" {
            if streamURL == nil {
                phase = "检测视频流中"
                status = "只检测到 DASH 分片（.m4s），还在找完整流地址…"
            }
            return
        }
        guard ["m3u8", "mp4", "m4a", "mp3", "mov", "mpd"].contains(ext) else { return }
        if !candidates.contains(url) {
            candidates.append(url)
            candidates.sort { Self.priority($0) > Self.priority($1) }
        }
        if streamURL == url { return }
        if let current = streamURL,
           Self.priority(url) <= Self.priority(current),
           consecutiveFailures < 2 {
            return // keep current; candidate kept as fallback
        }
        activate(url)
    }

    private static func priority(_ url: URL) -> Int {
        switch url.pathExtension.lowercased() {
        case "m3u8": return 3
        case "mp4", "m4a", "mp3", "mov": return 2
        case "mpd": return 1
        default: return 0
        }
    }

    private func activate(_ url: URL) {
        triedCandidates.insert(url)
        streamURL = url
        isMSEOnly = false
        segments = []
        processed = []
        failedSegments = 0
        consecutiveFailures = 0
        let ext = url.pathExtension.lowercased()
        phase = "已检测到视频流"
        status = isDASH
            ? "检测到 DASH 流（.mpd），尝试解析分片…"
            : "检测到视频流（.\(ext)），正在准备识别…"
        if recognitionEngine.isWhisper {
            let engine = recognitionEngine
            Task { [weak self] in
                do { try await self?.whisper.prepare(engine: engine) }
                catch { self?.status = "Whisper 模型没准备好，先用苹果识别：\(error.localizedDescription)" }
            }
        }
        startWorker()
    }

    /// Switch to the next untried candidate after repeated failure.
    /// Returns true if a switch happened.
    @discardableResult
    private func tryNextCandidate(reason: String) -> Bool {
        guard let next = candidates.first(where: { !triedCandidates.contains($0) }) else {
            return false
        }
        status = "\(reason)，换一个流地址重试（.\(next.pathExtension.lowercased())）…"
        activate(next)
        return true
    }

    func noteMSEOnly() {
        guard streamURL == nil else { return }
        isMSEOnly = true
        phase = "检测视频流中"
        status = "播放器用 MSE/blob 喂视频，还没找到可下载的流地址（DRM 站可能没有）"
    }

    func reset() {
        worker?.cancel()
        worker = nil
        streamURL = nil
        isMSEOnly = false
        segments = []
        processed = []
        cues = []
        candidates = []
        triedCandidates = []
        consecutiveFailures = 0
        if let cachedFile { try? FileManager.default.removeItem(at: cachedFile.file) }
        cachedFile = nil
        phase = "检测视频流中"
        status = "还没检测到视频流，播放视频后自动检测"
    }

    func cue(at time: Double) -> SubtitleCue? {
        // Exact range first.
        if let hit = cues.last(where: { time >= $0.start && time <= $0.end }) {
            return hit
        }
        // Otherwise keep the most recent cue for a few seconds.
        if let last = cues.last(where: { $0.end <= time && time - $0.end < 20 }) {
            return last
        }
        return nil
    }

    // MARK: - Worker

    private func startWorker() {
        worker?.cancel()
        worker = Task { [weak self] in
            guard let self else { return }
            await self.requestSpeechAuthorization()
            while !Task.isCancelled {
                do {
                    if self.segments.isEmpty {
                        if self.isDirectMedia {
                            try await self.prepareDirectMedia()
                        } else {
                            try await self.loadPlaylist()
                        }
                    }
                    guard let next = self.nextSegment() else {
                        // Live playlist may grow; refresh occasionally.
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        if self.segments.count > 0 && !self.isDirectMedia {
                            try? await self.loadPlaylist(appendOnly: true)
                        }
                        continue
                    }
                    let now = self.currentTimeProvider()
                    if next.start > now + 45 {
                        // Don't run too far ahead of playback.
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        continue
                    }
                    self.processed.insert(next.index)
                    await self.process(segment: next)
                } catch {
                    if self.tryNextCandidate(
                        reason: "读取视频流失败：\(error.localizedDescription)") {
                        return // new worker started by activate()
                    }
                    self.phase = "读取视频流失败"
                    self.status = "读取视频流失败：\(error.localizedDescription)"
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    private func nextSegment() -> HLSSegment? {
        let now = currentTimeProvider()
        return segments.first { !processed.contains($0.index) && $0.end > now - 3 }
    }

    // MARK: - HLS playlist

    /// Headers that make a download look like the page's own
    /// request: tab UA, Referer = page, Origin, and the tab's
    /// cookies for the stream host. CDNs commonly 403 without these.
    private func requestHeaders(for url: URL) async -> [String: String] {
        var headers = ["User-Agent": userAgentProvider(),
                       "Accept": "*/*"]
        if let page = pageURLProvider() {
            headers["Referer"] = page.absoluteString
            if let scheme = page.scheme, let host = page.host {
                headers["Origin"] = "\(scheme)://\(host)"
            }
        }
        let cookies = await cookieProvider(url)
        if !cookies.isEmpty {
            headers["Cookie"] = cookies
                .map { "\($0.name)=\($0.value)" }
                .joined(separator: "; ")
        }
        return headers
    }

    private func makeRequest(_ url: URL, method: String = "GET",
                             range: String? = nil) async -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (key, value) in await requestHeaders(for: url) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        return request
    }

    private static func httpError(_ code: Int, what: String) -> NSError {
        let hint: String
        switch code {
        case 401, 403: hint = "无权限（CDN 拒绝，可能需要 Referer/Cookie 或链接已过期）"
        case 404, 410: hint = "地址不存在或已过期"
        case 416: hint = "服务器不支持范围请求"
        case 429: hint = "请求太频繁被限流"
        case 500...599: hint = "服务器错误"
        default: hint = "请求被拒绝"
        }
        return NSError(domain: "StreamHTTP", code: code,
                       userInfo: [NSLocalizedDescriptionKey:
                                  "\(what) HTTP \(code)：\(hint)"])
    }

    private func fetchText(_ url: URL) async throws -> String {
        do {
            let (data, response) = try await URLSession.shared.data(for: await makeRequest(url))
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                throw Self.httpError(http.statusCode, what: "分片列表")
            }
            return String(decoding: data, as: UTF8.self)
        } catch {
            // CDN may 403 native but serve the page itself.
            status = "分片列表原生读取失败，改用页面内抓取…"
            let result = try await pageFetchProvider(url, nil, nil, 4 * 1024 * 1024)
            defer { try? FileManager.default.removeItem(at: result.file) }
            status = "已用\(result.via)拿到分片列表，正在识别…"
            let data = try Data(contentsOf: result.file)
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func loadPlaylist(appendOnly: Bool = false) async throws {
        guard let streamURL else { return }
        var playlistURL = streamURL
        var text = try await fetchText(playlistURL)

        if isDASH {
            segments = parseDASHManifest(text, base: playlistURL)
            phase = segments.isEmpty ? "没读到分片" : "识别中"
            status = segments.isEmpty
                ? "DASH 清单解析不出可用分片（模板/加密流暂不支持），等 HLS 地址…"
                : "已读取 \(segments.count) 个 DASH 分片，正在识别…"
            return
        }

        // Master playlist: pick the lowest-bandwidth variant to save data/time.
        if text.contains("#EXT-X-STREAM-INF") {
            if let variant = parseMasterPlaylist(text, base: playlistURL) {
                playlistURL = variant
                text = try await fetchText(playlistURL)
            }
        }

        let parsed = parseMediaPlaylist(text, base: playlistURL)
        if appendOnly {
            let known = Set(segments.map { $0.url })
            segments.append(contentsOf: parsed.filter { !known.contains($0.url) })
            segments.sort { $0.start < $1.start }
            for i in segments.indices { segments[i].index = i }
        } else {
            segments = parsed
        }
        if segments.isEmpty {
            phase = "没读到分片"
            status = isDASH
                ? "DASH 清单解析不出可用分片（模板/加密流暂不支持），等 HLS 地址…"
                : "分片列表里没有可用分片（可能不是 HLS 或被拦截）"
        } else {
            phase = "识别中"
            status = "已读取 \(segments.count) 个分片，正在识别…"
        }
    }

    private func parseMasterPlaylist(_ text: String, base: URL) -> URL? {
        var best: (bandwidth: Int, url: URL)?
        var pendingBandwidth: Int?
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                if let range = line.range(of: "BANDWIDTH=") {
                    let rest = line[range.upperBound...]
                    let digits = rest.prefix { $0.isNumber }
                    pendingBandwidth = Int(digits)
                } else {
                    pendingBandwidth = Int.max
                }
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let url = URL(string: line, relativeTo: base)?.absoluteURL {
                    let bw = pendingBandwidth ?? Int.max
                    if best == nil || bw < best!.bandwidth {
                        best = (bw, url)
                    }
                }
                pendingBandwidth = nil
            }
        }
        return best?.url
    }

    private func parseMediaPlaylist(_ text: String, base: URL) -> [HLSSegment] {
        var result: [HLSSegment] = []
        var cursor: Double = 0
        var pendingDuration: Double?
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                pendingDuration = Double(value)
            } else if !line.isEmpty, !line.hasPrefix("#") {
                let duration = pendingDuration ?? 6
                if let url = URL(string: line, relativeTo: base)?.absoluteURL {
                    result.append(HLSSegment(index: result.count, url: url,
                                             start: cursor, duration: duration))
                }
                cursor += duration
                pendingDuration = nil
            }
        }
        return result
    }

    // MARK: - Direct media (MP4/M4A/MP3) + DASH

    /// Direct file: probe duration via AVAsset (range requests, no
    /// full download), then slice into 15s recognition windows.
    /// If AVFoundation cannot read it remotely, download the file
    /// (with page headers/cookies) and slice locally.
    private func prepareDirectMedia() async throws {
        guard let streamURL else { return }
        var seconds: Double = 0
        let asset = AVURLAsset(url: streamURL, options: [
            "AVURLAssetHTTPHeaderFieldsKey": await requestHeaders(for: streamURL)
        ])
        if let duration = try? await asset.load(.duration) {
            seconds = CMTimeGetSeconds(duration)
        }
        if !(seconds.isFinite && seconds > 0) {
            // Remote probe failed (often CDN 403): page fetches it
            // itself first, native download second.
            status = "直链远程读取失败，改用页面内抓取…"
            if let local = try? await pageFetchDirectFile(streamURL) {
                let localAsset = AVURLAsset(url: local)
                if let duration = try? await localAsset.load(.duration) {
                    seconds = CMTimeGetSeconds(duration)
                }
            }
            if !(seconds.isFinite && seconds > 0) {
                let probe = try await probeDirect(streamURL)
                status = "页面内抓取也没拿到，改为原生下载后本地提取…"
                let local = try await downloadDirectFile(streamURL, expectedBytes: probe)
                let localAsset = AVURLAsset(url: local)
                if let duration = try? await localAsset.load(.duration) {
                    seconds = CMTimeGetSeconds(duration)
                }
            }
        }
        guard seconds.isFinite, seconds > 0 else {
            phase = "读取视频流失败"
            status = "直链文件读不到时长（可能需要登录/token、DRM 或文件损坏）"
            if tryNextCandidate(reason: status) { return }
            throw NSError(domain: "DirectMedia", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: status])
        }
        directDuration = seconds
        let window = 15.0
        segments = stride(from: 0.0, to: seconds, by: window).enumerated().map { i, start in
            HLSSegment(index: i, url: streamURL, start: start,
                       duration: min(window, seconds - start))
        }
        phase = "识别中"
        status = "直链视频共 \(Int(seconds)) 秒，正在按段识别…"
    }

    /// HEAD probe: surfaces the real HTTP status (403/404/…) and
    /// content length instead of a generic extraction failure.
    private func probeDirect(_ url: URL) async throws -> Int64? {
        let request = await makeRequest(url, method: "HEAD")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode >= 400 {
            throw Self.httpError(http.statusCode, what: "直链")
        }
        let length = http.expectedContentLength
        return length > 0 ? length : nil
    }

    /// Page fetches the direct file itself (credentials include,
    /// chunked back over the bridge) and caches it like a native
    /// download. Cap 300MB; truncated partials are still tried
    /// (moov-at-front files slice fine) but not cached.
    private func pageFetchDirectFile(_ url: URL) async throws -> URL {
        if let cachedFile, cachedFile.url == url,
           FileManager.default.fileExists(atPath: cachedFile.file.path) {
            return cachedFile.file
        }
        phase = "识别中"
        status = "正在用页面内抓取下载直链文件（页面自己请求，绕过 CDN 对原生下载的拒绝）…"
        let result = try await pageFetchProvider(url, nil, nil, 300 * 1024 * 1024)
        status = "已用\(result.via)拿到 \(result.total / 1024 / 1024)MB\(result.truncated ? "（已截断）" : "")，本地提取音频…"
        if !result.truncated {
            if let cachedFile { try? FileManager.default.removeItem(at: cachedFile.file) }
            cachedFile = (url, result.file)
        }
        return result.file
    }

    /// Download a direct file once (headers+cookies, progress in
    /// status) and cache it for all slices. Refuses >300MB.
    private func downloadDirectFile(_ url: URL, expectedBytes: Int64?) async throws -> URL {
        if let cachedFile, cachedFile.url == url,
           FileManager.default.fileExists(atPath: cachedFile.file.path) {
            return cachedFile.file
        }
        let limit: Int64 = 300 * 1024 * 1024
        if let expectedBytes, expectedBytes > limit {
            throw NSError(domain: "DirectMedia", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                            "直链文件约 \(expectedBytes / 1024 / 1024)MB，超过 300MB 不整片下载"])
        }
        phase = "识别中"
        status = expectedBytes.map { "正在下载直链文件（约 \($0 / 1024 / 1024)MB）后本地提取…" }
            ?? "正在下载直链文件后本地提取…"
        let request = await makeRequest(url)
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            try? FileManager.default.removeItem(at: tempURL)
            throw Self.httpError(http.statusCode, what: "直链下载")
        }
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("direct-cache-\(UUID().uuidString).\(ext)")
        try FileManager.default.moveItem(at: tempURL, to: dest)
        if let cachedFile { try? FileManager.default.removeItem(at: cachedFile.file) }
        cachedFile = (url, dest)
        return dest
    }

    /// Minimal DASH: explicit SegmentList/SegmentURL or BaseURL .m4s
    /// lists only. SegmentTemplate ($Number$) and DRM are not handled.
    private func parseDASHManifest(_ text: String, base: URL) -> [HLSSegment] {
        var urls: [URL] = []
        let pattern = #"(?:media|sourceURL|href)="([^"]+\.(?:m4s|mp4|m4a)[^"]*)""#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                if let r = Range(match.range(at: 1), in: text),
                   let url = URL(string: String(text[r]), relativeTo: base)?.absoluteURL,
                   !urls.contains(url) {
                    urls.append(url)
                }
            }
        }
        return urls.enumerated().map { i, url in
            HLSSegment(index: i, url: url, start: Double(i) * 6, duration: 6)
        }
    }

    // MARK: - Segment processing

    private func process(segment: HLSSegment) async {
        status = "处理第 \(Int(segment.start)) 秒片段：提取音频…"
        do {
            if isDirectMedia {
                guard let audioURL = await exportDirectSlice(segment: segment) else {
                    failedSegments += 1
                    consecutiveFailures += 1
                    phase = "识别失败"
                    if consecutiveFailures >= 2,
                       tryNextCandidate(reason: "当前流音频提取连续失败") {
                        return
                    }
                    // status already set to the specific reason
                    // (HTTP code / range / size) by the fallback chain.
                    return
                }
                consecutiveFailures = 0
                defer { try? FileManager.default.removeItem(at: audioURL) }
                await recognizeAndPublish(segment: segment, audioURL: audioURL)
                return
            }
            let fileURL = try await download(segment: segment)
            defer { try? FileManager.default.removeItem(at: fileURL) }

            let audioURL = await extractAudio(from: fileURL) ?? fileURL
            defer {
                if audioURL != fileURL {
                    try? FileManager.default.removeItem(at: audioURL)
                }
            }

            await recognizeAndPublish(segment: segment, audioURL: audioURL)
        } catch {
            failedSegments += 1
            consecutiveFailures += 1
            if consecutiveFailures >= 3, succeededSegments == 0,
               tryNextCandidate(reason: "当前流分片连续失败") {
                return
            }
            phase = succeededSegments > 0 ? "识别中" : "识别失败"
            status = "分片处理失败，跳过一段：\(error.localizedDescription)"
        }
    }

    private func recognizeAndPublish(segment: HLSSegment, audioURL: URL) async {
        guard let text = await recognize(url: audioURL),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            failedSegments += 1
            if succeededSegments == 0 {
                phase = "识别中"
                status = "已检测到流，正在识别（前几段可能没人声或识别为空）…"
            }
            return
        }
        status = "已识别，翻译中…（失败先显示原文）"
        let chinese: String
        if let translator {
            chinese = (try? await withTimeout(8) { await translator.translate(text) }) ?? nil ?? ""
        } else {
            chinese = ""
        }
        // Recognition often finishes after the segment already
        // played; an expired cue would never be seen. Show it
        // late (from now, 8s) instead of dropping it silently.
        let now = currentTimeProvider()
        let displayStart = segment.end < now ? now : segment.start
        let displayEnd = segment.end < now ? now + 8 : segment.end
        cues.append(SubtitleCue(start: displayStart, end: displayEnd,
                                original: text, chinese: chinese))
        cues.sort { $0.start < $1.start }
        if cues.count > 300 { cues.removeFirst(cues.count - 300) }
        succeededSegments += 1
        consecutiveFailures = 0
        phase = "识别中"
        status = "字幕识别中（已出 \(cues.count) 条）"
    }

    /// Export one time window of a direct-media file to m4a.
    /// Chain: 1) remote AVAsset export (headers+cookies);
    /// 2) cached local download, export slice; 3) manual Range
    /// download of a progressive chunk, export slice. On failure
    /// `status` carries the specific reason (HTTP code etc.).
    private func exportDirectSlice(segment: HLSSegment) async -> URL? {
        // Cached local file first if we already have it.
        if let cachedFile, cachedFile.url == segment.url {
            if let out = await exportSlice(asset: AVURLAsset(url: cachedFile.file),
                                           segment: segment) {
                return out
            }
        }
        let remote = AVURLAsset(url: segment.url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": await requestHeaders(for: segment.url)
        ])
        if let out = await exportSlice(asset: remote, segment: segment) {
            return out
        }
        // Remote export failed — page fetches it itself first
        // (primary fallback for CDN 403 on native requests).
        if let local = try? await pageFetchDirectFile(segment.url) {
            if let out = await exportSlice(asset: AVURLAsset(url: local),
                                           segment: segment) {
                return out
            }
            status = "页面内抓取已拿到文件但读不出第 \(Int(segment.start)) 秒音轨，继续原生下载…"
        }
        do {
            let expected = try await probeDirect(segment.url)
            let local = try await downloadDirectFile(segment.url, expectedBytes: expected)
            if let out = await exportSlice(asset: AVURLAsset(url: local),
                                           segment: segment) {
                return out
            }
            status = "直链第 \(Int(segment.start)) 秒音频提取失败：文件已下载但读不出音轨（编码不支持或 DRM）"
            return nil
        } catch let error as NSError where error.domain == "DirectMedia" && error.code == 2 {
            // Too big to download whole: progressive Range chunk
            // from the start through this segment (moov permitting).
            if let out = await exportViaRangeChunk(segment: segment) {
                return out
            }
            status = "直链第 \(Int(segment.start)) 秒音频提取失败：\(error.localizedDescription)，分段下载也读不出"
            return nil
        } catch {
            // Last resort: record the playing audio in-page.
            // Real-time, so only when this segment is near "now".
            if abs(segment.start - currentTimeProvider()) < 25,
               let captured = await captureSlice(segment: segment) {
                return captured
            }
            status = "直链第 \(Int(segment.start)) 秒音频提取失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// captureStream/MediaRecorder in-page recording of the
    /// currently playing audio (segment duration, real-time).
    private func captureSlice(segment: HLSSegment) async -> URL? {
        status = "下载都拿不到，改用页面内录音（captureStream，不影响播放声音，实时录 \(Int(segment.duration)) 秒）…"
        do {
            let result = try await pageCaptureProvider(segment.duration)
            status = "已用\(result.via)录到音频，正在识别…"
            // Normalize to m4a when AVFoundation can read it;
            // otherwise hand the raw file to recognition as-is.
            if let out = await extractAudio(from: result.file) {
                try? FileManager.default.removeItem(at: result.file)
                return out
            }
            return result.file
        } catch {
            status = "页面内录音也失败：\(error.localizedDescription)"
            return nil
        }
    }

    private func exportSlice(asset: AVAsset, segment: HLSSegment) async -> URL? {
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetAppleM4A) else {
            return nil
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("direct-\(UUID().uuidString).m4a")
        session.outputURL = output
        session.outputFileType = .m4a
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: segment.start, preferredTimescale: 600),
            duration: CMTime(seconds: segment.duration, preferredTimescale: 600))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { continuation.resume() }
        }
        if session.status == .completed { return output }
        try? FileManager.default.removeItem(at: output)
        return nil
    }

    /// Manual Range download: bytes from 0 through the end of this
    /// segment (estimated from duration), capped at 128MB.
    private func exportViaRangeChunk(segment: HLSSegment) async -> URL? {
        guard directDuration > 0,
              let total = try? await probeDirect(segment.url),
              total > 0 else { return nil }
        let bytesPerSecond = Double(total) / directDuration
        let wanted = Int64(bytesPerSecond * (segment.end + 5))
        let cap: Int64 = 128 * 1024 * 1024
        let end = min(min(wanted, cap), total) - 1
        guard end > 0 else { return nil }
        let request = await makeRequest(segment.url, range: "bytes=0-\(end)")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 206 || http.statusCode == 200 else {
            return nil
        }
        let ext = segment.url.pathExtension.isEmpty ? "mp4" : segment.url.pathExtension
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("range-\(UUID().uuidString).\(ext)")
        guard (try? data.write(to: file)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        return await exportSlice(asset: AVURLAsset(url: file), segment: segment)
    }

    private func download(segment: HLSSegment) async throws -> URL {
        do {
            let (data, response) = try await URLSession.shared.data(
                for: await makeRequest(segment.url))
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                throw Self.httpError(http.statusCode, what: "分片")
            }
            let ext = segment.url.pathExtension.isEmpty ? "ts" : segment.url.pathExtension
            let fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("segment-\(segment.index)-\(UUID().uuidString).\(ext)")
            try data.write(to: fileURL)
            return fileURL
        } catch {
            // Page fetches the segment itself (CDN 403 fallback).
            let result = try await pageFetchProvider(
                segment.url, nil, nil, 64 * 1024 * 1024)
            status = "分片已用\(result.via)拿到，正在识别…"
            return result.file
        }
    }


    /// Best-effort audio extraction to .m4a. Returns nil if AVFoundation
    /// cannot read the segment (common for raw MPEG-TS).
    private func extractAudio(from fileURL: URL) async -> URL? {
        let asset = AVURLAsset(url: fileURL)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetAppleM4A) else {
            return nil
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-\(UUID().uuidString).m4a")
        session.outputURL = output
        session.outputFileType = .m4a
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        if session.status == .completed {
            return output
        }
        try? FileManager.default.removeItem(at: output)
        // HLS segments are usually MPEG-TS, which AVFoundation
        // cannot open as a local file and Speech/Whisper cannot
        // read at all. Demux the AAC/MP3 audio track out of the
        // TS container ourselves, then export that to m4a.
        if let demuxed = demuxTSAudio(from: fileURL) {
            if demuxed.pathExtension == "m4a" { return demuxed }
            let asset2 = AVURLAsset(url: demuxed)
            if let session2 = AVAssetExportSession(
                asset: asset2, presetName: AVAssetExportPresetAppleM4A) {
                let out2 = FileManager.default.temporaryDirectory
                    .appendingPathComponent("audio-\(UUID().uuidString).m4a")
                session2.outputURL = out2
                session2.outputFileType = .m4a
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    session2.exportAsynchronously { c.resume() }
                }
                if session2.status == .completed {
                    try? FileManager.default.removeItem(at: demuxed)
                    return out2
                }
                try? FileManager.default.removeItem(at: out2)
            }
            return demuxed // raw .aac/.mp3: recognizers can read it
        }
        return nil
    }

    /// Minimal MPEG-TS audio demuxer: parse PAT/PMT to find the
    /// AAC (0x0F) or MP3 (0x03/0x04) elementary stream, collect
    /// its PES payloads, write them as a raw .aac/.mp3 file.
    /// Returns nil when the file is not TS or has no such track
    /// (e.g. LATM/AC-3 audio, which this does not handle).
    private func demuxTSAudio(from fileURL: URL) -> URL? {
        guard let data = try? Data(contentsOf: fileURL),
              data.count >= 188 * 3, data[0] == 0x47 else { return nil }
        let bytes = [UInt8](data)
        var pmtPID: Int? = nil
        var audioPID: Int? = nil
        var audioExt = "aac"
        var payload = Data()
        var offset = 0
        while offset + 188 <= bytes.count {
            defer { offset += 188 }
            guard bytes[offset] == 0x47 else { continue }
            let pusi = bytes[offset + 1] & 0x40 != 0
            let pid = (Int(bytes[offset + 1] & 0x1F) << 8) | Int(bytes[offset + 2])
            let adaptation = (bytes[offset + 3] >> 4) & 0x3
            var pos = offset + 4
            if adaptation == 2 { continue }
            if adaptation == 3 {
                pos += 1 + Int(bytes[pos])
                if pos >= offset + 188 { continue }
            }
            if pid == 0 && pusi {
                // PAT: find first program's PMT PID.
                var q = pos + 1 + Int(bytes[pos]) // pointer field
                guard q + 8 <= offset + 188 else { continue }
                let sectionLength = (Int(bytes[q + 1] & 0x0F) << 8) | Int(bytes[q + 2])
                let end = min(q + 3 + sectionLength - 4, offset + 188)
                q += 8
                while q + 4 <= end {
                    let program = (Int(bytes[q]) << 8) | Int(bytes[q + 1])
                    let p = (Int(bytes[q + 2] & 0x1F) << 8) | Int(bytes[q + 3])
                    if program != 0 { pmtPID = p; break }
                    q += 4
                }
            } else if let pmt = pmtPID, pid == pmt, pusi, audioPID == nil {
                var q = pos + 1 + Int(bytes[pos])
                guard q + 12 <= offset + 188 else { continue }
                let sectionLength = (Int(bytes[q + 1] & 0x0F) << 8) | Int(bytes[q + 2])
                let end = min(q + 3 + sectionLength - 4, offset + 188)
                let programInfoLength = (Int(bytes[q + 10] & 0x0F) << 8) | Int(bytes[q + 11])
                q += 12 + programInfoLength
                while q + 5 <= end {
                    let streamType = bytes[q]
                    let elementaryPID = (Int(bytes[q + 1] & 0x1F) << 8) | Int(bytes[q + 2])
                    let esInfoLength = (Int(bytes[q + 3] & 0x0F) << 8) | Int(bytes[q + 4])
                    if streamType == 0x0F { audioPID = elementaryPID; audioExt = "aac" }
                    if streamType == 0x03 || streamType == 0x04 {
                        audioPID = elementaryPID; audioExt = "mp3"
                    }
                    q += 5 + esInfoLength
                }
            } else if let apid = audioPID, pid == apid {
                var q = pos
                if pusi {
                    // PES header: 00 00 01, stream id, length,
                    // flags, header data length at byte 8.
                    guard q + 9 <= offset + 188,
                          bytes[q] == 0, bytes[q + 1] == 0, bytes[q + 2] == 1
                    else { continue }
                    q += 9 + Int(bytes[q + 8])
                    if q >= offset + 188 { continue }
                }
                payload.append(contentsOf: bytes[q..<(offset + 188)])
            }
        }
        guard payload.count > 1024 else { return nil }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("ts-audio-\(UUID().uuidString).\(audioExt)")
        guard (try? payload.write(to: out)) != nil else { return nil }
        return out
    }

    // MARK: - Speech recognition

    private func requestSpeechAuthorization() async {
        let status = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        speechAuthorized = (status == .authorized)
        if !speechAuthorized {
            self.phase = "识别失败"
            self.status = "语音识别权限未允许，请在系统设置里打开（Whisper 仍可工作）"
        }
    }

    /// Race an operation against a timeout; nil on timeout.
    /// Every recognition stage is bounded so the queue can never
    /// hang on one segment (previously Whisper download/inference
    /// could block indefinitely with a frozen status).
    private func withTimeout<T>(_ seconds: Double,
                                _ op: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: "CurtainTimeout", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "超时（\(Int(seconds))秒）"])
            }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return result
        }
    }

    private func recognize(url: URL) async -> String? {
        if recognitionEngine.isWhisper {
            if !whisper.isReady {
                // Never block a segment on first-time model
                // download; Apple handles it, Whisper joins later.
                let pct = whisper.downloadProgress.map { " \(Int($0 * 100))%" } ?? ""
                status = "Whisper 模型下载/加载中\(pct)，这段先用苹果识别…"
            } else {
                do {
                    status = "Whisper 识别中…"
                    let text = try await withTimeout(25) { [whisper, recognitionEngine, sourceLanguage] in
                        try await whisper.transcribe(
                            audioURL: url, engine: recognitionEngine,
                            languageCode: sourceLanguage.translationCode)
                    }
                    if !text.isEmpty { return text }
                    status = "Whisper 这段没出文字，用苹果识别补上…"
                } catch {
                    status = "Whisper 识别失败/超时，这段用苹果识别：\(error.localizedDescription)"
                }
            }
        } else if recognitionEngine.isCloud {
            do {
                status = "云端识别中…"
                let text = try await withTimeout(20) { [recognitionEngine, sourceLanguage] in
                    try await CloudRecognitionService.transcribe(
                        audioURL: url, engine: recognitionEngine,
                        languageCode: sourceLanguage.translationCode)
                }
                if !text.isEmpty { return text }
                status = "云端识别这段没出文字，用苹果识别补上"
            } catch {
                status = "云端识别失败/超时，这段用苹果识别：\(error.localizedDescription)"
            }
        }
        status = "苹果识别中…"
        return await recognizeApple(url: url)
    }

    /// User-controlled in Settings (「苹果云端识别兜底」),
    /// default OFF: Apple recognition stays strictly on-device
    /// unless the user turns it on. When on, an empty/failed
    /// on-device pass retries once via Apple's server
    /// recognition (the audio snippet is sent to Apple) —
    /// needed when the on-device model for the language is
    /// supported but not installed, which otherwise returns
    /// empty text with no error.
    static var allowAppleServerFallback: Bool {
        UserDefaults.standard.bool(forKey: "allowAppleServerFallback")
    }

    private func recognizeApple(url: URL) async -> String? {
        guard speechAuthorized else {
            status = "语音识别权限未允许（设置里打开后重试）"
            return nil
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: sourceLanguage.rawValue)),
              recognizer.isAvailable else {
            status = "当前语言的语音识别不可用（可能需要下载语言包）"
            return nil
        }
        if recognizer.supportsOnDeviceRecognition {
            let (text, error) = await recognizeAppleOnce(
                recognizer: recognizer, url: url, onDevice: true)
            if let text, !text.isEmpty { return text }
            appendDiagnostic("苹果本机识别为空\(error.map { "：\($0)" } ?? "")")
            if !Self.allowAppleServerFallback {
                status = "苹果本机识别没出文字（日语本机模型可能没装，可在设置打开苹果云端识别兜底）"
                return nil
            }
            status = "本机识别没出文字，改用苹果云端识别这段…"
        }
        let (text, error) = await recognizeAppleOnce(
            recognizer: recognizer, url: url, onDevice: false)
        if let text, !text.isEmpty { return text }
        status = "苹果识别没出文字\(error.map { "：\($0)" } ?? "（这段可能没人声）")"
        return nil
    }

    private func recognizeAppleOnce(
        recognizer: SFSpeechRecognizer, url: URL, onDevice: Bool
    ) async -> (String?, String?) {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<(String?, String?), Never>) in
            var finished = false
            var latest: String? = nil
            let finish: (String?, String?) -> Void = { value, error in
                if !finished {
                    finished = true
                    continuation.resume(returning: (value, error))
                }
            }
            recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    latest = result.bestTranscription.formattedString
                    if result.isFinal { finish(latest, nil); return }
                }
                if let error {
                    finish(latest, error.localizedDescription)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                finish(latest, "识别超时（20秒）")
            }
        }
    }
}

// MARK: - Self-test (isolate pipeline vs site fetch)

/// Result of the built-in subtitle self-test. Shown in settings
/// and copied with the diagnostic log.
struct SelfTestResult {
    var sampleText: String
    var original: String
    var chinese: String
    var engineLabel: String
    var elapsedSeconds: Double
    var stages: [String]
    var error: String?
    var succeeded: Bool { error == nil && !original.isEmpty }
}

extension SubtitleEngine {
    /// Synthesize a short speech sample in the current source
    /// language (AVSpeechSynthesizer rendered to a file, no site,
    /// no network fetch), run it through the SAME recognition +
    /// translation pipeline as video segments, publish it as a
    /// cue, and report every stage. If this passes but a site
    /// shows nothing, the problem is fetching that site's audio;
    /// if this fails, the stage log says which stage broke.
    func runSelfTest() async -> SelfTestResult {
        let started = Date()
        var stages: [String] = []
        func stage(_ text: String) {
            let line = String(format: "+%.1fs %@", Date().timeIntervalSince(started), text)
            stages.append(line)
            appendDiagnostic("自检 \(line)")
        }
        let sample = sourceLanguage == .japanese
            ? "こんにちは。これは字幕のテストです。今日はいい天気ですね。"
            : "Hello. This is a subtitle test. The weather is nice today."
        let engineLabel = recognitionEngine.label
            + (recognitionEngine.isWhisper
               ? (whisper.isReady ? "（模型已就绪）" : "（模型未就绪，这次实际用苹果识别）")
               : "")
        stage("开始自检：引擎 \(engineLabel)，原声语言 \(sourceLanguage.label)")
        stage("样本文字：\(sample)")

        await requestSpeechAuthorization()
        stage(speechAuthorized ? "语音识别权限：已允许"
                               : "语音识别权限：未允许（苹果识别会失败，Whisper 不受影响）")
        if recognitionEngine.isWhisper, !whisper.isReady {
            let engine = recognitionEngine
            Task { [weak self] in try? await self?.whisper.prepare(engine: engine) }
            stage("Whisper 模型还没下载/加载完，已在后台准备；本次先验证苹果识别+翻译链路")
        }

        // 1) Synthesize speech to a file.
        var audioURL = await synthesizeSample(sample)
        var synthFailed = false
        if let url = audioURL {
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
            stage("语音合成完成：\(url.lastPathComponent)，\(size / 1024)KB")
            if let m4a = await extractAudio(from: url) {
                try? FileManager.default.removeItem(at: url)
                audioURL = m4a
                stage("已转成 m4a，和视频片段走同一条识别入口")
            } else {
                stage("转 m4a 失败，直接用合成文件识别")
            }
        } else {
            synthFailed = true
            stage("语音合成失败，改用提示音+已知文字验证翻译和显示链路")
            audioURL = Self.makeToneFile()
        }
        guard let audioURL else {
            let result = SelfTestResult(
                sampleText: sample, original: "", chinese: "",
                engineLabel: engineLabel,
                elapsedSeconds: Date().timeIntervalSince(started),
                stages: stages, error: "生成测试音频失败")
            stage("自检失败：生成测试音频失败")
            return result
        }
        defer { try? FileManager.default.removeItem(at: audioURL) }

        // 2) Recognize through the real pipeline.
        status = "自检识别中…"
        let recognized = await recognize(url: audioURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if synthFailed {
            stage("提示音识别结果：\(recognized.isEmpty ? "（空，符合预期）" : recognized)")
        } else {
            stage(recognized.isEmpty
                  ? "识别结果为空——识别链路有问题（看上面权限/引擎状态）"
                  : "识别原文：\(recognized)")
        }

        // 3) Translate (known sample text if synthesis failed, so
        //    translation/display still get verified end to end).
        let toTranslate = recognized.isEmpty ? sample : recognized
        var chinese = ""
        var error: String?
        if let translator {
            chinese = (try? await withTimeout(8) { await translator.translate(toTranslate) }) ?? nil ?? ""
            stage(chinese.isEmpty
                  ? "翻译为空：\(translator.statusNote)（语言包没下好时先显示原文）"
                  : "翻译中文：\(chinese)")
        } else {
            stage("翻译服务未接线")
        }
        if !synthFailed, recognized.isEmpty {
            error = "识别没出文字"
        } else if chinese.isEmpty {
            error = "翻译没出中文（先看原文，语言包可能没下载）"
        }

        // 4) Publish as a real cue so it shows as a subtitle.
        let now = currentTimeProvider()
        let original = recognized.isEmpty ? sample : recognized
        cues.append(SubtitleCue(start: now, end: now + 12,
                                original: original, chinese: chinese))
        cues.sort { $0.start < $1.start }
        phase = "自检"
        status = error == nil
            ? "自检通过：识别+翻译链路正常，网站没字幕就是取不到那个站的音频"
            : "自检未完全通过：\(error!)"
        stage(status)
        return SelfTestResult(
            sampleText: sample, original: original, chinese: chinese,
            engineLabel: engineLabel,
            elapsedSeconds: Date().timeIntervalSince(started),
            stages: stages, error: error)
    }

    /// Render AVSpeechSynthesizer output to a .caf file via
    /// `write(_:toBufferCallback:)`. Nil on no voice / timeout /
    /// empty output. Does not play through the speaker.
    private func synthesizeSample(_ text: String) async -> URL? {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: sourceLanguage.rawValue)
        utterance.rate = 0.45
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("selftest-\(UUID().uuidString).caf")
        let synthesizer = AVSpeechSynthesizer()
        let ok: Bool = await withCheckedContinuation { continuation in
            var finished = false
            var file: AVAudioFile?
            let finish: (Bool) -> Void = { value in
                if !finished {
                    finished = true
                    continuation.resume(returning: value)
                }
            }
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else {
                    finish(false)
                    return
                }
                if pcm.frameLength == 0 {
                    finish(file != nil)
                    return
                }
                do {
                    if file == nil {
                        file = try AVAudioFile(forWriting: output,
                                               settings: pcm.format.settings)
                    }
                    try file?.write(from: pcm)
                } catch {
                    finish(false)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                finish(false)
            }
            // Keep the synthesizer alive until a finish path runs;
            // the timeout above bounds this.
            DispatchQueue.global().asyncAfter(deadline: .now() + 21) {
                _ = synthesizer
            }
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: output.path))?[.size] as? NSNumber)?.intValue ?? 0
        guard ok, size > 10_240 else {
            try? FileManager.default.removeItem(at: output)
            return nil
        }
        return output
    }

    /// 1s 440Hz WAV, fallback sample when speech synthesis is
    /// unavailable. Recognition should return empty for it; the
    /// known sample text still exercises translation + display.
    private static func makeToneFile() -> URL? {
        let sampleRate = 16_000
        let frames = sampleRate
        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        let byteCount = frames * 2
        data.append("RIFF".data(using: .ascii)!)
        appendLE(UInt32(36 + byteCount))
        data.append("WAVEfmt ".data(using: .ascii)!)
        appendLE(UInt32(16))          // fmt chunk size
        appendLE(UInt16(1))           // PCM
        appendLE(UInt16(1))           // mono
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2))           // block align
        appendLE(UInt16(16))          // bits per sample
        data.append("data".data(using: .ascii)!)
        appendLE(UInt32(byteCount))
        for i in 0..<frames {
            let value = Int16(8_000 * sin(2 * Double.pi * 440 * Double(i) / Double(sampleRate)))
            appendLE(value)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("selftest-tone-\(UUID().uuidString).wav")
        return (try? data.write(to: url)) != nil ? url : nil
    }
}

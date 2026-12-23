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

/// Downloads HLS (.m3u8) segments ahead of playback, extracts audio,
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
    @Published var status: String = "还没检测到视频流"
    @Published var streamURL: URL?

    var translator: TranslationService?
    var sourceLanguage: SourceLanguage = .japanese
    var recognitionEngine: RecognitionEngine = .whisperJapanese
    let whisper = WhisperService()
    /// Provided by BrowserModel: current video time in seconds.
    var currentTimeProvider: () -> Double = { 0 }
    var pageURLProvider: () -> URL? = { nil }

    private var segments: [HLSSegment] = []
    private var processed: Set<Int> = []
    private var worker: Task<Void, Never>?
    private var speechAuthorized = false

    // MARK: - Public

    func setStream(_ url: URL) {
        guard streamURL != url else { return }
        streamURL = url
        segments = []
        processed = []
        cues = []
        status = "检测到视频流，正在读取分片列表…"
        startWorker()
    }

    func reset() {
        worker?.cancel()
        worker = nil
        streamURL = nil
        segments = []
        processed = []
        cues = []
        status = "还没检测到视频流"
    }

    func cue(at time: Double) -> SubtitleCue? {
        // Exact range first.
        if let hit = cues.last(where: { time >= $0.start && time <= $0.end }) {
            return hit
        }
        // Otherwise keep the most recent cue for a few seconds.
        if let last = cues.last(where: { $0.end <= time && time - $0.end < 5 }) {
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
                        try await self.loadPlaylist()
                    }
                    guard let next = self.nextSegment() else {
                        // Live playlist may grow; refresh occasionally.
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        if self.segments.count > 0 {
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

    private func fetchText(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        if let page = pageURLProvider() {
            request.setValue(page.absoluteString, forHTTPHeaderField: "Referer")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "HLS", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)，CDN 拒绝了分片列表请求"])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func loadPlaylist(appendOnly: Bool = false) async throws {
        guard let streamURL else { return }
        var playlistURL = streamURL
        var text = try await fetchText(playlistURL)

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
            status = "分片列表里没有可用分片（可能不是 HLS 或被拦截）"
        } else {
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

    // MARK: - Segment processing

    private func process(segment: HLSSegment) async {
        do {
            let fileURL = try await download(segment: segment)
            defer { try? FileManager.default.removeItem(at: fileURL) }

            let audioURL = await extractAudio(from: fileURL) ?? fileURL
            defer {
                if audioURL != fileURL {
                    try? FileManager.default.removeItem(at: audioURL)
                }
            }

            guard let text = await recognize(url: audioURL),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return
            }
            let chinese = await translator?.translate(text) ?? ""
            let cue = SubtitleCue(start: segment.start, end: segment.end,
                                  original: text, chinese: chinese)
            cues.append(cue)
            cues.sort { $0.start < $1.start }
            // Keep memory bounded on long videos.
            if cues.count > 300 {
                cues.removeFirst(cues.count - 300)
            }
            status = "字幕识别中（已出 \(cues.count) 条）"
        } catch {
            status = "分片处理失败，跳过一段：\(error.localizedDescription)"
        }
    }

    private func download(segment: HLSSegment) async throws -> URL {
        var request = URLRequest(url: segment.url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        if let page = pageURLProvider() {
            request.setValue(page.absoluteString, forHTTPHeaderField: "Referer")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "HLS", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "分片 HTTP \(http.statusCode)"])
        }
        let ext = segment.url.pathExtension.isEmpty ? "ts" : segment.url.pathExtension
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("segment-\(segment.index)-\(UUID().uuidString).\(ext)")
        try data.write(to: fileURL)
        return fileURL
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
        return nil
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
            self.status = "语音识别权限未允许，请在系统设置里打开"
        }
    }

    private func recognize(url: URL) async -> String? {
        if recognitionEngine.isWhisper {
            do {
                let text = try await whisper.transcribe(
                    audioURL: url, engine: recognitionEngine,
                    languageCode: sourceLanguage.translationCode)
                if !text.isEmpty { return text }
            } catch {
                status = "Whisper 识别失败，这段用苹果识别：\(error.localizedDescription)"
            }
        } else if recognitionEngine.isCloud {
            do {
                let text = try await CloudRecognitionService.transcribe(
                    audioURL: url, engine: recognitionEngine,
                    languageCode: sourceLanguage.translationCode)
                if !text.isEmpty { return text }
                status = "云端识别这段没出文字，用苹果识别补上"
            } catch {
                status = "云端识别失败，这段用苹果识别：\(error.localizedDescription)"
            }
        }
        return await recognizeApple(url: url)
    }

    private func recognizeApple(url: URL) async -> String? {
        guard speechAuthorized else { return nil }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: sourceLanguage.rawValue)),
              recognizer.isAvailable else {
            status = "当前语言的语音识别不可用（可能需要下载语言包）"
            return nil
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            var finished = false
            let finish: (String?) -> Void = { value in
                if !finished {
                    finished = true
                    continuation.resume(returning: value)
                }
            }
            recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    finish(result.bestTranscription.formattedString)
                } else if error != nil {
                    finish(result?.bestTranscription.formattedString)
                }
            }
            // Safety timeout so one bad segment cannot stall the queue.
            DispatchQueue.global().asyncAfter(deadline: .now() + 25) {
                finish(nil)
            }
        }
    }
}

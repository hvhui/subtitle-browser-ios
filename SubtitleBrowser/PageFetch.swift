import Foundation
import WebKit

/// Result of an in-page fetch / capture: a reassembled temp file
/// plus how it was obtained (shown in the status pill).
struct PageFetchResult {
    var file: URL
    var total: Int64
    var status: Int
    var via: String
    var contentType: String
    var truncated: Bool
}

/// Native side of the in-page fetching bridge.
///
/// Why: some CDNs (e.g. gaze.red's) 403 every native URLSession /
/// AVFoundation request even with Referer/Cookie/UA, while the
/// page's own player loads the same URL fine (token bound to the
/// page session / TLS fingerprint / Sec-Fetch headers we cannot
/// forge). So native asks the page itself to fetch the stream
/// (credentials:'include'), and the page streams it back in
/// ~256KB base64 chunks over the script-message bridge.
///
/// Routing: the command is first targeted at the frame that
/// reported the stream (player often lives in a subframe; the
/// injected script runs in every frame and subframes listen for
/// postMessage commands from the top frame). If no frame acks
/// within 2.5s, the command is broadcast to all frames and the
/// first frame to start wins; losers get a cancel command.
@MainActor
final class PageFetchBridge {
    /// Set by BrowserModel: evaluate JS in the active tab.
    var evaluate: ((String) -> Void)?
    /// href of the frame that last reported a stream / video.
    var targetFrameHref: String?

    private final class Pending {
        let id: String
        let file: URL
        var handle: FileHandle?
        var continuation: CheckedContinuation<PageFetchResult, Error>?
        var acked = false
        var winnerFrame: String?
        var received: Int64 = 0
        var total: Int64 = 0
        var status: Int = 0
        var via: String = "页面内抓取"
        var contentType: String = ""
        var command: [String: Any] = [:]
        var finished = false
        init(id: String, file: URL) { self.id = id; self.file = file }
    }

    private var pending: [String: Pending] = [:]

    private func send(command: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: command),
              let json = String(data: data, encoding: .utf8) else { return }
        evaluate?("window.__curtainFetchCommand && window.__curtainFetchCommand(\(json));")
    }

    /// Ask the page to fetch `url`. rangeStart/rangeEnd nil = full
    /// file (capped at maxBytes in-page; truncated flag set).
    func fetch(url: URL, rangeStart: Int64? = nil, rangeEnd: Int64? = nil,
               maxBytes: Int64, fileExtension: String) async throws -> PageFetchResult {
        var command: [String: Any] = [
            "kind": "fetch",
            "url": url.absoluteString,
            "maxBytes": maxBytes,
            "targetHref": targetFrameHref ?? "",
            "broadcast": false
        ]
        if let rangeStart, let rangeEnd {
            command["range"] = "bytes=\(rangeStart)-\(rangeEnd)"
        }
        return try await run(command: command, fileExtension: fileExtension,
                             timeout: 90)
    }

    /// Last resort: record the playing video's audio in-page via
    /// captureStream + MediaRecorder only. WebAudio routing is
    /// disabled (it silenced playback).
    /// Real-time: records `seconds` of whatever is playing now.
    func captureAudio(seconds: Double) async throws -> PageFetchResult {
        let command: [String: Any] = [
            "kind": "capture",
            "seconds": seconds,
            "maxBytes": Int64(32 * 1024 * 1024),
            "targetHref": targetFrameHref ?? "",
            "broadcast": false
        ]
        return try await run(command: command, fileExtension: "m4a",
                             timeout: seconds + 15)
    }

    private func run(command: [String: Any], fileExtension: String,
                     timeout: Double) async throws -> PageFetchResult {
        let id = UUID().uuidString
        let ext = fileExtension.isEmpty ? "bin" : fileExtension
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("pagefetch-\(id).\(ext)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let item = Pending(id: id, file: file)
        item.handle = try? FileHandle(forWritingTo: file)
        var cmd = command
        cmd["id"] = id
        item.command = cmd
        pending[id] = item
        send(command: cmd)

        // No ack from the targeted frame -> broadcast to all frames
        // (stream may have been reported by a subframe whose href
        // changed, or the player moved). First to start wins.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, let item = self.pending[id],
                  !item.acked, !item.finished else { return }
            var retry = item.command
            retry["broadcast"] = true
            retry["targetHref"] = ""
            self.send(command: retry)
        }
        // Overall timeout so a dead page cannot stall the queue.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self?.fail(id: id, message: "页面内抓取超时（\(Int(timeout))秒没传完）")
        }

        return try await withCheckedThrowingContinuation { continuation in
            item.continuation = continuation
        }
    }

    private func fail(id: String, message: String) {
        guard let item = pending[id], !item.finished else { return }
        item.finished = true
        pending[id] = nil
        try? item.handle?.close()
        try? FileManager.default.removeItem(at: item.file)
        send(command: ["kind": "cancel", "id": id])
        item.continuation?.resume(throwing: NSError(
            domain: "PageFetch", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]))
    }

    /// Chunk messages from the page (fetchAck/fetchStart/
    /// fetchChunk/fetchDone/fetchError). Returns true if consumed.
    @discardableResult
    func handle(message: [String: Any]) -> Bool {
        guard let type = message["type"] as? String,
              type.hasPrefix("fetch"),
              let id = message["id"] as? String else { return false }
        guard let item = pending[id], !item.finished else { return true }
        let frame = message["frameHref"] as? String ?? ""
        switch type {
        case "fetchAck":
            item.acked = true
        case "fetchStart":
            // First frame to actually start wins; cancel the rest.
            if let winner = item.winnerFrame, winner != frame { return true }
            item.winnerFrame = frame
            item.acked = true
            item.status = message["status"] as? Int ?? 0
            item.total = (message["total"] as? NSNumber)?.int64Value ?? 0
            item.via = message["via"] as? String ?? item.via
            item.contentType = message["contentType"] as? String ?? ""
            send(command: ["kind": "cancelOthers", "id": id, "winner": frame])
        case "fetchChunk":
            if let winner = item.winnerFrame, winner != frame { return true }
            guard let base64 = message["data"] as? String,
                  let data = Data(base64Encoded: base64) else { return true }
            let offset = (message["offset"] as? NSNumber)?.int64Value ?? item.received
            try? item.handle?.seek(toOffset: UInt64(max(0, offset)))
            try? item.handle?.write(contentsOf: data)
            item.received = max(item.received, offset + Int64(data.count))
        case "fetchDone":
            if let winner = item.winnerFrame, winner != frame { return true }
            item.finished = true
            pending[id] = nil
            try? item.handle?.close()
            // Recorded chunks may be webm/mp4 despite .m4a name;
            // rename by reported content type so AVFoundation /
            // Apple recognition see the real container.
            let ctype = (message["contentType"] as? String ?? item.contentType).lowercased()
            let realExt: String? = ctype.contains("webm") ? "webm"
                : (ctype.contains("mp4") ? "mp4"
                : (ctype.contains("mpeg") ? "mp3" : nil))
            var finalFile = item.file
            if let realExt, item.file.pathExtension.lowercased() != realExt {
                let renamed = item.file.deletingPathExtension()
                    .appendingPathExtension(realExt)
                if (try? FileManager.default.moveItem(at: item.file, to: renamed)) != nil {
                    finalFile = renamed
                }
            }
            let result = PageFetchResult(
                file: finalFile,
                total: (message["total"] as? NSNumber)?.int64Value ?? item.received,
                status: message["status"] as? Int ?? item.status,
                via: message["via"] as? String ?? item.via,
                contentType: message["contentType"] as? String ?? item.contentType,
                truncated: message["truncated"] as? Bool ?? false)
            if item.received == 0 {
                try? FileManager.default.removeItem(at: finalFile)
                item.continuation?.resume(throwing: NSError(
                    domain: "PageFetch", code: 2,
                    userInfo: [NSLocalizedDescriptionKey:
                        "页面内抓取没拿到数据（\(result.via)，HTTP \(result.status)）"]))
            } else {
                item.continuation?.resume(returning: result)
            }
        case "fetchError":
            // Only fail fast if the winner (or a targeted frame)
            // errored; a losing frame's error must not kill a
            // fetch another frame may still complete. If nobody
            // has started yet, give broadcast a chance: fail only
            // after ack timeout handled by overall timeout, unless
            // this is already a broadcast attempt.
            let status = message["status"] as? Int ?? 0
            let via = message["via"] as? String ?? "页面内抓取"
            let detail = message["message"] as? String ?? ""
            if item.winnerFrame == frame || item.winnerFrame != nil {
                if item.winnerFrame == frame {
                    fail(id: id, message: "页面内抓取失败（\(via)，HTTP \(status)）：\(detail)")
                }
            } else if (item.command["broadcast"] as? Bool) == true {
                fail(id: id, message: "页面内抓取失败（\(via)，HTTP \(status)）：\(detail)")
            } else {
                // Targeted frame failed: immediately broadcast.
                item.acked = true // stop the ack timer path
                var retry = item.command
                retry["broadcast"] = true
                retry["targetHref"] = ""
                item.command = retry
                send(command: retry)
            }
        default:
            return false
        }
        return true
    }

    func cancelAll() {
        for id in Array(pending.keys) {
            fail(id: id, message: "已取消页面内抓取")
        }
    }
}

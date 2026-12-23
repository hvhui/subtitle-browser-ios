import Foundation
import WhisperKit

/// WhisperKit recognition (best free Japanese option).
///
/// - Japanese: kotoba-whisper-v2.2 CoreML (Japanese-distilled from
///   Whisper large-v3, Apache-2.0) from
///   `yslinear/kotoba-whisper-v2.2-coreml`, folder
///   `kotoba-tech_kotoba-whisper-v2.2` in that repo.
/// - Turbo: Argmax `large-v3-v20240930_626MB` (compressed
///   large-v3-turbo, recommended by Argmax for max accuracy on iOS).
///
/// Models download on first use via WhisperKit's Hugging Face Hub
/// cache and are reused afterwards. Any download/load/inference
/// failure throws so the caller can fall back to Apple speech.
@MainActor
final class WhisperService: ObservableObject {
    @Published var modelStatus: String = "Whisper 模型未加载"
    @Published var downloadProgress: Double? = nil

    /// True only when model is downloaded AND loaded; recognition
    /// must not block on a first-time download (use Apple instead).
    var isReady: Bool { pipe != nil }

    private var pipe: WhisperKit?
    private var loadedEngine: RecognitionEngine?
    private var loadingTask: Task<WhisperKit, Error>?

    private struct Spec {
        var variant: String
        var repo: String
        var displayName: String
    }

    private func spec(for engine: RecognitionEngine) -> Spec? {
        switch engine {
        case .whisperJapanese:
            return Spec(variant: "kotoba-tech_kotoba-whisper-v2.2",
                        repo: "yslinear/kotoba-whisper-v2.2-coreml",
                        displayName: "Whisper 日语模型")
        case .whisperTurbo:
            return Spec(variant: "large-v3-v20240930_626MB",
                        repo: "argmaxinc/whisperkit-coreml",
                        displayName: "Whisper large-v3-turbo 模型")
        case .apple, .cloudflare, .groq:
            return nil
        }
    }

    /// Download (first launch, with progress) + load the model.
    /// Safe to call repeatedly; concurrent calls share one load.
    func prepare(engine: RecognitionEngine) async throws {
        _ = try await loadPipe(engine: engine)
    }

    private func loadPipe(engine: RecognitionEngine) async throws -> WhisperKit {
        if let pipe, loadedEngine == engine { return pipe }
        if let loadingTask { return try await loadingTask.value }
        guard let spec = spec(for: engine) else {
            throw NSError(domain: "Whisper", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "苹果引擎不需要 Whisper 模型"])
        }
        let task = Task<WhisperKit, Error> { [weak self] in
            guard let self else { throw CancellationError() }
            self.modelStatus = "正在下载\(spec.displayName)（第一次较慢，建议 Wi-Fi）…"
            self.downloadProgress = 0
            let folder = try await WhisperKit.download(
                variant: spec.variant,
                from: spec.repo,
                progressCallback: { progress in
                    Task { @MainActor [weak self] in
                        self?.downloadProgress = progress.fractionCompleted
                    }
                }
            )
            self.downloadProgress = nil
            self.modelStatus = "正在加载\(spec.displayName)…"
            let config = WhisperKitConfig(model: spec.variant,
                                          modelRepo: spec.repo,
                                          modelFolder: folder.path,
                                          download: false)
            let pipe = try await WhisperKit(config)
            self.pipe = pipe
            self.loadedEngine = engine
            self.modelStatus = "\(spec.displayName)已就绪（本机离线识别）"
            return pipe
        }
        loadingTask = task
        defer { loadingTask = nil }
        do {
            return try await task.value
        } catch {
            downloadProgress = nil
            modelStatus = "Whisper 模型下载/加载失败，已退回苹果识别：\(error.localizedDescription)"
            throw error
        }
    }

    /// Transcribe one audio segment file to source-language text.
    func transcribe(audioURL: URL, engine: RecognitionEngine,
                    languageCode: String) async throws -> String {
        let pipe = try await loadPipe(engine: engine)
        let options = DecodingOptions(task: .transcribe,
                                      language: languageCode,
                                      temperature: 0,
                                      skipSpecialTokens: true,
                                      withoutTimestamps: true)
        let results = try await pipe.transcribe(audioPath: audioURL.path,
                                                decodeOptions: options)
        return results.map(\.text).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

import Foundation
#if canImport(Translation)
import Translation
#endif

/// Wraps Apple's Translation framework (iOS 17.4+).
/// The actual `TranslationSession` is created by SwiftUI's
/// `.translationTask` modifier in ContentView and handed to us here.
/// If the framework / language pack is unavailable, `translate`
/// returns nil and the UI falls back to showing the original text.
final class TranslationService: ObservableObject {
    /// Stored as Any because TranslationSession requires iOS 17.4+.
    private var sessionBox: Any?
    @Published var isReady: Bool = false
    @Published var statusNote: String = "翻译未就绪（需要下载语言包时系统会提示）"

    func attach(session: Any) {
        DispatchQueue.main.async {
            self.sessionBox = session
            self.isReady = true
            self.statusNote = "翻译已就绪"
        }
    }

    func detach() {
        sessionBox = nil
        isReady = false
    }

    /// Translate one line to Simplified Chinese. Returns nil on failure.
    func translate(_ text: String) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        #if canImport(Translation)
        if #available(iOS 17.4, *), let session = sessionBox as? TranslationSession {
            do {
                let response = try await session.translate(trimmed)
                return response.targetText
            } catch {
                await MainActor.run {
                    self.statusNote = "翻译失败，先显示原文：\(error.localizedDescription)"
                }
                return nil
            }
        }
        #endif
        return nil
    }
}

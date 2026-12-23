import Foundation

enum SubtitleMode: String, CaseIterable, Identifiable {
    case chineseOnly = "只要中文"
    case bilingual = "双语"
    case japaneseOnly = "只要原文"
    var id: String { rawValue }
}

enum SourceLanguage: String, CaseIterable, Identifiable {
    case japanese = "ja-JP"
    case english = "en-US"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .japanese: return "日语"
        case .english: return "英语"
        }
    }
    /// Language code used by the Translation framework.
    var translationCode: String {
        switch self {
        case .japanese: return "ja"
        case .english: return "en"
        }
    }
}

struct SubtitleCue: Identifiable, Equatable {
    let id = UUID()
    /// Seconds on the video timeline.
    var start: Double
    var end: Double
    var original: String
    var chinese: String
}

struct VideoState: Equatable {
    var currentTime: Double = 0
    var duration: Double = 0
    var paused: Bool = true
    var src: String = ""
}

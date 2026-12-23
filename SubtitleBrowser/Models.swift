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
    var hasVideo: Bool = false
}

/// Selectable recognition engine. Default is the Japanese-specialized
/// Whisper model (best free Japanese accuracy, first-launch download).
enum RecognitionEngine: String, CaseIterable, Identifiable {
    case whisperJapanese = "whisperJapanese"
    case whisperTurbo = "whisperTurbo"
    case cloudflare = "cloudflare"
    case groq = "groq"
    case apple = "apple"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .whisperJapanese: return "Whisper 日语（最好）"
        case .whisperTurbo: return "Whisper large-v3-turbo"
        case .cloudflare: return "云端 Cloudflare Whisper"
        case .groq: return "云端 Groq Whisper"
        case .apple: return "苹果系统识别（快）"
        }
    }
    var detail: String {
        switch self {
        case .whisperJapanese:
            return "日语专用 kotoba-whisper，识别最准。第一次用要下载模型（较大，建议 Wi-Fi），之后缓存本机离线用。失败自动退回苹果识别。"
        case .whisperTurbo:
            return "Whisper large-v3-turbo 压缩版约 626MB，日语英语都能识别。第一次用要下载，之后缓存本机。"
        case .cloudflare:
            return "音频片段上传到你自己的 Cloudflare Worker 识别（Workers AI Whisper），不用下载模型、手机不发热。需要先部署 Worker 并在下面填地址和令牌；免费额度有限。失败自动退回苹果识别。"
        case .groq:
            return "音频片段上传到 Groq 云端 Whisper large-v3 识别，速度快。需要自己的 Groq API Key（存钥匙串），免费额度有限。失败自动退回苹果识别。"
        case .apple:
            return "不用下载、速度最快，但日语准确率不如 Whisper。"
        }
    }
}

extension RecognitionEngine {
    var isWhisper: Bool { self == .whisperJapanese || self == .whisperTurbo }
    var isCloud: Bool { self == .cloudflare || self == .groq }
}

/// Selectable search engine for address-bar searches (common in China
/// first). Persisted in UserDefaults by BrowserModel.
enum SearchEngine: String, CaseIterable, Identifiable {
    case bing = "bing"
    case baidu = "baidu"
    case google = "google"
    case duckduckgo = "duckduckgo"
    case sogou = "sogou"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .bing: return "必应 Bing"
        case .baidu: return "百度"
        case .google: return "Google"
        case .duckduckgo: return "DuckDuckGo"
        case .sogou: return "搜狗"
        }
    }
    func searchURL(query: String) -> URL? {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        switch self {
        case .bing: return URL(string: "https://www.bing.com/search?q=\(q)")
        case .baidu: return URL(string: "https://www.baidu.com/s?wd=\(q)")
        case .google: return URL(string: "https://www.google.com/search?q=\(q)")
        case .duckduckgo: return URL(string: "https://duckduckgo.com/?q=\(q)")
        case .sogou: return URL(string: "https://www.sogou.com/web?query=\(q)")
        }
    }
}

/// Mobile vs desktop site, Safari "AA" menu style. Per-tab state;
/// the default for new tabs is persisted.
enum SiteMode: String, CaseIterable, Identifiable {
    case mobile = "mobile"
    case desktop = "desktop"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .mobile: return "手机版网站"
        case .desktop: return "电脑版网站"
        }
    }
}

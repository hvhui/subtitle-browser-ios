import SwiftUI
import UIKit

/// Subtitle settings sheet. Per Apple HIG, standard components
/// (sheet, Form, sliders, segmented pickers, toolbar) adopt Liquid
/// Glass automatically where appropriate; only the custom stepper
/// control buttons use .glass and the primary Done action uses
/// .glassProminent. Content (form rows, subtitle preview) stays on
/// standard materials/system colors, and the preview keeps the
/// user's solid adjustable-opacity background — no glass, no clear
/// variant — for legibility.
struct SettingsView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var translator: TranslationService
    @Environment(\.dismiss) private var dismiss

    @Binding var fontSize: Double
    @Binding var backgroundOpacity: Double
    @Binding var modeRaw: String
    @Binding var delay: Double
    @Binding var sourceLanguageRaw: String
    @Binding var engineRaw: String
    /// Start-page「测试字幕」opens settings with this set; the
    /// self-test runs once on appear.
    @Binding var autoRunSelfTest: Bool

    @State private var workerURL: String = CloudRecognitionService.workerURL
    @State private var workerToken: String = CloudRecognitionService.cloudflareToken
    @State private var groqKey: String = CloudRecognitionService.groqAPIKey
    @AppStorage("allowAppleServerFallback") private var allowAppleServerFallback = false
    @State private var selfTestRunning = false
    @State private var selfTestResult: SelfTestResult?
    @State private var logCopied = false

    var body: some View {
        NavigationStack {
            Form {
                Section("字幕大小") {
                    HStack {
                        Button("−") { fontSize = max(12, fontSize - 1) }
                            .frame(width: 44, height: 44)
                            .buttonStyle(.glass)
                        Slider(value: $fontSize, in: 12...48, step: 1)
                        Button("＋") { fontSize = min(48, fontSize + 1) }
                            .frame(width: 44, height: 44)
                            .buttonStyle(.glass)
                    }
                    Text("\(Int(fontSize))px")
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                    preview
                }

                Section("字幕背景不透明度") {
                    HStack {
                        Button("−") { backgroundOpacity = max(0, backgroundOpacity - 0.05) }
                            .frame(width: 44, height: 44)
                            .buttonStyle(.glass)
                        Slider(value: $backgroundOpacity, in: 0...1, step: 0.01)
                        Button("＋") { backgroundOpacity = min(1, backgroundOpacity + 0.05) }
                            .frame(width: 44, height: 44)
                            .buttonStyle(.glass)
                    }
                    Text("\(Int(backgroundOpacity * 100))%")
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Section("显示") {
                    Picker("字幕模式", selection: $modeRaw) {
                        ForEach(SubtitleMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("原声语言", selection: $sourceLanguageRaw) {
                        ForEach(SourceLanguage.allCases) { lang in
                            Text(lang.label).tag(lang.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("字幕快慢（延迟校准）") {
                    HStack {
                        Button("−") { delay = max(-10, delay - 0.25) }
                            .frame(width: 44, height: 44)
                            .buttonStyle(.glass)
                        Slider(value: $delay, in: -10...10, step: 0.25)
                        Button("＋") { delay = min(10, delay + 0.25) }
                            .frame(width: 44, height: 44)
                            .buttonStyle(.glass)
                    }
                    Text(delay == 0 ? "不偏移" : String(format: "%+.2f 秒", delay))
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Section("识别引擎") {
                    Picker("引擎", selection: $engineRaw) {
                        ForEach(RecognitionEngine.allCases) { engine in
                            Text(engine.label).tag(engine.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                    Text((RecognitionEngine(rawValue: engineRaw) ?? .whisperJapanese).detail)
                        .font(.body)
                        .foregroundStyle(.secondary)
                    Toggle("苹果云端识别兜底", isOn: $allowAppleServerFallback)
                    Text("默认关。打开后，本机识别没出文字时，会把那一小段音频发给苹果云端识别一次；日语本机模型没装在手机上时可能需要它。不打开就只走本机。")
                        .font(.body)
                        .foregroundStyle(.secondary)
                    Text(model.engine.whisper.modelStatus).font(.body)
                    if let progress = model.engine.whisper.downloadProgress {
                        ProgressView(value: progress) {
                            Text("模型下载中 \(Int(progress * 100))%")
                        }
                    }
                }

                if engineRaw == RecognitionEngine.cloudflare.rawValue {
                    Section("Cloudflare Worker") {
                        TextField("Worker 地址 https://…workers.dev", text: $workerURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .onChange(of: workerURL) { _ in
                                CloudRecognitionService.workerURL = workerURL
                            }
                        SecureField("访问令牌（Bearer）", text: $workerToken)
                            .onChange(of: workerToken) { _ in
                                CloudRecognitionService.cloudflareToken = workerToken
                            }
                        Text("音频片段会上传到这个 Worker 识别。令牌存在钥匙串里。Worker 部署方法见工程 README 和 cloudflare-worker/worker.js。")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                }

                if engineRaw == RecognitionEngine.groq.rawValue {
                    Section("Groq") {
                        SecureField("Groq API Key", text: $groqKey)
                            .onChange(of: groqKey) { _ in
                                CloudRecognitionService.groqAPIKey = groqKey
                            }
                        Text("音频片段会上传到 Groq 云端识别。Key 存在钥匙串里，不会写进工程。免费额度有限，用完自动退回苹果识别。")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("浏览器") {
                    Picker("搜索引擎", selection: $model.searchEngine) {
                        ForEach(SearchEngine.allCases) { engine in
                            Text(engine.label).tag(engine)
                        }
                    }
                    Picker("新标签默认网站版本", selection: $model.defaultSiteMode) {
                        ForEach(SiteMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    Text("地址栏输入文字会用所选搜索引擎搜索；输入网址直接打开。当前页面手机版/电脑版切换在地址栏左侧页面菜单（滑杆图标）里，切换后会重新载入。网站自动跳转到 App 会被拦截，留在网页版。")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }

                Section("状态") {
                    Text(model.pageStatus).font(.body)
                    Text(model.engine.status).font(.body)
                    Text(translator.statusNote).font(.body)
                }

                Section("诊断与自检") {
                    Text("一条字幕都没见过时先点这个：它不打开任何网站，用合成的日语样本走完整的识别+翻译链路。自检通过但网站没字幕，问题在取那个站的音频；自检失败，下面日志会写卡在哪一步。")
                        .font(.body)
                        .foregroundStyle(.secondary)
                    Button {
                        runSelfTest()
                    } label: {
                        HStack {
                            if selfTestRunning {
                                ProgressView()
                            }
                            Text(selfTestRunning ? "自检中…" : "测试字幕")
                        }
                    }
                    .disabled(selfTestRunning)
                    .frame(minHeight: 44)

                    if let result = selfTestResult {
                        VStack(spacing: 6) {
                            Text(result.original.isEmpty ? "（没识别出原文）" : result.original)
                                .font(.system(size: max(14, fontSize * 0.8), weight: .semibold))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(max(backgroundOpacity, 0.55)))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            Text(result.chinese.isEmpty ? "（没翻译出中文）" : result.chinese)
                                .font(.system(size: fontSize, weight: .semibold))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(max(backgroundOpacity, 0.55)))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            Text(result.succeeded
                                 ? "自检通过（\(String(format: "%.1f", result.elapsedSeconds))秒，\(result.engineLabel)）"
                                 : "自检未完全通过：\(result.error ?? "未知")（\(String(format: "%.1f", result.elapsedSeconds))秒，\(result.engineLabel)）")
                                .font(.body)
                                .foregroundStyle(result.succeeded ? .green : .orange)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)

                        Text(result.stages.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }

                    if model.engine.diagnosticEvents.isEmpty {
                        Text("还没有诊断日志。播放视频或点「测试字幕」后，这里会记录最近 50 条状态。")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(model.engine.diagnosticEvents.reversed().joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    Button(logCopied ? "已复制诊断日志" : "复制诊断日志") {
                        UIPasteboard.general.string = diagnosticReport
                        logCopied = true
                    }
                    .frame(minHeight: 44)
                    Button("清空诊断日志", role: .destructive) {
                        model.engine.clearDiagnosticLog()
                        logCopied = false
                    }
                    .frame(minHeight: 44)
                }
            }
            .onAppear {
                if autoRunSelfTest {
                    autoRunSelfTest = false
                    runSelfTest()
                }
            }
            .navigationTitle("Curtain 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
    }

    private func runSelfTest() {
        guard !selfTestRunning else { return }
        selfTestRunning = true
        logCopied = false
        Task {
            let result = await model.engine.runSelfTest()
            selfTestResult = result
            selfTestRunning = false
        }
    }

    private var diagnosticReport: String {
        var lines = [
            "Curtain 诊断日志",
            "页面状态：\(model.pageStatus)",
            "字幕状态：\(model.engine.phase)：\(model.engine.status)",
            "识别引擎：\(model.engine.recognitionEngine.label)",
            "Whisper：\(model.engine.whisper.modelStatus)",
            "翻译：\(translator.statusNote)",
            "已出字幕：\(model.engine.cues.count) 条",
        ]
        if let result = selfTestResult {
            lines.append("自检：\(result.succeeded ? "通过" : "未完全通过 \(result.error ?? "")")，\(String(format: "%.1f", result.elapsedSeconds))秒，\(result.engineLabel)")
            lines.append("自检原文：\(result.original)")
            lines.append("自检中文：\(result.chinese)")
            lines.append(contentsOf: result.stages.map { "自检 \($0)" })
        }
        lines.append("--- 最近状态（新→旧）---")
        lines.append(contentsOf: model.engine.diagnosticEvents.reversed())
        return lines.joined(separator: "\n")
    }

    private var preview: some View {
        ZStack {
            Color(.secondarySystemBackground)
            VStack(spacing: 2) {
                if modeRaw != SubtitleMode.chineseOnly.rawValue {
                    Text("字幕のプレビュー")
                        .font(.system(size: fontSize * 0.8, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.8), radius: 2, x: 0, y: 1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(backgroundOpacity))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                Text("中文字幕预览")
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2, x: 0, y: 1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.black.opacity(backgroundOpacity))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(height: 110)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

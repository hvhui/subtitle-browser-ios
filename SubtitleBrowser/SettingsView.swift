import SwiftUI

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

                Section("状态") {
                    Text(model.pageStatus).font(.body)
                    Text(model.engine.status).font(.body)
                    Text(translator.statusNote).font(.body)
                }
            }
            .navigationTitle("Curtain 字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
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

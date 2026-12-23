import SwiftUI

@main
struct SubtitleBrowserApp: App {
    @StateObject private var model = BrowserModel()
    @StateObject private var translator = TranslationService()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(translator)
                .onAppear {
                    model.translator = translator
                }
        }
    }
}

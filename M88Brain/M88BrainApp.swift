import SwiftUI

@main
struct M88BrainApp: App {
    @StateObject private var ble = BLEManager()
    @StateObject private var settings = AppSettings()
    @StateObject private var speaker = Speaker()
    @StateObject private var live = LiveTranslator()
    @StateObject private var tap = TapControl()
    @StateObject private var coach = ConversationCoach()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ble)
                .environmentObject(settings)
                .environmentObject(speaker)
                .environmentObject(live)
                .environmentObject(tap)
                .environmentObject(coach)
                .onOpenURL { url in AppRouter.shared.handle(url: url) }
                .onAppear {
                    Task { await ExchangeRates.refresh(settings.travelCurrency) }
                    coach.attach(live: live, settings: settings)
                    GlassesLink.shared.attach(settings: settings, speaker: speaker, live: live)
                    tap.attach(live: live)
                    tap.onToggle = {
                        if live.isRunning {
                            live.stop()
                        } else {
                            let d = UserDefaults.standard
                            live.start(apiKey: settings.apiKey,
                                       model: settings.liveModel,
                                       lang: d.string(forKey: "liveLang") ?? "ko",
                                       mic: LiveTranslator.MicSource(rawValue: d.string(forKey: "liveMic") ?? "") ?? .phone,
                                       toSpeaker: d.bool(forKey: "liveToSpeaker"))
                        }
                    }
                }
        }
    }
}

struct ContentView: View {
    @ObservedObject private var router = AppRouter.shared

    var body: some View {
        TabView(selection: $router.tab) {
            InterpretView()
                .tabItem { Label("통역", systemImage: "waveform") }
                .tag(AppTab.interpret)
            CameraLiveView()
                .tabItem { Label("카메라", systemImage: "camera.viewfinder") }
                .tag(AppTab.camera)
            NavigateView()
                .tabItem { Label("길안내", systemImage: "map") }
                .tag(AppTab.navigate)
            GeminiTestView()
                .tabItem { Label("사진", systemImage: "photo.on.rectangle") }
                .tag(AppTab.gemini)
            SettingsView()
                .tabItem { Label("설정", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .background(TranslationHost())   // 기기 안 번역 엔진 (오프라인 모드용)
    }
}

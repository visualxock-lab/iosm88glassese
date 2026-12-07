import SwiftUI

@main
struct M88BrainApp: App {
    @StateObject private var ble = BLEManager()
    @StateObject private var settings = AppSettings()
    @StateObject private var speaker = Speaker()
    @StateObject private var live = LiveTranslator()
    @StateObject private var tap = TapControl()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ble)
                .environmentObject(settings)
                .environmentObject(speaker)
                .environmentObject(live)
                .environmentObject(tap)
                .onAppear {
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
    var body: some View {
        TabView {
            InterpretView()
                .tabItem { Label("통역", systemImage: "waveform") }
            CameraLiveView()
                .tabItem { Label("카메라", systemImage: "camera.viewfinder") }
            GeminiTestView()
                .tabItem { Label("Gemini", systemImage: "sparkles") }
            GlassesView()
                .tabItem { Label("안경", systemImage: "eyeglasses") }
            SettingsView()
                .tabItem { Label("설정", systemImage: "gearshape") }
        }
    }
}

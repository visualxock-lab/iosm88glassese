import SwiftUI

@main
struct M88BrainApp: App {
    @StateObject private var ble = BLEManager()
    @StateObject private var settings = AppSettings()
    @StateObject private var speaker = Speaker()
    @StateObject private var live = LiveTranslator()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(ble)
                .environmentObject(settings)
                .environmentObject(speaker)
                .environmentObject(live)
        }
    }
}

struct ContentView: View {
    var body: some View {
        TabView {
            GlassesView()
                .tabItem { Label("안경", systemImage: "eyeglasses") }
            InterpretView()
                .tabItem { Label("통역", systemImage: "waveform") }
            GeminiTestView()
                .tabItem { Label("Gemini", systemImage: "sparkles") }
            SettingsView()
                .tabItem { Label("설정", systemImage: "gearshape") }
        }
    }
}

import SwiftUI
import AppIntents

// MARK: - 앱 안 이동 (탭 전환·바로 시작)

enum AppTab: String {
    case interpret, camera, navigate, gemini, settings
}

final class AppRouter: ObservableObject {
    static let shared = AppRouter()

    @Published var tab: AppTab = .interpret
    @Published var autoStartCamera = false
    @Published var autoStartInterpret = false

    func startCameraLive() {
        tab = .camera
        autoStartCamera = true
    }

    func startInterpret() {
        tab = .interpret
        autoStartInterpret = true
    }

    /// m88brain://camera , m88brain://interpret , m88brain://navigate
    func handle(url: URL) {
        switch url.host ?? "" {
        case "camera": startCameraLive()
        case "interpret": startInterpret()
        case "navigate": tab = .navigate
        default: break
        }
    }
}

// MARK: - 단축어·Siri·동작 버튼용

struct StartCameraLiveIntent: AppIntent {
    static var title: LocalizedStringResource = "카메라 라이브 시작"
    static var description = IntentDescription("M88 Brain을 열고 카메라 라이브를 바로 시작해요.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.startCameraLive()
        return .result()
    }
}

struct StartInterpretIntent: AppIntent {
    static var title: LocalizedStringResource = "통역 시작"
    static var description = IntentDescription("M88 Brain을 열고 마지막 설정으로 통역을 바로 시작해요.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.startInterpret()
        return .result()
    }
}

struct M88Shortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartCameraLiveIntent(),
            phrases: [
                "\(.applicationName) 카메라 라이브",
                "\(.applicationName) 카메라 켜",
                "Start camera live in \(.applicationName)",
            ],
            shortTitle: "카메라 라이브",
            systemImageName: "camera.viewfinder"
        )
        AppShortcut(
            intent: StartInterpretIntent(),
            phrases: [
                "\(.applicationName) 통역 시작",
                "Start interpreting in \(.applicationName)",
            ],
            shortTitle: "통역 시작",
            systemImageName: "waveform"
        )
    }
}

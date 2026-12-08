import SwiftUI
import Network
import Speech
import Vision
import AVFoundation
import PhotosUI
#if canImport(Translation)
import Translation
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - 인터넷 연결 상태

final class NetMonitor: ObservableObject {
    static let shared = NetMonitor()
    @Published var online = true
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.online = (path.status == .satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "kr.m88.net"))
    }
}

// MARK: - 기기 안 번역 (애플 번역 엔진, iOS 18+)

enum OfflineLang {
    /// "ja-JP" → "ja", "zh-CN" → "zh-Hans", "zh-TW" → "zh-Hant"
    static func code(fromVoice v: String) -> String {
        if v.hasPrefix("zh-TW") || v.hasPrefix("zh-HK") { return "zh-Hant" }
        if v.hasPrefix("zh") { return "zh-Hans" }
        return String(v.split(separator: "-").first ?? "ja")
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
final class TranslationBridge: ObservableObject {
    static let shared = TranslationBridge()

    @Published var configuration: TranslationSession.Configuration?
    private var queue: [(text: String, cont: CheckedContinuation<String, Error>)] = []
    private var prepareRequested = false
    private var currentTarget = ""

    func translate(_ text: String, target: String = "ko") async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.main.async {
                self.queue.append((text, cont))
                self.trigger(target: target)
            }
        }
    }

    /// 언어 다운로드 창 띄우기
    func prepare(source: String, target: String = "ko") {
        prepareRequested = true
        configuration = TranslationSession.Configuration(source: Locale.Language(identifier: source),
                                                         target: Locale.Language(identifier: target))
    }

    private func trigger(target: String) {
        if configuration == nil || currentTarget != target {
            currentTarget = target
            configuration = TranslationSession.Configuration(source: nil, target: Locale.Language(identifier: target))
        } else {
            configuration?.invalidate()
        }
    }

    @MainActor
    func process(_ session: TranslationSession) async {
        if prepareRequested {
            prepareRequested = false
            try? await session.prepareTranslation()
        }
        let items = queue
        queue.removeAll()
        for item in items {
            do {
                let r = try await session.translate(item.text)
                item.cont.resume(returning: r.targetText)
            } catch {
                item.cont.resume(throwing: error)
            }
        }
    }
}

@available(iOS 18.0, *)
struct TranslationHostView: View {
    @ObservedObject var bridge = TranslationBridge.shared
    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .translationTask(bridge.configuration) { session in
                await bridge.process(session)
            }
    }
}
#endif

/// 화면 어딘가에 붙여 두면 기기 안 번역이 동작함
struct TranslationHost: View {
    var body: some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            TranslationHostView()
        }
        #endif
    }
}

enum OfflineTranslate {
    static var supported: Bool {
        #if canImport(Translation)
        if #available(iOS 18.0, *) { return true }
        #endif
        return false
    }

    static func translate(_ text: String, target: String = "ko") async throws -> String {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            return try await TranslationBridge.shared.translate(text, target: target)
        }
        #endif
        throw GeminiError.message("기기 안 번역은 iOS 18 이상에서 돼요.")
    }

    static func prepare(sourceVoice: String) {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            TranslationBridge.shared.prepare(source: OfflineLang.code(fromVoice: sourceVoice))
        }
        #endif
    }
}

// MARK: - 기기 안 AI (Apple Intelligence, 있으면)

enum OnDeviceAI {
    static var available: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    static func ask(_ prompt: String, instructions: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let session = LanguageModelSession(instructions: instructions)
            let r = try await session.respond(to: prompt)
            return r.content
        }
        #endif
        throw GeminiError.message("기기 안 AI를 쓸 수 없어요.")
    }
}

// MARK: - 사진 속 글자 읽기 (기기 안)

enum OCR {
    static func text(from jpeg: Data) async -> String {
        guard let img = UIImage(data: jpeg), let cg = img.cgImage else { return "" }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.usesLanguageCorrection = true
                req.recognitionLanguages = ["ja-JP", "zh-Hans", "zh-Hant", "en-US", "ko-KR"]
                do {
                    try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
                } catch {
                    cont.resume(returning: "")
                    return
                }
                let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                cont.resume(returning: lines.joined(separator: "\n"))
            }
        }
    }
}

// MARK: - 오프라인 통역 (기기 안 음성 인식 → 번역 → 읽기, 한 문장씩)

final class OfflineInterpreter: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    struct Line: Identifiable { let id = UUID(); let source: String; let target: String }

    @Published var running = false
    @Published var status = "대기 중"
    @Published var partial = ""
    @Published var lines: [Line] = []

    private var recognizer: SFSpeechRecognizer?
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var pauseTimer: Timer?
    private var muted = false
    private let synth = AVSpeechSynthesizer()

    override init() {
        super.init()
        synth.delegate = self
    }

    func start(sourceVoice: String) {
        guard !running else { return }
        SFSpeechRecognizer.requestAuthorization { st in
            DispatchQueue.main.async {
                guard st == .authorized else {
                    self.status = "음성 인식 권한이 필요해요."
                    return
                }
                self.begin(sourceVoice: sourceVoice)
            }
        }
    }

    private func begin(sourceVoice: String) {
        guard let r = SFSpeechRecognizer(locale: Locale(identifier: sourceVoice)) else {
            status = "이 언어는 음성 인식을 지원하지 않아요."
            return
        }
        guard r.supportsOnDeviceRecognition else {
            status = "이 언어의 기기 안 음성 인식 데이터가 없어요. 설정 > 일반 > 키보드에서 해당 언어 키보드를 추가하고 받아쓰기를 켜 두면 받아져요."
            return
        }
        recognizer = r
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try s.setActive(true)
            if let builtIn = s.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? s.setPreferredInput(builtIn)
            }
            let eng = AVAudioEngine()
            let input = eng.inputNode
            let fmt = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
                guard let self = self, !self.muted else { return }
                self.request?.append(buf)
            }
            eng.prepare()
            try eng.start()
            engine = eng
        } catch {
            status = "마이크를 켜지 못했어요: \(error.localizedDescription)"
            return
        }
        running = true
        status = "듣는 중 (기기 안 처리)"
        newSegment()
    }

    func stop() {
        pauseTimer?.invalidate()
        task?.cancel()
        request?.endAudio()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        request = nil
        task = nil
        synth.stopSpeaking(at: .immediate)
        running = false
        partial = ""
        status = "중지했어요"
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 문장 단위로 인식을 새로 시작 (인식 작업은 길게 유지되지 않아서)
    private func newSegment() {
        guard running, let r = recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        request = req
        task = r.recognitionTask(with: req) { [weak self] result, _ in
            DispatchQueue.main.async {
                guard let self = self, self.running, let result = result else { return }
                self.partial = result.bestTranscription.formattedString
                self.pauseTimer?.invalidate()
                self.pauseTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
                    self?.finishSegment()
                }
            }
        }
    }

    /// 말이 1.2초 멈추면: 지금까지 문장 번역 → 읽기 → 다음 문장
    private func finishSegment() {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        task?.cancel()
        request?.endAudio()
        partial = ""
        guard running else { return }
        guard !text.isEmpty else {
            newSegment()
            return
        }
        Task { @MainActor in
            do {
                let ko = try await OfflineTranslate.translate(text, target: "ko")
                self.lines.insert(Line(source: text, target: ko), at: 0)
                TripLog.shared.add(kind: .offline, title: ko, text: "원문: \(text)\n번역: \(ko)")
                self.muted = true   // 읽는 동안 내 번역 소리를 다시 듣지 않게
                let u = AVSpeechUtterance(string: ko)
                u.voice = AVSpeechSynthesisVoice(language: "ko-KR")
                self.synth.speak(u)
            } catch {
                self.status = "번역 실패: \(error.localizedDescription) · 언어 다운로드를 확인하세요"
            }
            self.newSegment()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.muted = false }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.muted = false }
    }
}

// MARK: - 오프라인 화면

struct OfflineBanner: View {
    @ObservedObject private var net = NetMonitor.shared
    var body: some View {
        if !net.online {
            Section {
                NavigationLink {
                    OfflineView()
                } label: {
                    Label("인터넷이 끊겼어요 · 오프라인 모드 열기", systemImage: "wifi.slash")
                        .foregroundColor(.orange)
                }
            }
        }
    }
}

struct OfflineView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var speaker: Speaker
    @EnvironmentObject var live: LiveTranslator
    @ObservedObject private var net = NetMonitor.shared
    @StateObject private var interp = OfflineInterpreter()

    @State private var photoItem: PhotosPickerItem?
    @State private var showCamera = false
    @State private var photo: Data?
    @State private var busy = false
    @State private var result = ""

    private var voice: String { Travel.voice(for: settings.travelLanguage) }

    var body: some View {
        List {
            Section {
                Label(net.online ? "인터넷 연결됨" : "인터넷 없음", systemImage: net.online ? "wifi" : "wifi.slash")
                Label(OfflineTranslate.supported ? "기기 안 번역 사용 가능" : "기기 안 번역 불가 (iOS 18 이상 필요)",
                      systemImage: "character.bubble")
                Label(OnDeviceAI.available ? "기기 안 AI 사용 가능 (정리·환산까지)" : "기기 안 AI 없음 (번역만)",
                      systemImage: "cpu")
                Button("오프라인 번역 언어 받기 (\(settings.travelLanguage) → 한국어)") {
                    OfflineTranslate.prepare(sourceVoice: voice)
                }
            } header: {
                Text("상태")
            } footer: {
                Text("인터넷이 될 때 미리 언어를 받아 두세요. 음성 인식용 데이터는 설정 > 일반 > 키보드에서 \(settings.travelLanguage) 키보드를 추가하고 받아쓰기를 켜 두면 받아져요.")
            }

            Section {
                Button {
                    if interp.running {
                        interp.stop()
                    } else {
                        if live.isRunning { live.stop() }
                        interp.start(sourceVoice: voice)
                    }
                } label: {
                    Label(interp.running ? "오프라인 통역 멈추기" : "오프라인 통역 시작 (\(settings.travelLanguage) → 한국어)",
                          systemImage: interp.running ? "stop.fill" : "waveform")
                }
                Text(interp.status).font(.footnote).foregroundColor(.secondary)
                if !interp.partial.isEmpty {
                    Text(interp.partial).foregroundColor(.secondary)
                }
                ForEach(interp.lines) { l in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l.source).font(.footnote).foregroundColor(.secondary)
                        Text(l.target)
                    }
                }
            } header: {
                Text("오프라인 통역")
            } footer: {
                Text("한 문장씩 번역해서 읽어 줘요. 온라인 통역보다 느리고 정확도가 낮아요.")
            }

            Section {
                HStack {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { showCamera = true } label: { Label("사진 찍기", systemImage: "camera") }
                            .buttonStyle(.borderless)
                        Spacer()
                    }
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("앨범에서 고르기", systemImage: "photo")
                    }
                    .buttonStyle(.borderless)
                }
                if let p = photo, let img = UIImage(data: p) {
                    Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 180)
                }
                if busy { HStack { ProgressView(); Text("글자 읽고 번역하는 중...") } }
                if !result.isEmpty {
                    Text(result).textSelection(.enabled)
                    Button("다시 읽기") { speakResult() }.buttonStyle(.borderless)
                }
            } header: {
                Text("오프라인 사진 번역")
            }
        }
        .navigationTitle("오프라인 모드")
        .onChange(of: photoItem) { item in
            Task {
                guard let item = item, let raw = try? await item.loadTransferable(type: Data.self),
                      let jpeg = ImageTools.jpegForUpload(raw, maxSide: 2000) else { return }
                photo = jpeg
                translatePhoto(jpeg)
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                if let jpeg = ImageTools.jpegForUpload(image: image, maxSide: 2000) {
                    photo = jpeg
                    translatePhoto(jpeg)
                }
            }
            .ignoresSafeArea()
        }
        .onDisappear { if interp.running { interp.stop() } }
    }

    private func translatePhoto(_ jpeg: Data) {
        busy = true
        result = ""
        let extra = settings.extraInstruction()
        Task {
            let text = await OCR.text(from: jpeg)
            guard !text.isEmpty else {
                result = "사진에서 글자를 찾지 못했어요."
                busy = false
                return
            }
            var out = ""
            do {
                // 줄마다 번역 (메뉴판처럼 줄이 나뉜 경우가 많아서)
                var pairs: [String] = []
                for line in text.split(separator: "\n").prefix(60) {
                    let s = String(line)
                    let ko = (try? await OfflineTranslate.translate(s, target: "ko")) ?? s
                    pairs.append("\(s) → \(ko)")
                }
                out = pairs.joined(separator: "\n")
                if OnDeviceAI.available {
                    let summary = try await OnDeviceAI.ask(
                        "다음은 사진 속 글자와 한국어 번역이야.\n\(out)\n\n중요한 내용만 한국어로 짧게 정리해 줘. 메뉴판이면 메뉴 이름과 가격만.",
                        instructions: "너는 여행자를 돕는 한국어 비서야. 짧고 정확하게 답해.\n" + extra)
                    out = summary + "\n\n— 줄별 번역 —\n" + out
                }
            } catch {
                if out.isEmpty { out = "번역 실패: \(error.localizedDescription)" }
            }
            result = out
            busy = false
            TripLog.shared.add(kind: .offline, title: "오프라인 사진 번역", text: out)
            speakResult()
        }
    }

    private func speakResult() {
        let firstPart = result.components(separatedBy: "\n\n— 줄별 번역 —").first ?? result
        if live.isRunning {
            live.speakAside(firstPart, language: "ko-KR")
        } else {
            speaker.speak(firstPart, rate: settings.speechRate)
        }
    }
}

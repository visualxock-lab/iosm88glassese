import SwiftUI
import PhotosUI
import Speech
import AVFoundation
import UIKit

// MARK: - 말로 목적지 받기 (한국어 음성 인식)

final class VoiceInput: ObservableObject {
    @Published var listening = false
    @Published var text = ""
    @Published var error = ""

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var onDone: ((String) -> Void)?

    func start(onDone: @escaping (String) -> Void) {
        guard !listening else { return }
        self.onDone = onDone
        error = ""
        text = ""
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else {
                    self.error = "음성 인식 권한이 필요해요. 설정 > M88 Brain에서 허용해 주세요."
                    return
                }
                AVAudioSession.sharedInstance().requestRecordPermission { ok in
                    DispatchQueue.main.async {
                        if ok { self.begin() } else { self.error = "마이크 권한이 필요해요." }
                    }
                }
            }
        }
    }

    private func begin() {
        guard let recognizer = recognizer, recognizer.isAvailable else {
            error = "지금은 음성 인식을 쓸 수 없어요."
            return
        }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try s.setActive(true)
            if let builtIn = s.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? s.setPreferredInput(builtIn)
            }
            let eng = AVAudioEngine()
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            let input = eng.inputNode
            let fmt = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in req.append(buf) }
            eng.prepare()
            try eng.start()
            engine = eng
            request = req
            listening = true
            task = recognizer.recognitionTask(with: req) { [weak self] result, err in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if let r = result {
                        self.text = r.bestTranscription.formattedString
                        self.armSilenceTimer()
                        if r.isFinal { self.finish() }
                    } else if err != nil {
                        self.finish()
                    }
                }
            }
            // 말을 시작하지 않으면 6초 뒤 종료
            silenceTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in self?.finish() }
        } catch {
            self.error = "마이크를 켜지 못했어요: \(error.localizedDescription)"
            finish()
        }
    }

    /// 말이 1.5초 멈추면 끝난 것으로 봄
    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in self?.finish() }
    }

    func finish() {
        guard listening || engine != nil else { return }
        silenceTimer?.invalidate()
        silenceTimer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        listening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cb = onDone
        onDone = nil
        if !t.isEmpty { cb?(t) }
    }
}

// MARK: - 목적지 알아내서 구글 맵 열기

enum TravelMode: String, CaseIterable, Identifiable {
    case walking = "도보"
    case transit = "대중교통"
    case driving = "차"
    var id: String { rawValue }
    var googleValue: String {
        switch self {
        case .walking: return "walking"
        case .transit: return "transit"
        case .driving: return "driving"
        }
    }
}

struct Destination {
    let query: String
    let name: String
    let note: String
}

enum Navigator {
    static func resolve(apiKey: String, model: String, request: String, photo: Data?, context: String) async throws -> Destination {
        var prompt = """
        사용자가 해외 여행 중에 길 안내를 받고 싶어 해. 구글 맵에서 검색할 목적지를 정해 줘.
        사용자 요청: "\(request)"
        """
        if !context.isEmpty {
            prompt += "\n\n참고용 최근 대화 기록 (\"아까 그 가게\" 같은 말을 이해하는 데만 써):\n\(context)"
        }
        if photo != nil {
            prompt += "\n\n사진(명함, 캡처, 가이드북 등)에 목적지 정보가 있으면 그걸 우선해."
        }
        prompt += """


        규칙: 가게·역·건물 이름은 현지 표기 그대로 쓰고, 주소가 보이면 주소를 써. 사용자가 말하지 않은 도시는 지어내지 마.
        아래 JSON 형식으로만 답해:
        {"query": "구글 맵 검색어", "name": "목적지 이름 (한국어로 읽기 쉽게)", "note": "한국어 한 문장 설명, 목적지를 확실히 모르겠으면 그 이유"}
        """
        var parts: [[String: Any]] = [["text": prompt]]
        if let photo = photo {
            parts.insert(["inline_data": ["mime_type": "image/jpeg", "data": photo.base64EncodedString()]], at: 0)
        }
        let text = try await GeminiClient.generate(apiKey: apiKey, model: model,
                                                   contents: [["role": "user", "parts": parts]], json: true)
        var t = text
        if let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}") { t = String(t[a...b]) }
        guard let d = t.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let q = o["query"] as? String, !q.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw GeminiError.message("목적지를 알아내지 못했어요. 가게 이름이나 주소를 더 정확히 말해 주세요.")
        }
        return Destination(query: q, name: o["name"] as? String ?? q, note: o["note"] as? String ?? "")
    }

    /// 구글 맵 길 안내 열기 (앱이 있으면 앱으로, 없으면 웹으로)
    static func openGoogleMaps(_ query: String, mode: TravelMode) {
        var c = URLComponents(string: "https://www.google.com/maps/dir/")!
        c.queryItems = [
            URLQueryItem(name: "api", value: "1"),
            URLQueryItem(name: "destination", value: query),
            URLQueryItem(name: "travelmode", value: mode.googleValue),
            URLQueryItem(name: "dir_action", value: "navigate"),
        ]
        if let url = c.url {
            UIApplication.shared.open(url)
        }
    }
}

// MARK: - 길안내 탭

struct NavigateView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var live: LiveTranslator
    @StateObject private var voice = VoiceInput()

    @AppStorage("navMode") private var modeRaw = TravelMode.walking.rawValue
    @AppStorage("navAutoOpen") private var autoOpen = true
    @State private var typed = ""
    @State private var photoItem: PhotosPickerItem?
    @State private var photo: Data?
    @State private var showCamera = false
    @State private var busy = false
    @State private var result: Destination?
    @State private var message = ""

    private var mode: TravelMode { TravelMode(rawValue: modeRaw) ?? .walking }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        if voice.listening {
                            voice.finish()
                        } else {
                            if live.isRunning { live.stop() }  // 통역과 마이크를 같이 쓸 수 없음
                            voice.start { text in resolve(text) }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Label(voice.listening ? "듣는 중... (누르면 끝)" : "말로 목적지 말하기",
                                  systemImage: voice.listening ? "waveform" : "mic.fill")
                                .font(.headline)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                    .disabled(busy)
                    if !voice.text.isEmpty {
                        Text("“\(voice.text)”").foregroundColor(.secondary)
                    }
                    if !voice.error.isEmpty {
                        Text(voice.error).font(.caption).foregroundColor(.red)
                    }
                    HStack {
                        TextField("또는 입력: 예) 이치란 시부야점", text: $typed)
                            .onSubmit { resolve(typed) }
                        Button("찾기") { resolve(typed) }
                            .disabled(busy || typed.trimmingCharacters(in: .whitespaces).isEmpty)
                            .buttonStyle(.borderless)
                    }
                } header: {
                    Text("어디로 갈까요?")
                } footer: {
                    Text("예: \"시부야역 가는 길\", \"아까 그 라멘집으로\", \"제일 가까운 편의점\". 통역 중에 말한 가게 이름도 기억해서 찾아요.")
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
                        Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 160)
                        Button("이 사진의 장소로 길 찾기") { resolve("사진 속 장소") }
                            .disabled(busy)
                        Button("사진 지우기", role: .destructive) { photo = nil; photoItem = nil }
                    }
                } header: {
                    Text("사진으로 목적지 찾기")
                } footer: {
                    Text("가게 명함, 예약 확인 화면 캡처, 가이드북 페이지 등. 사진이 있으면 말로 물을 때도 같이 참고해요.")
                }

                Section {
                    if busy {
                        HStack { ProgressView(); Text("목적지를 찾는 중...") }
                    }
                    if let r = result {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(r.name).font(.headline)
                            Text(r.query).font(.caption).foregroundColor(.secondary)
                            if !r.note.isEmpty { Text(r.note).font(.footnote) }
                        }
                        Button {
                            Navigator.openGoogleMaps(r.query, mode: mode)
                        } label: {
                            Label("구글 맵으로 길 안내 (\(mode.rawValue))", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                        }
                    }
                    if !message.isEmpty {
                        Text(message).font(.footnote).foregroundColor(.red)
                    }
                } header: {
                    Text("결과")
                }

                Section {
                    Picker("이동 수단", selection: $modeRaw) {
                        ForEach(TravelMode.allCases) { m in Text(m.rawValue).tag(m.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    Toggle("찾으면 바로 구글 맵 열기", isOn: $autoOpen)
                } footer: {
                    Text("구글 맵이 열리면 길 안내 음성은 구글 맵이 이어폰으로 들려줘요. 화면에 '시작' 버튼이 보이면 한 번 눌러 주세요.")
                }
            }
            .navigationTitle("길안내")
            .onChange(of: photoItem) { item in
                Task {
                    guard let item = item,
                          let raw = try? await item.loadTransferable(type: Data.self) else { return }
                    photo = ImageTools.jpegForUpload(raw)
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { image in photo = ImageTools.jpegForUpload(image: image) }
                    .ignoresSafeArea()
            }
        }
    }

    private func resolve(_ request: String) {
        let req = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !req.isEmpty, !busy else { return }
        busy = true
        message = ""
        result = nil
        let key = settings.apiKey
        let model = settings.model
        let context = live.recentTranscript(maxLines: 20)
        let pic = photo
        let m = mode
        let open = autoOpen
        Task {
            do {
                let d = try await Navigator.resolve(apiKey: key, model: model, request: req, photo: pic, context: context)
                result = d
                TripLog.shared.add(kind: .navigate, title: d.name, text: "\(req) → \(d.query)")
                busy = false
                if open { Navigator.openGoogleMaps(d.query, mode: m) }
            } catch {
                message = error.localizedDescription
                busy = false
            }
        }
    }
}

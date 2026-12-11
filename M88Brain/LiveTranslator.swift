import Foundation
import AVFoundation

/// 아이폰(또는 안경) 마이크 소리를 Gemini Live Translate에 실시간으로 보내고,
/// 번역된 음성을 블루투스로 연결된 안경(또는 폰 스피커)으로 재생합니다.
///
/// 메시지 형식은 공식 google-genai SDK가 보내는 것과 같습니다.
///   setup: { model, generationConfig: { responseModalities, translationConfig }, input/outputAudioTranscription }
///   realtime_input: { audio: { data(base64 16kHz PCM), mime_type } }
final class LiveTranslator: NSObject, ObservableObject {
    struct Line: Identifiable {
        let id = UUID()
        let source: String
        let target: String
    }

    struct Language: Hashable {
        let name: String
        let code: String
    }

    enum MicSource: String, CaseIterable, Identifiable {
        case phone = "아이폰 마이크"
        case glasses = "안경 마이크"
        var id: String { rawValue }
    }

    enum LiveError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let m): return m
            }
        }
    }

    enum Mode {
        case translate(lang: String)
        case assistant(instruction: String)
    }

    static let defaultModel = "gemini-4-live-translate"
    static let fallbackModel = "gemini-3.5-live-translate-preview"
    static let assistantDefaultModel = "gemini-4-live"
    static let assistantFallbackModel = "gemini-3.8-live"
    static let defaultAssistantInstruction = "너는 사용자의 눈 역할을 하는 한국어 비서야. 사용자가 카메라로 비추는 화면(초당 한 장)을 보면서 질문에 답해. 외국어 글자(메뉴판, 표지판, 안내문 등)를 물으면 한국어로 번역하고 필요한 설명을 짧게 덧붙여. 소리로 들려줄 답이니 마크다운이나 목록 없이 자연스러운 구어체로 짧게 말해."
    static let endpoint = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    static let languages: [Language] = [
        Language(name: "한국어", code: "ko"),
        Language(name: "일본어", code: "ja"),
        Language(name: "영어", code: "en"),
        Language(name: "중국어(간체)", code: "zh-Hans"),
    ]

    @Published var isRunning = false
    @Published var status = "대기 중"
    @Published var level: Double = 0
    @Published var currentSource = ""
    @Published var currentTarget = ""
    @Published var history: [Line] = []
    @Published var stats = ""
    @Published var isPaused = false
    @Published var latency = ""      // 지연 측정 표시

    // 지연 측정 (메인에서만 만짐)
    private var speaking = false
    private var awaitingSince: Date?           // 말이 끝난 시각 (아직 번역 음성이 안 옴)
    private var firstAudioAfterVoice: Date?    // 마지막 말소리 뒤 처음 도착한 번역 음성
    private var latencies: [Double] = []
    private var netRTT: Double?
    private var setupTime: Double?
    private var connectStartedAt = Date()
    private var secondsTick = 0

    // 오디오
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var keepAlive = AVAudioPlayerNode()   // 무음 재생 → 이어폰 탭 신호를 계속 받기 위해
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
    private let sendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var lastAudioStart = Date.distantPast
    private var audioRetries = 0                  // 마이크 자동 복구 시도 횟수 (메인)
    private var restartTimes: [Date] = []          // 엔진 재시작 시각들 (메인)
    private var restartPending = false
    private var restartTotal = 0
    private var lastVoice = Date.distantPast      // 마이크에 실제 말소리가 있었던 마지막 시각 (메인)
    private var interruptCount = 0                // 서버의 '끊김' 신호 횟수 (q)
    private var clearedCount = 0                  // 실제로 답변 음성을 지운 횟수 (q)

    // 전송 (q에서만 만짐)
    private let q = DispatchQueue(label: "kr.m88.live")
    private var pending = Data()
    private var ready = false
    private var qTask: URLSessionWebSocketTask?
    private var sendTimer: DispatchSourceTimer?
    private var sentBytes = 0
    private var receivedBytes = 0
    private var lastMicData = Date.distantPast
    private var playEndsAt = Date.distantPast     // 번역 음성이 다 나올 예상 시각 (q)
    private var echoGate = false                  // 번역 음성이 나오는 동안 마이크를 무음으로 (q)
    // 같은 언어 건너뛰기 (handle 안에서만 만짐)
    private var turnGen = -1
    private var turnInput = ""
    private var sameLangTurn = false
    private var ticks = 0

    // 연결 (메인에서만 만짐)
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var failures = 0
    private var userStopped = true
    private var apiKey = ""
    private var model = ""
    private var lang = "ko"
    private var mode: Mode = .translate(lang: "ko")
    private var mic: MicSource = .phone
    private var toSpeaker = false

    override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(onInterruption(_:)),
                       name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(onEngineConfigChange(_:)),
                       name: .AVAudioEngineConfigurationChange, object: nil)
    }

    // MARK: - 시작 / 중지

    func start(apiKey: String, model: String, lang: String, mic: MicSource, toSpeaker: Bool) {
        guard !isRunning else { return }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            status = "설정 탭에서 Gemini API 키를 먼저 저장하세요."
            return
        }
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = key
        self.model = m.isEmpty ? LiveTranslator.defaultModel : m
        self.lang = lang
        self.mode = .translate(lang: lang)
        self.mic = mic
        self.toSpeaker = toSpeaker
        requestMicThenBegin()
    }

    /// 카메라 라이브용: 음성 대화 + 카메라 화면 (Gemini Live)
    func startAssistant(apiKey: String, model: String, instruction: String, toSpeaker: Bool) {
        guard !isRunning else { return }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            status = "설정 탭에서 Gemini API 키를 먼저 저장하세요."
            return
        }
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let ins = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = key
        self.model = m.isEmpty ? LiveTranslator.assistantDefaultModel : m
        self.mode = .assistant(instruction: ins.isEmpty ? LiveTranslator.defaultAssistantInstruction : ins)
        self.mic = .phone
        self.toSpeaker = toSpeaker
        requestMicThenBegin()
    }

    /// 카메라 화면 한 장(JPEG) 보내기. 초당 1장 정도로 부르면 됨.
    func sendVideoFrame(_ jpeg: Data) {
        q.async {
            guard self.ready, let t = self.qTask else { return }
            let video: [String: Any] = ["data": jpeg.base64EncodedString(), "mime_type": "image/jpeg"]
            let realtime: [String: Any] = ["video": video]
            LiveTranslator.sendJSON(["realtime_input": realtime], on: t)
        }
    }

    private var isAssistant: Bool {
        if case .assistant = mode { return true }
        return false
    }

    private func requestMicThenBegin() {
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                guard granted else {
                    self.status = "마이크 권한이 필요해요. 설정 > M88 Brain에서 마이크를 허용해 주세요."
                    return
                }
                self.begin()
            }
        }
    }

    func stop() {
        if !isRunning && userStopped { return }   // 이미 멈춰 있으면 오디오 세션을 건드리지 않음
        userStopped = true
        generation += 1
        q.async {
            self.ready = false
            self.sendTimer?.cancel()
            self.sendTimer = nil
            self.pending.removeAll()
            self.qTask = nil
        }
        stats = ""
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        stopAudio()
        flush()
        isRunning = false
        isPaused = false
        level = 0
        status = "중지했어요"
    }

    private func begin() {
        do {
            try configureSession()
            try startAudio()
        } catch {
            stopAudio()
            status = "오디오를 시작하지 못했어요: \(error.localizedDescription)"
            return
        }
        userStopped = false
        failures = 0
        audioRetries = 0
        isPaused = false
        restartTimes = []
        restartTotal = 0
        restartPending = false
        isRunning = true
        // 안경 마이크나 폰 스피커(에코 제거 없음)일 때는 번역 음성을 마이크가 다시 주워 반복 번역함 → 막기
        let gate = mic == .glasses || (toSpeaker && !isAssistant)
        speaking = false
        awaitingSince = nil
        firstAudioAfterVoice = nil
        latencies = []
        netRTT = nil
        setupTime = nil
        secondsTick = 0
        latency = ""
        q.async {
            self.echoGate = gate
            self.playEndsAt = .distantPast
            self.sentBytes = 0
            self.receivedBytes = 0
            self.ticks = 0
            self.interruptCount = 0
            self.clearedCount = 0
        }
        connect()
    }

    private func fail(_ message: String) {
        stop()
        status = message
    }

    // MARK: - 오디오

    private func configureSession() throws {
        let s = AVAudioSession.sharedInstance()
        var opts: AVAudioSession.CategoryOptions = [.defaultToSpeaker]
        switch mic {
        case .phone:
            opts.insert(.allowBluetoothA2DP)   // 소리는 안경(A2DP)으로, 입력은 아이폰 마이크
        case .glasses:
            opts.insert(.allowBluetooth)       // 안경 마이크·스피커를 통화 모드(HFP)로
        }
        if s.category != .playAndRecord || s.categoryOptions != opts || s.mode != .default {
            try s.setCategory(.playAndRecord, mode: .default, options: opts)
        }
        try? s.setPreferredIOBufferDuration(0.02)   // 마이크 소리를 더 잘게 (지연 감소)
        try s.setActive(true)
        if mic == .phone, let builtIn = s.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            try? s.setPreferredInput(builtIn)
        }
        try? s.overrideOutputAudioPort(toSpeaker ? .speaker : .none)
    }

    private func startAudio() throws {
        // 멈췄다 다시 켤 때 이전 엔진을 재사용하면 마이크 소리가 안 들어올 수 있어서 매번 새로 만듦
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        engine.attach(player)
        let input = engine.inputNode
        if isAssistant && toSpeaker {
            // 폰 스피커로 답할 때 자기 목소리를 다시 듣지 않도록 에코 제거
            try? input.setVoiceProcessingEnabled(true)
            if #available(iOS 17.0, *) {
                // 에코 제거 중에도 다른 소리를 줄이지 않게
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
            }
        }
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw LiveError.message("마이크를 찾지 못했어요")
        }
        guard let conv = AVAudioConverter(from: inFormat, to: sendFormat) else {
            throw LiveError.message("소리 변환기를 만들지 못했어요")
        }
        converter = conv
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            self?.handleMic(buffer)
        }
        engine.connect(player, to: engine.mainMixerNode, format: playFormat)
        keepAlive = AVAudioPlayerNode()
        engine.attach(keepAlive)
        engine.connect(keepAlive, to: engine.mainMixerNode, format: playFormat)
        engine.prepare()
        try engine.start()
        player.play()
        keepAlive.scheduleBuffer(AudioCue.silence(), at: nil, options: .loops, completionHandler: nil)
        keepAlive.play()
        lastAudioStart = Date()
    }

    private func stopAudio() {
        teardownEngine()
        let s = AVAudioSession.sharedInstance()
        try? s.overrideOutputAudioPort(.none)
        // 이어폰 탭을 켜 두면 세션을 끄지 않음 (잠긴 화면에서 다시 켜려면 세션이 살아 있어야 함)
        if isAssistant || !UserDefaults.standard.bool(forKey: "tapControl") {
            try? s.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// 마이크 소리가 3초 넘게 안 들어오면 오디오 엔진을 다시 켬 (최대 2번)
    private func recoverAudio() {
        guard isRunning, audioRetries < 2, Date().timeIntervalSince(lastAudioStart) > 3 else { return }
        audioRetries += 1
        restartAudio()
    }

    /// 오디오 스레드에서 호출됨
    private func handleMic(_ buffer: AVAudioPCMBuffer) {
        let n = Int(buffer.frameLength)
        if n > 0, let ch = buffer.floatChannelData?[0] {
            var sum: Float = 0
            for i in 0..<n { sum += ch[i] * ch[i] }
            let lv = Double(min(1, sqrt(sum / Float(n)) * 8))
            DispatchQueue.main.async {
                self.level = max(lv, self.level * 0.8)
                self.trackSpeech(lv)
            }
        }

        guard let conv = converter else { return }
        let ratio = sendFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: sendFormat, frameCapacity: capacity) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard err == nil, out.frameLength > 0, let p = out.int16ChannelData?[0] else { return }
        let data = Data(bytes: p, count: Int(out.frameLength) * 2)
        q.async {
            self.lastMicData = Date()
            guard self.ready else { return }
            // 번역 음성이 나오는 중(+0.5초 여유)이면 같은 길이의 무음을 보냄
            let gated = self.echoGate && Date() < self.playEndsAt.addingTimeInterval(0.5)
            self.pending.append(gated ? Data(count: data.count) : data)
            let limit = 16000 * 2 * 2  // 밀려 있으면 최근 2초만
            if self.pending.count > limit {
                self.pending.removeFirst(self.pending.count - limit)
            }
        }
    }

    /// 24kHz 16bit PCM 재생
    private func play(_ pcm: Data) {
        let n = pcm.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(n)),
              let dst = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(n)
        pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<n {
                let lo = UInt16(raw[2 * i])
                let hi = UInt16(raw[2 * i + 1])
                dst[i] = Float(Int16(bitPattern: lo | (hi << 8))) / 32768.0
            }
        }
        player.scheduleBuffer(buf, completionHandler: nil)
        let dur = Double(n) / 24000.0
        q.async {
            self.receivedBytes += pcm.count
            self.playEndsAt = max(Date(), self.playEndsAt).addingTimeInterval(dur)
        }
        let arrived = Date()
        DispatchQueue.main.async { self.audioArrived(arrived) }
    }

    private func teardownEngine() {
        // 에코 제거가 남아 있으면 다른 소리(TTS 등)가 안 들리고 다음 마이크도 막혀서 먼저 끔
        if engine.inputNode.isVoiceProcessingEnabled {
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        keepAlive.stop()
        engine.stop()
        engine.reset()
    }

    @objc private func onInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw), type == .began else { return }
        DispatchQueue.main.async {
            guard self.isRunning else { return }
            self.stop()
            self.status = "전화 등으로 통역이 멈췄어요. 다시 시작해 주세요."
        }
    }

    /// 블루투스 연결·해제 등으로 오디오 장치가 바뀌면 다시 켭니다
    @objc private func onEngineConfigChange(_ note: Notification) {
        guard let changed = note.object as? AVAudioEngine else { return }
        DispatchQueue.main.async {
            guard changed === self.engine, self.isRunning else { return }
            self.scheduleRestart()
        }
    }

    /// iOS가 오디오 엔진을 멈추면(구성 변경) 잠시 뒤 다시 켬. 여러 알림이 몰려도 한 번만.
    private func scheduleRestart() {
        guard !restartPending else { return }
        restartPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.restartPending = false
            self.restartAudio()
        }
    }

    private func restartAudio() {
        guard isRunning else { return }
        let now = Date()
        restartTimes = restartTimes.filter { now.timeIntervalSince($0) < 15 } + [now]
        if restartTimes.count > 5 {
            fail("오디오 장치가 계속 바뀌어서 멈췄어요. 이어폰 연결을 확인하고 다시 시작해 주세요.")
            return
        }
        restartTotal += 1
        teardownEngine()
        do {
            try configureSession()
            try startAudio()
        } catch {
            fail("오디오를 다시 켜지 못했어요: \(error.localizedDescription)")
        }
    }

    // MARK: - 추천 문장 들려주기 (통역과 같은 스피커로, 오디오 세션을 건드리지 않음)

    private let asideSynth = AVSpeechSynthesizer()
    private var asideConverter: AVAudioConverter?
    private var asideFormat: AVAudioFormat?

    func speakAside(_ text: String, language: String) {
        guard isRunning else { return }
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: language) ?? AVSpeechSynthesisVoice(language: "ko-KR")
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 0.9
        asideSynth.write(u) { [weak self] buffer in
            guard let self = self, let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else { return }
            DispatchQueue.main.async { self.scheduleAside(pcm) }
        }
    }

    private func scheduleAside(_ pcm: AVAudioPCMBuffer) {
        if asideFormat != pcm.format {
            asideFormat = pcm.format
            asideConverter = AVAudioConverter(from: pcm.format, to: playFormat)
        }
        guard let conv = asideConverter else { return }
        let cap = AVAudioFrameCount(Double(pcm.frameLength) * playFormat.sampleRate / pcm.format.sampleRate + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: cap) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, inputStatus in
            if fed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return pcm
        }
        if err == nil && out.frameLength > 0 {
            player.scheduleBuffer(out, completionHandler: nil)
        }
    }

    /// 최근 대화 (오래된 것부터, 진행 중인 것 포함)
    func recentTranscript(maxLines: Int = 14) -> String {
        var lines: [String] = []
        for l in history.prefix(maxLines).reversed() {
            if !l.source.isEmpty { lines.append("원문: \(l.source)") }
            if !l.target.isEmpty { lines.append("번역: \(l.target)") }
        }
        if !currentSource.isEmpty { lines.append("원문: \(currentSource)") }
        if !currentTarget.isEmpty { lines.append("번역: \(currentTarget)") }
        return lines.joined(separator: "\n")
    }

    // MARK: - 일시정지 / 재개 (마이크는 켜 둔 채 Gemini 연결만 끊음 → 잠긴 화면에서도 재개 가능)

    func pause() {
        guard isRunning, !isPaused else { return }
        isPaused = true
        generation += 1
        q.async {
            self.ready = false
            self.sendTimer?.cancel()
            self.sendTimer = nil
            self.pending.removeAll()
            self.qTask = nil
        }
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        player.stop()
        player.play()
        player.scheduleBuffer(AudioCue.stop, completionHandler: nil)
        flush()
        stats = ""
        awaitingSince = nil
        status = "일시정지 · 이어폰 탭이나 재개 버튼으로 다시 시작"
    }

    func resume() {
        guard isRunning, isPaused else { return }
        isPaused = false
        failures = 0
        connect()
    }

    // MARK: - Gemini Live 연결

    private func connect() {
        generation += 1
        let gen = generation
        status = "연결 중... (\(model))"
        connectStartedAt = Date()

        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        let s = URLSession(configuration: .default)
        session = s
        guard let url = URL(string: LiveTranslator.endpoint) else { return }
        var req = URLRequest(url: url)
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let t = s.webSocketTask(with: req)
        t.maximumMessageSize = 16 * 1024 * 1024
        task = t
        q.async {
            self.ready = false
            self.pending.removeAll()
            self.qTask = t
        }
        t.resume()

        let empty: [String: Any] = [:]
        var setupBody: [String: Any] = [
            "model": "models/\(model)",
            "inputAudioTranscription": empty,
            "outputAudioTranscription": empty,
        ]
        switch mode {
        case .translate(let target):
            let translation: [String: Any] = ["targetLanguageCode": target, "echoTargetLanguage": false]
            setupBody["generationConfig"] = ["responseModalities": ["AUDIO"], "translationConfig": translation] as [String: Any]
        case .assistant(let instruction):
            let speech: [String: Any] = ["language_code": "ko-KR"]
            setupBody["generationConfig"] = ["responseModalities": ["AUDIO"], "speechConfig": speech] as [String: Any]
            setupBody["systemInstruction"] = ["parts": [["text": instruction]], "role": "user"] as [String: Any]
        }
        LiveTranslator.sendJSON(["setup": setupBody], on: t)
        receive(on: t, gen: gen)
    }

    private static func sendJSON(_ obj: [String: Any], on t: URLSessionWebSocketTask) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return }
        t.send(.string(s)) { _ in }
    }

    private func receive(on t: URLSessionWebSocketTask, gen: Int) {
        t.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                var reason = error.localizedDescription
                if let r = t.closeReason, let text = String(data: r, encoding: .utf8), !text.isEmpty {
                    reason = "\(t.closeCode.rawValue) \(text)"
                }
                DispatchQueue.main.async { self.connectionLost(gen: gen, reason: reason) }
            case .success(let message):
                var data: Data?
                switch message {
                case .data(let d): data = d
                case .string(let s): data = s.data(using: .utf8)
                @unknown default: data = nil
                }
                if let d = data, let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                    self.handle(obj, gen: gen)
                }
                self.receive(on: t, gen: gen)
            }
        }
    }

    /// URLSession 스레드에서 호출됨
    private func handle(_ obj: [String: Any], gen: Int) {
        if obj["setupComplete"] != nil {
            q.async {
                self.ready = true
                self.pending.removeAll()
                self.startSendTimer()
            }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.failures = 0
                self.setupTime = Date().timeIntervalSince(self.connectStartedAt)
                self.updateLatencyText()
                self.status = "통역 중 · \(self.model)"
                self.player.scheduleBuffer(AudioCue.start, completionHandler: nil)  // 시작 알림음
            }
            return
        }
        if obj["goAway"] != nil {
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.status = "서버가 곧 연결을 끊어요. 자동으로 다시 연결합니다..."
            }
        }
        guard let sc = obj["serverContent"] as? [String: Any] else { return }
        if (sc["interrupted"] as? Bool) == true {
            q.async { self.interruptCount += 1 }
            // 실제로 내가 말하는 중일 때만 남은 답변 음성을 버림 (카메라 화면 때문에 오는 신호는 무시)
            DispatchQueue.main.async {
                guard Date().timeIntervalSince(self.lastVoice) < 1.5 else { return }
                self.player.stop()
                self.player.play()
                self.q.async {
                    self.clearedCount += 1
                    self.playEndsAt = Date()
                }
            }
        }

        let inText = (sc["inputTranscription"] as? [String: Any])?["text"] as? String
        let outRaw = (sc["outputTranscription"] as? [String: Any])?["text"] as? String
        let turnDone = (sc["turnComplete"] as? Bool) == true

        // 들은 말이 이미 목표 언어(예: 한국어)면 다시 읽지 않음 (모델이 가끔 같은 말을 되풀이함)
        if gen != turnGen {
            turnGen = gen
            turnInput = ""
            sameLangTurn = false
        }
        if let t = inText, !t.isEmpty, case .translate(let target) = mode {
            turnInput += t
            if !sameLangTurn, turnInput.count >= 4, LiveTranslator.isLanguage(turnInput, target) {
                sameLangTurn = true
                DispatchQueue.main.async { self.status = "같은 언어라 건너뛰는 중 · \(self.model)" }
            }
        }
        let outText: String? = sameLangTurn ? nil : outRaw

        if let parts = (sc["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]], !sameLangTurn {
            for part in parts {
                if let inline = part["inlineData"] as? [String: Any],
                   let b64 = inline["data"] as? String,
                   let pcm = Data(base64Encoded: b64) {
                    play(pcm)
                }
            }
        }
        if turnDone {
            if sameLangTurn {
                DispatchQueue.main.async {
                    if self.isRunning && !self.isPaused { self.status = "통역 중 · \(self.model)" }
                }
            }
            turnInput = ""
            sameLangTurn = false
        }
        if inText == nil && outText == nil && !turnDone { return }

        DispatchQueue.main.async {
            guard gen == self.generation else { return }
            if let t = inText, !t.isEmpty { self.currentSource += t }
            if let t = outText, !t.isEmpty {
                self.currentTarget += t
                let s = self.currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.count > 300 || (s.count > 50 && ".?!。？！".contains(s.last ?? " ")) {
                    self.flush()
                }
            }
            if turnDone { self.flush() }
        }
    }

    /// q에서 호출
    private func startSendTimer() {
        sendTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + 0.04, repeating: 0.04)
        timer.setEventHandler { [weak self] in self?.sendPending() }
        sendTimer = timer
        timer.resume()
    }

    /// q에서 호출: 40ms마다 모인 소리를 보냄
    private func sendPending() {
        ticks += 1
        if ticks % 25 == 0 {  // 1초마다 화면 표시 갱신
            let sent = Double(sentBytes) / 32000.0       // 16kHz·16bit
            let recv = Double(receivedBytes) / 48000.0   // 24kHz·16bit
            let micSilent = Date().timeIntervalSince(lastMicData) > 3
            let text = String(format: "보낸 소리 %.0f초 · 받은 음성 %.0f초 · 끊김 신호 %d/%d", sent, recv, clearedCount, interruptCount)
                + (micSilent ? " · ⚠️ 마이크 소리가 안 들어와요" : "")
            DispatchQueue.main.async {
                guard self.isRunning else { return }
                self.stats = text + (self.restartTotal > 0 ? " · 엔진 재시작 \(self.restartTotal)" : "")
                self.secondsTick += 1
                if self.secondsTick % 30 == 1 { self.probeNetwork() }   // 30초마다 네트워크 속도 확인
                if let a = self.awaitingSince, Date().timeIntervalSince(a) > 8 { self.awaitingSince = nil }
                // 엔진이 멈춰 있으면 다시 켬
                if !self.engine.isRunning && Date().timeIntervalSince(self.lastAudioStart) > 1 {
                    self.scheduleRestart()
                } else if micSilent {
                    self.recoverAudio()
                }
            }
        }
        guard ready, !pending.isEmpty, let t = qTask else { return }
        let chunk = pending
        pending.removeAll(keepingCapacity: true)
        sentBytes += chunk.count
        let audio: [String: Any] = ["data": chunk.base64EncodedString(), "mime_type": "audio/pcm;rate=16000"]
        let realtime: [String: Any] = ["audio": audio]
        LiveTranslator.sendJSON(["realtime_input": realtime], on: t)
    }

    private func connectionLost(gen: Int, reason: String) {
        guard gen == generation, !userStopped, !isPaused else { return }
        q.async {
            self.ready = false
            self.sendTimer?.cancel()
            self.sendTimer = nil
        }
        let low = reason.lowercased()
        if low.contains("api key") || low.contains("api_key") || low.contains("permission") || low.contains("unauthenticated") {
            fail("API 키 문제로 연결하지 못했어요.\n\(reason.prefix(200))")
            return
        }
        let (primary, fallback) = isAssistant
            ? (LiveTranslator.assistantDefaultModel, LiveTranslator.assistantFallbackModel)
            : (LiveTranslator.defaultModel, LiveTranslator.fallbackModel)
        if model == primary &&
            (low.contains("not found") || low.contains("not supported") || low.contains("unknown model")) {
            model = fallback
            status = "모델을 바꿔 다시 연결해요 (\(model))"
            connect()
            return
        }
        failures += 1
        if failures >= 5 {
            fail("연결이 계속 끊겨요.\n\(reason.prefix(200))")
            return
        }
        status = "연결이 끊겨 다시 연결해요... (\(failures)/5)"
        let delay = Double(min(2 * failures, 8))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, !self.userStopped, gen == self.generation else { return }
            self.connect()
        }
    }

    /// 글자 종류로 대충 언어 판별 (한국어·일본어·영어·중국어)
    static func isLanguage(_ text: String, _ code: String) -> Bool {
        var hangul = 0, kana = 0, han = 0, latin = 0
        for u in text.unicodeScalars {
            switch u.value {
            case 0xAC00...0xD7A3, 0x1100...0x11FF, 0x3130...0x318F: hangul += 1
            case 0x3040...0x30FF: kana += 1
            case 0x4E00...0x9FFF: han += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            default: break
            }
        }
        let total = hangul + kana + han + latin
        guard total >= 3 else { return false }
        let t = Double(total)
        switch code {
        case "ko": return Double(hangul) / t > 0.6
        case "ja": return Double(kana) / t > 0.3
        case "en": return Double(latin) / t > 0.8
        case "zh-Hans", "zh": return kana == 0 && hangul == 0 && Double(han) / t > 0.8
        default: return false
        }
    }

    // MARK: - 지연 측정

    /// 메인: 마이크 소리 크기로 말 시작·끝을 판단
    private func trackSpeech(_ lv: Double) {
        let now = Date()
        if lv > 0.15 {
            lastVoice = now
            firstAudioAfterVoice = nil
            if !speaking {
                speaking = true
                awaitingSince = nil
            }
        } else if speaking && now.timeIntervalSince(lastVoice) > 0.5 {
            speaking = false
            if let f = firstAudioAfterVoice {
                // 말이 끝나는 사이에 이미 번역 음성이 오기 시작함
                record(f.timeIntervalSince(lastVoice))
            } else {
                awaitingSince = lastVoice
            }
        }
    }

    /// 메인: 번역(답) 음성 조각이 도착함
    private func audioArrived(_ t: Date) {
        guard isRunning, !isPaused else { return }
        if firstAudioAfterVoice == nil && t > lastVoice { firstAudioAfterVoice = t }
        if let a = awaitingSince {
            awaitingSince = nil
            record(t.timeIntervalSince(a))
        }
    }

    private func record(_ d: Double) {
        guard d > 0, d < 8 else { return }
        latencies.append(d)
        if latencies.count > 20 { latencies.removeFirst() }
        updateLatencyText()
    }

    private func updateLatencyText() {
        var parts: [String] = []
        if let last = latencies.last {
            let avg = latencies.reduce(0, +) / Double(latencies.count)
            parts.append(String(format: "말 끝→음성 %.1f초 (평균 %.1f초, %d회)", last, avg, latencies.count))
        } else {
            parts.append("말 끝→음성: 말해 보면 측정돼요")
        }
        if let n = netRTT { parts.append(String(format: "네트워크 %.2f초", n)) }
        if let s = setupTime { parts.append(String(format: "접속 %.1f초", s)) }
        var text = "⏱ " + parts.joined(separator: " · ")
        if let n = netRTT, n > 0.4 {
            text += "\n→ 네트워크가 느려요. 와이파이↔LTE를 바꿔 보세요."
        } else if netRTT != nil, latencies.count >= 3,
                  latencies.reduce(0, +) / Double(latencies.count) > 1.5 {
            text += "\n→ 네트워크는 괜찮아요. 남은 지연은 대부분 모델이 문장을 듣고 번역하는 시간이에요."
        }
        latency = text
    }

    /// 구글 서버까지 왕복 시간 (두 번째 요청 기준: 연결 재사용)
    private func probeNetwork() {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let s = URLSession.shared
        s.dataTask(with: req) { _, _, _ in
            let t0 = Date()
            s.dataTask(with: req) { [weak self] _, _, err in
                let d = Date().timeIntervalSince(t0)
                DispatchQueue.main.async {
                    guard let self = self, self.isRunning else { return }
                    self.netRTT = err == nil ? d : nil
                    self.updateLatencyText()
                }
            }.resume()
        }.resume()
    }

    private func flush() {
        let s = currentSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = currentTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty || !t.isEmpty {
            history.insert(Line(source: s, target: t), at: 0)
            if history.count > 100 { history.removeLast() }
            if isAssistant {
                TripLog.shared.add(kind: .camera, title: t.isEmpty ? s : t, text: "나: \(s)\nGemini: \(t)")
            } else {
                TripLog.shared.add(kind: .interpret, title: t.isEmpty ? s : t, text: "원문: \(s)\n번역: \(t)")
            }
        }
        currentSource = ""
        currentTarget = ""
    }
}

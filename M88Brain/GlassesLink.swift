import Foundation
import CoreBluetooth
import SwiftUI
import UIKit

/// HJT(57FF) 계열 안경 제어 (실험)
/// - 57FF: 33F5 = 명령 쓰기, 33F6 = 알림(AI 버튼 · 사진 조각 · 음성 조각)
/// - 56FF: 33F3 = 초기화 쓰기, 33F4 = 초기화 알림
/// 명령·순서·대기 시간은 DRLEE 앱(공식 앱 동작 재현)과 같게 맞춤.
/// FEF5 등 다른 서비스(펌웨어 업데이트용)는 절대 건드리지 않음.
final class GlassesLink: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = GlassesLink()

    enum ButtonAction: String, CaseIterable, Identifiable {
        case ask = "ask"
        case photo = "photo"
        case interpret = "interpret"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .ask: return "AI에게 묻기 (안경 마이크 · 필요하면 사진도)"
            case .photo: return "안경 카메라로 찍어서 번역"
            case .interpret: return "통역 일시정지 · 재개"
            }
        }
    }

    @Published var state = "연결 안 됨"
    @Published var ready = false
    @Published var busy = ""                 // 촬영 중 / 생각 중 / 읽는 중
    @Published var progress = ""
    @Published var lastImage: UIImage?
    @Published var lastAnswer = ""
    @Published var log: [String] = []
    @Published var battery: Int?               // 33F4 '0B xx' 응답 (추정)
    @Published var charging = false
    @Published var capturingNow = false         // 화면 버튼 잠금용
    @Published var voiceStage: VoiceStage = .idle
    @Published var lastQuestion = ""
    @Published var memoryTurns = 0
    @Published var followUp: Bool {
        didSet { UserDefaults.standard.set(followUp, forKey: "glassesFollowUp") }
    }
    @Published var streaming = false            // 안경 카메라 라이브용 연속 촬영 중
    @Published var frameSeconds: Double?        // 사진 한 장에 걸린 시간
    @Published var lastFrameAt: Date?
    @Published var photoParam: Int {            // 촬영 명령 04의 마지막 값 (실험)
        didSet { UserDefaults.standard.set(photoParam, forKey: "glassesPhotoParam") }
    }
    @Published var buttonAction: ButtonAction {
        didSet { UserDefaults.standard.set(buttonAction.rawValue, forKey: "glassesButton") }
    }
    @Published var autoConnect: Bool {
        didSet { UserDefaults.standard.set(autoConnect, forKey: "glassesAuto") }
    }

    // UUID
    private let svcMain = CBUUID(string: "57FF")
    private let svcInit = CBUUID(string: "56FF")
    private let chCmd = CBUUID(string: "33F5")
    private let chEvent = CBUUID(string: "33F6")
    private let chInitW = CBUUID(string: "33F3")
    private let chInitN = CBUUID(string: "33F4")

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var chars: [CBUUID: CBCharacteristic] = [:]
    private var subscribed: Set<CBUUID> = []
    private var wantConnected = false
    private var scanning = false

    // 초기화 (공식 앱과 같은 순서·대기 시간)
    private let initCodes = [11, 1, 12, 33, 72, 11, 11, 12, 72]
    private let initDelays: [Double] = [0.032, 0.070, 0.180, 0.400, 0.055, 1.700, 0.400, 0.600, 2.100]
    private var initializing = false
    private var initIndex = 0

    // 쓰기 (한 번에 하나)
    private var writeDone: ((Bool) -> Void)?
    private var writeToken = 0

    // 촬영
    private var capturing = false
    private var captureToken = 0
    private var photo = PhotoAssembler()
    private var lastPhotoPacketLog = Date.distantPast
    private var voicePackets = 0
    private var endAfterSpeech = false
    private enum Purpose { case translate, stream, voice }
    private var purpose: Purpose = .translate
    private var cameraSessionOpen = false       // 33F6 '06 … 01 04' = 안경 촬영 세션 열림
    private var captureStartedAt = Date()
    private var onStreamFrame: ((Data) -> Void)?
    private var streamFailures = 0
    private var streamUseFull = true
    private var shotParam = 1
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    // 앱의 다른 부분
    private weak var settings: AppSettings?
    private weak var speaker: Speaker?
    private weak var live: LiveTranslator?

    override init() {
        let d = UserDefaults.standard
        _buttonAction = Published(initialValue: ButtonAction(rawValue: d.string(forKey: "glassesButton") ?? "") ?? .ask)
        _autoConnect = Published(initialValue: d.bool(forKey: "glassesAuto"))
        let pp = d.integer(forKey: "glassesPhotoParam")
        _photoParam = Published(initialValue: (1...3).contains(pp) ? pp : 1)
        _followUp = Published(initialValue: d.object(forKey: "glassesFollowUp") as? Bool ?? true)
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        NotificationCenter.default.addObserver(forName: .m88AudioIdle, object: nil, queue: .main) { [weak self] _ in
            self?.speechFinished()
        }
    }

    func attach(settings: AppSettings, speaker: Speaker, live: LiveTranslator) {
        self.settings = settings
        self.speaker = speaker
        self.live = live
    }

    // MARK: - 기록

    private func note(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        log.insert("\(f.string(from: Date())) \(s)", at: 0)
        if log.count > 300 { log.removeLast(log.count - 300) }
    }

    static func hex(_ d: Data, max: Int = 24) -> String {
        let s = d.prefix(max).map { String(format: "%02X", $0) }.joined(separator: " ")
        return d.count > max ? s + " …" : s
    }

    // MARK: - 연결

    func connect() {
        wantConnected = true
        guard central.state == .poweredOn else {
            state = "블루투스가 켜지면 연결할게요"
            return
        }
        if let p = peripheral, p.state == .connected || p.state == .connecting {
            note("이미 연결 중이에요 (\(p.state == .connected ? "연결됨" : "응답 기다리는 중"))")
            return
        }

        // 1) 전에 연결했던 안경 (방금 응답이 없었으면 한 번 건너뜀)
        if !skipSavedOnce, let s = UserDefaults.standard.string(forKey: "glassesID"), let id = UUID(uuidString: s),
           let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            note("저장된 안경으로 연결: \(p.name ?? s)")
            open(p, fromSaved: true)
            return
        }
        skipSavedOnce = false
        // 2) 이미 아이폰에 붙어 있는 안경
        if let p = central.retrieveConnectedPeripherals(withServices: [svcMain]).first {
            note("이미 연결된 안경 사용: \(p.name ?? "")")
            open(p)
            return
        }
        // 3) 검색
        state = "안경 찾는 중... (Genimiro 앱은 완전히 꺼 주세요)"
        scanning = true
        central.scanForPeripherals(withServices: nil, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self = self, self.scanning else { return }
            self.central.stopScan()
            self.scanning = false
            if self.peripheral == nil { self.state = "안경을 못 찾았어요. 안경을 켜고 Genimiro 앱을 끈 뒤 다시 해 보세요." }
        }
    }

    func disconnect() {
        wantConnected = false
        if scanning { central.stopScan(); scanning = false }
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        resetSession()
        ready = false
        state = "연결 끊음"
    }

    /// 저장된 안경을 잊고 새로 찾기
    func forget() {
        disconnect()
        UserDefaults.standard.removeObject(forKey: "glassesID")
        peripheral = nil
        note("저장된 안경 지움")
    }

    private func open(_ p: CBPeripheral, fromSaved: Bool = false) {
        if scanning { central.stopScan(); scanning = false }
        peripheral = p
        p.delegate = self
        state = "연결 중... \(p.name ?? "")"
        central.connect(p, options: nil)
        // 응답이 없으면 아이폰은 끝없이 기다리므로 10초 뒤 다른 방법으로 다시 찾음
        connectAttempt += 1
        let attempt = connectAttempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self, attempt == self.connectAttempt, self.peripheral == p, p.state != .connected else { return }
            self.note("10초 동안 응답 없음 → 연결 취소하고 다시 찾기")
            self.central.cancelPeripheralConnection(p)
            self.peripheral = nil
            if fromSaved { self.skipSavedOnce = true }
            if self.wantConnected || self.autoConnect {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.connect() }
            } else {
                self.state = "안경이 응답하지 않아요. 안경을 껐다 켜고 다시 해 보세요."
            }
        }
    }

    private var connectAttempt = 0
    private var skipSavedOnce = false

    private func resetSession() {
        chars = [:]
        subscribed = []
        initializing = false
        capturing = false
        capturingNow = false
        cameraSessionOpen = false
        writeDone = nil
        photo.reset()
        busy = ""
        progress = ""
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if wantConnected || autoConnect { connect() }
        case .poweredOff:
            state = "블루투스가 꺼져 있어요"
            ready = false
        case .unauthorized:
            state = "블루투스 권한이 없어요 (설정 > M88 Brain)"
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        var uuids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        uuids += (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? []
        guard uuids.contains(svcMain) || name.uppercased().hasPrefix("M88") else { return }
        note("발견: \(name) (\(RSSI) dBm)")
        open(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p == peripheral else { return }
        UserDefaults.standard.set(p.identifier.uuidString, forKey: "glassesID")
        resetSession()
        state = "연결됨 · 서비스 확인 중"
        note("BLE 연결됨 · 쓰기 최대 \(p.maximumWriteValueLength(for: .withResponse))B")
        p.discoverServices([svcMain, svcInit])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard p == peripheral else { return }
        state = "연결 실패: \(error?.localizedDescription ?? "")"
        note(state)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p == peripheral else { return }
        ready = false
        if streaming { stopStream() }
        resetSession()
        note("연결 끊김" + (error.map { ": \($0.localizedDescription)" } ?? ""))
        if wantConnected || autoConnect {
            state = "연결 끊김 · 다시 연결 기다리는 중"
            central.connect(p, options: nil)   // 안경이 다시 켜지면 저절로 붙음 (백그라운드에서도)
        } else {
            state = "연결 끊김"
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let list = p.services ?? []
        note("서비스: " + list.map { $0.uuid.uuidString }.joined(separator: ", "))
        guard list.contains(where: { $0.uuid == svcMain }) else {
            state = "HJT(57FF) 계열 안경이 아니에요"
            return
        }
        for s in list {
            if s.uuid == svcMain { p.discoverCharacteristics([chCmd, chEvent], for: s) }
            if s.uuid == svcInit { p.discoverCharacteristics([chInitW, chInitN], for: s) }
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] { chars[c.uuid] = c }
        let need = [chCmd, chEvent, chInitW, chInitN]
        guard need.allSatisfy({ chars[$0] != nil }) else { return }
        note("필요한 특성 4개 확인 → 초기화 시작")
        beginInit()
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if let e = error {
            note("구독 실패 \(c.uuid.uuidString): \(e.localizedDescription)")
            state = "구독 실패"
            return
        }
        subscribed.insert(c.uuid)
        note("구독 \(c.uuid.uuidString)")
        if c.uuid == chInitN && initializing {
            nextInit()
        } else if c.uuid == chEvent {
            initializing = false
            ready = true
            state = "✓ 안경 준비 완료 · AI 버튼을 눌러 보세요"
            note("초기화 완료")
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        let ok = error == nil
        note("TX 결과 \(c.uuid.uuidString): " + (ok ? "OK" : (error?.localizedDescription ?? "실패")))
        let done = writeDone
        writeDone = nil
        done?(ok)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard let v = c.value else { return }
        if c.uuid == chEvent {
            handleEvent(v)
        } else {
            // 0B xx yy: 배터리 xx%, yy=1이면 충전 중 (같은 값이 1초마다 반복돼서 바뀔 때만 기록)
            if c.uuid == chInitN, v.count >= 3, v[0] == 0x0B, v[1] <= 100 {
                let b = Int(v[1]), ch = v[2] == 1
                if b != battery || ch != charging {
                    battery = b
                    charging = ch
                    note("배터리 \(b)%" + (ch ? " · 충전 중" : ""))
                }
                return
            }
            note("RX \(c.uuid.uuidString) (\(v.count)B) \(GlassesLink.hex(v))")
        }
    }

    // MARK: - 초기화

    private func beginInit() {
        initializing = true
        initIndex = 0
        state = "초기화 중..."
        guard let p = peripheral, let n = chars[chInitN] else { return }
        p.setNotifyValue(true, for: n)   // → nextInit
    }

    private func initData(_ code: Int) -> Data {
        var b = [UInt8](repeating: 0, count: 20)
        b[0] = UInt8(code)
        if code == 1 {
            // 현재 시각(현지 시간 기준 초)과 시간대
            let off = TimeZone.current.secondsFromGMT()
            let t = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970) + off)
            for i in 0..<4 { b[i + 1] = UInt8((t >> (8 * UInt32(i))) & 0xFF) }
            b[5] = UInt8(truncatingIfNeeded: off / 3600)
        }
        if code == 33 { b[1] = 107; b[2] = 111; b[3] = 45 }       // "ko-"
        if code == 72 {
            let a = Array("01 02 03 04 05 06 ".utf8)
            for (i, x) in a.enumerated() where i + 1 < 20 { b[i + 1] = x }
        }
        return Data(b)
    }

    private func nextInit() {
        guard initializing else { return }
        if initIndex >= initCodes.count {
            guard let p = peripheral, let e = chars[chEvent] else { return }
            p.setNotifyValue(true, for: e)   // → 준비 완료
            return
        }
        let i = initIndex
        initIndex += 1
        write(chInitW, initData(initCodes[i])) { [weak self] ok in
            guard let self = self, self.initializing else { return }
            guard ok else {
                self.initializing = false
                self.state = "초기화 실패 (기록을 확인하세요)"
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + self.initDelays[i]) { self.nextInit() }
        }
    }

    // MARK: - 쓰기

    private func command(_ a: Int, _ b: Int) -> Data {
        var d = [UInt8](repeating: 0, count: 20)
        d[0] = UInt8(a)
        d[2] = 1; d[4] = 1; d[6] = 1
        d[8] = UInt8(b)
        return Data(d)
    }

    private func write(_ uuid: CBUUID, _ data: Data, done: @escaping (Bool) -> Void) {
        guard let p = peripheral, p.state == .connected, let c = chars[uuid] else {
            note("쓰기 불가: \(uuid.uuidString) 없음")
            done(false)
            return
        }
        if writeDone != nil { note("이전 쓰기 응답 대기 중이었음 → 덮어씀") }
        writeToken += 1
        let token = writeToken
        writeDone = done
        note("TX \(uuid.uuidString) \(GlassesLink.hex(data, max: 20))")
        p.writeValue(data, for: c, type: .withResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self, self.writeToken == token, let d = self.writeDone else { return }
            self.writeDone = nil
            self.note("쓰기 응답 시간 초과")
            d(false)
        }
    }

    // MARK: - 안경에서 온 신호

    private func handleEvent(_ v: Data) {
        let b = [UInt8](v)
        if b == [1, 0, 1, 0, 1, 0, 1, 0, 1] {
            note("AI 버튼 (AI ON)")
            buttonPressed()
            return
        }
        if b == [1, 0, 1, 0, 1, 0, 1, 0, 0] {
            note("AI OFF")
            if voiceStage == .recording { stopRecording(reason: "AI OFF") }
            return
        }
        if b.count == 10 && b[0] == 6 {
            cameraSessionOpen = b[8] == 1
            note(cameraSessionOpen ? "안경 촬영 세션 열림" : "안경 촬영 세션 닫힘")
            return
        }
        if b.count >= 8 {
            let type = Int(b[0]) | (Int(b[1]) << 8)
            if type == 3 { photoPacket(v); return }
            if type == 2 {
                voicePackets += 1
                voicePacket(v)
                return
            }
        }
        note("RX 33F6 (\(v.count)B) \(GlassesLink.hex(v))")
    }

    private func buttonPressed() {
        if streaming {
            note("안경 카메라 라이브 중이라 버튼은 무시해요")
            return
        }
        if voiceStage == .recording {        // 말하는 중에 다시 누르면 질문 끝
            stopRecording(reason: "버튼")
            return
        }
        if voiceStage != .idle {
            note("이전 질문을 처리하는 중이에요")
            return
        }
        switch buttonAction {
        case .ask:
            startVoice()
        case .photo:
            capture()
        case .interpret:
            toggleInterpret()
            // 안경의 AI 세션은 바로 닫음 (통역은 폰 마이크로)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.endAISession() }
        }
    }

    private func toggleInterpret() {
        guard let live = live, let settings = settings else { return }
        if live.isRunning {
            if live.isPaused { live.resume() } else { live.pause() }
            note(live.isPaused ? "통역 일시정지" : "통역 재개")
        } else if UIApplication.shared.applicationState == .active {
            let d = UserDefaults.standard
            live.start(apiKey: settings.apiKey, model: settings.liveModel,
                       lang: d.string(forKey: "liveLang") ?? "ko",
                       mic: LiveTranslator.MicSource(rawValue: d.string(forKey: "liveMic") ?? "") ?? .phone,
                       toSpeaker: d.bool(forKey: "liveToSpeaker"))
            note("통역 시작")
        } else {
            note("화면이 꺼져 있어 통역을 새로 시작할 수 없어요 (켜진 상태에서 시작해 두면 일시정지·재개는 돼요)")
        }
    }

    private func endAISession() {
        // 다른 촬영이 진행 중이면 닫지 않음 (닫으면 사진 전송이 중간에 끊김)
        guard ready, !capturing, !streaming, voiceStage == .idle || voiceStage == .answering else { return }
        write(chCmd, command(5, 0)) { _ in }
    }

    // MARK: - 촬영

    /// 안경 카메라로 한 장 찍어서 번역 (AI 버튼 또는 화면의 시험 버튼)
    func capture() {
        guard ready, !capturing, !streaming, voiceStage == .idle else {
            note(streaming ? "안경 카메라 라이브 중이에요" : capturing ? "이미 촬영 중" : "안경이 준비되지 않았어요")
            return
        }
        purpose = .translate
        busy = "📷 촬영 중"
        beginBackground()
        shoot(full: true, timeout: 30)
    }

    /// 01 → (응답 후 0.5초) → 04 : 공식 앱 순서. full=false면 세션이 열려 있다고 보고 04만 보냄
    private func shoot(full: Bool, timeout: Double) {
        capturing = true
        capturingNow = true
        shotParam = photoParam
        captureToken += 1
        let token = captureToken
        photo.reset()
        progress = ""
        captureStartedAt = Date()
        let fire: () -> Void = { [weak self] in
            guard let self = self, token == self.captureToken, self.capturing else { return }
            self.write(self.chCmd, self.command(4, self.shotParam)) { ok in
                if !ok { self.captureFailed("촬영 명령 실패") }
            }
        }
        if full {
            write(chCmd, command(1, 2)) { [weak self] ok in
                guard let self = self, token == self.captureToken else { return }
                guard ok else { self.captureFailed("촬영 준비 명령 실패"); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { fire() }
            }
        } else {
            fire()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self = self, token == self.captureToken, self.capturing else { return }
            self.captureFailed("사진이 \(Int(timeout))초 안에 오지 않았어요")
        }
    }

    private func photoPacket(_ v: Data) {
        do {
            if let jpeg = try photo.accept(v) {
                capturing = false
        capturingNow = false
                captureToken += 1
                let took = Date().timeIntervalSince(captureStartedAt)
                frameSeconds = took
                lastFrameAt = Date()
                progress = String(format: "사진 %dKB · %.1f초", jpeg.count / 1024, took)
                note("사진 완료: \(jpeg.count)B · \(String(format: "%.1f", took))초")
                guard let img = UIImage(data: jpeg) else { captureFailed("사진을 열 수 없어요"); return }
                note("해상도 \(Int(img.size.width))x\(Int(img.size.height)) (04 값 \(shotParam))")
                lastImage = img
                switch purpose {
                case .translate:
                    analyze(jpeg)
                case .voice:
                    voicePhoto(jpeg)
                case .stream:
                    streamFailures = 0
                    streamUseFull = false
                    onStreamFrame?(jpeg)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.nextStreamFrame() }
                }
            } else {
                progress = "사진 받는 중 \(photo.count)/\(photo.total)"
                if Date().timeIntervalSince(lastPhotoPacketLog) > 1 {
                    lastPhotoPacketLog = Date()
                    note(progress)
                }
            }
        } catch {
            note("사진 조각 오류: \(error.localizedDescription)")
            photo.reset()
        }
    }

    private func captureFailed(_ why: String) {
        capturing = false
        capturingNow = false
        captureToken += 1
        note("촬영 실패: \(why)")
        progress = why
        if purpose == .stream {
            guard streaming else { return }
            streamFailures += 1
            streamUseFull = true          // 다음엔 01부터 다시
            if streamFailures >= 4 {
                note("연속 촬영이 계속 실패해서 멈춰요")
                stopStream()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.nextStreamFrame() }
            return
        }
        if purpose == .voice {
            voiceAnswerWithoutPhoto()
            return
        }
        busy = ""
        say("사진을 받지 못했어요.")
    }

    // MARK: - AI에게 묻기 (안경 마이크 → Gemini → 안경 스피커, 필요하면 안경 사진)

    enum VoiceStage: String {
        case idle, starting, recording, stopping, thinking, looking, answering
    }

    private var voiceToken = 0
    private var voiceFrames: [Data] = []
    private var voiceStartedAt = Date()
    private var frameSizes: [(Date, Int)] = []     // 말 끝 판단용 (프레임 크기)
    private var speechSeen = false
    private var quietSince: Date?
    private var questionOgg: Data?
    private var lastSizeLog = Date.distantPast
    private var meter = OpusLevelMeter()
    private var levels: [(Date, Double)] = []      // 말 끝 판단용 (소리 크기 dB)
    private var noiseDb: Double?
    private var isFollowUp = false                 // 답한 뒤 이어서 듣는 중
    // 대화 기억 (최근 6턴, 10분 지나면 새 대화)
    private var history: [[String: Any]] = []
    private var lastTurnAt = Date.distantPast
    private var turnPhoto: Data?

    /// AI 버튼 또는 화면 버튼
    func startVoice() { startVoice(followUp: false) }

    private func startVoice(followUp: Bool) {
        guard ready, !capturing, !streaming, voiceStage == .idle else {
            note("지금은 질문을 시작할 수 없어요 (\(voiceStage.rawValue))")
            return
        }
        if settings?.apiKey.isEmpty ?? true { note("Gemini API 키가 없어요"); return }
        speaker?.stop()
        voiceToken += 1
        let token = voiceToken
        voiceStage = .starting
        voiceFrames = []
        frameSizes = []
        levels = []
        noiseDb = nil
        meter = OpusLevelMeter()
        speechSeen = false
        quietSince = nil
        turnPhoto = nil
        isFollowUp = followUp
        busy = followUp ? "🎙 이어서 질문하세요 (5초)" : "🎙 마이크 준비 중"
        beginBackground()
        note("질문 시작: 01 → (1초) → 08 01")
        // 공식 앱 순서: 01 → 응답 후 1초 → 08 01(마이크 켜기)
        write(chCmd, command(1, 2)) { [weak self] ok in
            guard let self = self, token == self.voiceToken else { return }
            guard ok else { self.voiceFail("세션 시작 실패"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard token == self.voiceToken, self.voiceStage == .starting else { return }
                self.write(self.chCmd, self.command(8, 1)) { ok2 in
                    guard token == self.voiceToken else { return }
                    guard ok2 else { self.voiceFail("마이크 켜기 실패"); return }
                    self.voiceStage = .recording
                    self.voiceStartedAt = Date()
                    if !self.isFollowUp { self.busy = "🎙 듣는 중 · 말이 끝나면 저절로 멈춰요" }
                    self.note("마이크 켜짐 · 말하세요")
                    self.watchRecording(token)
                }
            }
        }
        // 전체 안전장치: 60초 안에 끝나지 않으면 정리
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self = self, token == self.voiceToken, self.voiceStage != .idle, self.voiceStage != .answering else { return }
            self.voiceFail("시간 초과")
        }
    }

    private func voicePacket(_ v: Data) {
        guard voiceStage == .recording else {
            if voicePackets % 50 == 1 { note("음성 조각 (질문 중 아님, 무시)") }
            return
        }
        guard let fs = GlassesVoice.frames(v) else {
            note("음성 조각 형식이 달라요 (\(v.count)B) \(GlassesLink.hex(v))")
            return
        }
        let now = Date()
        for f in fs {
            voiceFrames.append(f)
            frameSizes.append((now, f.count))
            if let db = meter.level(f) { levels.append((now, db)) }
        }
        if now.timeIntervalSince(lastSizeLog) > 1 {
            lastSizeLog = now
            let recent = frameSizes.suffix(25).map { $0.1 }
            var line = "음성 \(voiceFrames.count)프레임"
            if let mn = recent.min(), let mx = recent.max() { line += " · 크기 \(mn)~\(mx)B" }
            if let last = levels.last { line += String(format: " · 소리 %.0fdB", last.1) }
            if let n = noiseDb { line += String(format: " (주변 %.0fdB)", n) }
            if meter.failed { line += " · 소리 풀기 실패(크기로 판단)" }
            note(line)
        }
    }

    /// 말 끝 판단: 안경 음성을 풀어서 소리 크기로 판단 (못 풀면 압축 크기로)
    private func watchRecording(_ token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self, token == self.voiceToken, self.voiceStage == .recording else { return }
            let now = Date()
            let elapsed = now.timeIntervalSince(self.voiceStartedAt)
            if elapsed > 15 { self.stopRecording(reason: "15초 제한"); return }
            let quietNeeded = 0.7
            var decided = false

            if !self.meter.failed && self.levels.count >= 10 {
                decided = true
                // 주변 소리: 말하기 전 첫 0.3초, 이후엔 조용한 구간으로 천천히 따라감
                let dbs = self.levels.map { $0.1 }
                if self.noiseDb == nil {
                    let early = Array(dbs.prefix(15)).sorted()
                    self.noiseDb = early[early.count / 2]
                }
                let noise = self.noiseDb ?? -60
                let recent = self.levels.filter { now.timeIntervalSince($0.0) < 0.15 }.map { $0.1 }
                let cur = recent.max() ?? -90
                let loud = cur > max(noise + 12, -48)
                if loud {
                    self.speechSeen = true
                    self.quietSince = nil
                } else {
                    if !self.speechSeen { self.noiseDb = noise * 0.9 + cur * 0.1 }
                    if self.speechSeen {
                        if self.quietSince == nil { self.quietSince = now }
                        if let q = self.quietSince, now.timeIntervalSince(q) > quietNeeded {
                            self.stopRecording(reason: "말 끝남")
                            return
                        }
                    }
                }
            } else {
                let sizes = self.frameSizes.map { $0.1 }
                if sizes.count >= 25 {
                    let sorted = sizes.sorted()
                    let floor = sorted[sorted.count / 10]
                    let peak = sorted[sorted.count * 9 / 10]
                    if peak >= floor + 8 && peak >= floor * 3 / 2 {
                        decided = true
                        let threshold = floor + max(4, (peak - floor) / 3)
                        let last = self.frameSizes.filter { now.timeIntervalSince($0.0) < 0.2 }.map { $0.1 }
                        if (last.max() ?? 0) > threshold {
                            self.speechSeen = true
                            self.quietSince = nil
                        } else if self.speechSeen {
                            if self.quietSince == nil { self.quietSince = now }
                            if let q = self.quietSince, now.timeIntervalSince(q) > quietNeeded {
                                self.stopRecording(reason: "말 끝남(크기)")
                                return
                            }
                        }
                    }
                }
            }
            // 말을 안 하면: 이어서 듣기는 5초, 처음 질문은 7초
            let noSpeechLimit = self.isFollowUp ? 5.0 : 7.0
            if decided && !self.speechSeen && elapsed > noSpeechLimit {
                self.stopRecording(reason: "말소리 없음")
                return
            }
            if self.voiceFrames.isEmpty && elapsed > 4 {
                self.voiceFail("안경 마이크 소리가 안 와요")
                return
            }
            self.watchRecording(token)
        }
    }

    /// 화면의 '질문 끝' 버튼
    func finishQuestion() { stopRecording(reason: "화면 버튼") }

    private func stopRecording(reason: String) {
        guard voiceStage == .recording else { return }
        voiceStage = .stopping
        let token = voiceToken
        note("녹음 끝 (\(reason)) · \(voiceFrames.count)프레임")
        busy = (isFollowUp && !speechSeen) ? "" : "🤔 생각 중"
        write(chCmd, command(8, 0)) { [weak self] _ in
            guard let self = self, token == self.voiceToken else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.askGemini(token) }
        }
    }

    private func askGemini(_ token: Int) {
        guard token == voiceToken, voiceStage == .stopping else { return }
        if isFollowUp && !speechSeen {
            endConversationQuietly("이어서 질문 없음")
            return
        }
        guard voiceFrames.count >= 10, let settings = settings else {
            voiceFail("질문이 너무 짧아요")
            return
        }
        if Date().timeIntervalSince(lastTurnAt) > 600 && !history.isEmpty {
            history = []
            memoryTurns = 0
            note("10분이 지나서 새 대화로 시작")
        }
        voiceStage = .thinking
        let ogg = OggOpusWriter.make(packets: voiceFrames)
        questionOgg = ogg
        let secs = Double(voiceFrames.reduce(0) { $0 + GlassesVoice.samples($1) }) / 48000
        note(String(format: "음성 %.1f초 (%dKB) → Gemini", secs, ogg.count / 1024))
        let prompt = """
        첨부 음성은 스마트 안경을 쓴 사용자의 질문이야. 한국어로 받아쓰고 답해.
        눈앞의 물체·글자·장면을 봐야만 답할 수 있으면 capture를 true로 하고 answer는 비워 둬. 그 밖의 질문은 capture를 false로 하고 바로 답해.
        음성이 불분명하면 다시 말해 달라고 답해.
        앞에 나온 대화(있다면)는 이 사용자와 방금 나눈 대화야. '그거', '아까 그 메뉴', '두 번째 거'처럼 앞 내용을 가리키면 이어서 답해. 앞 대화에 있던 사진으로 답할 수 있으면 capture는 false로 해.
        반드시 JSON 하나만 출력: {"question":"받아쓴 질문","capture":false,"answer":"답"}
        \(settings.extraInstruction())
        \(AppSettings.speechRule)
        """
        let audio: [String: Any] = ["inline_data": ["mime_type": "audio/ogg", "data": ogg.base64EncodedString()]]
        let contents: [[String: Any]] = history + [["role": "user", "parts": [audio, ["text": prompt]]]]
        let key = settings.apiKey, model = settings.model
        Task { @MainActor in
            do {
                let raw = try await GeminiClient.generate(apiKey: key, model: model, contents: contents, json: true)
                guard token == self.voiceToken else { return }
                let (q, capture, answer) = GlassesLink.parseAnswer(raw)
                self.lastQuestion = q
                self.note("질문: \(q) · 사진 필요: \(capture)")
                if capture {
                    self.voiceStage = .looking
                    self.busy = "📷 보는 중"
                    self.purpose = .voice
                    self.shoot(full: false, timeout: 15)   // 01로 세션이 열려 있어서 04만
                } else {
                    self.voiceFinish(answer.isEmpty ? raw : answer, question: q)
                }
            } catch {
                guard token == self.voiceToken else { return }
                self.voiceFail("Gemini 오류: \(error.localizedDescription)")
            }
        }
    }

    private func voicePhoto(_ jpeg: Data) {
        guard voiceStage == .looking, let settings = settings, let ogg = questionOgg else { return }
        let token = voiceToken
        turnPhoto = jpeg
        busy = "🤔 사진 보고 생각 중"
        let prompt = "첨부한 음성 질문에 대해, 함께 첨부한 안경 카메라 사진을 근거로 한국어로 답해.\n" + GlassesLink.lowResNote + "\n" + settings.extraInstruction() + "\n" + AppSettings.speechRule
        let parts: [[String: Any]] = [
            ["inline_data": ["mime_type": "audio/ogg", "data": ogg.base64EncodedString()]],
            ["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
            ["text": prompt],
        ]
        let key = settings.apiKey, model = settings.model
        Task { @MainActor in
            do {
                let ans = try await GeminiClient.generate(apiKey: key, model: model, contents: self.history + [["role": "user", "parts": parts]])
                guard token == self.voiceToken else { return }
                self.voiceFinish(ans, question: self.lastQuestion)
            } catch {
                guard token == self.voiceToken else { return }
                self.voiceFail("Gemini 오류: \(error.localizedDescription)")
            }
        }
    }

    private func voiceAnswerWithoutPhoto() {
        guard voiceStage == .looking else { return }
        voiceFinish("사진을 받지 못해서 답하기 어려워요. 다시 한 번 물어봐 주세요.", question: lastQuestion)
    }

    private func voiceFinish(_ answer: String, question: String) {
        voiceStage = .answering
        lastAnswer = answer
        remember(question: question, photo: turnPhoto, answer: answer)
        note("답: \(answer.prefix(60))")
        TripLog.shared.add(kind: .camera, title: question.isEmpty ? String(answer.prefix(40)) : question,
                           text: "안경 질문: \(question)\n답: \(answer)")
        say(answer)
    }

    private var voiceFailed = false

    private func voiceFail(_ why: String) {
        note("질문 실패: \(why)")
        voiceFailed = true
        let wasRecording = voiceStage == .recording || voiceStage == .starting
        voiceToken += 1
        voiceStage = .answering
        if wasRecording { write(chCmd, command(8, 0)) { _ in } }
        say(why.hasPrefix("Gemini") ? "답을 받지 못했어요." : why + ".")
    }

    private func remember(question: String, photo: Data?, answer: String) {
        var userParts: [[String: Any]] = [["text": "(사용자 음성 질문) " + (question.isEmpty ? "(받아쓰기 없음)" : question)]]
        if let p = photo {
            userParts.append(["inline_data": ["mime_type": "image/jpeg", "data": p.base64EncodedString()]])
        }
        history.append(["role": "user", "parts": userParts])
        history.append(["role": "model", "parts": [["text": answer]]])
        if history.count > 12 { history.removeFirst(history.count - 12) }
        // 사진은 최근 2장만 남김 (보내는 양 줄이기)
        var photos = 0
        for i in stride(from: history.count - 1, through: 0, by: -1) {
            guard var parts = history[i]["parts"] as? [[String: Any]] else { continue }
            if parts.contains(where: { $0["inline_data"] != nil }) {
                photos += 1
                if photos > 2 {
                    parts.removeAll { $0["inline_data"] != nil }
                    parts.append(["text": "(이때 찍은 사진은 생략)"])
                    history[i]["parts"] = parts
                }
            }
        }
        lastTurnAt = Date()
        memoryTurns = history.count / 2
    }

    /// 대화 기억 지우기
    func resetConversation() {
        history = []
        memoryTurns = 0
        lastTurnAt = .distantPast
        note("대화 기억 지움")
    }

    private func endConversationQuietly(_ why: String) {
        note(why + " → 대화 대기 끝")
        voiceToken += 1
        voiceStage = .idle
        busy = ""
        isFollowUp = false
        endAISession()
        endBackground()
    }

    /// {"question","capture","answer"} 읽기 (코드블록이 섞여 와도)
    static func parseAnswer(_ raw: String) -> (String, Bool, String) {
        var t = raw
        if let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}"), a < b { t = String(t[a...b]) }
        guard let d = t.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return ("", false, raw) }
        let q = o["question"] as? String ?? ""
        let c = (o["capture"] as? Bool) ?? ((o["capture"] as? String) == "true")
        let a = o["answer"] as? String ?? ""
        return (q, c, a)
    }

    // MARK: - 안경 카메라 라이브 (사진을 쉬지 않고 계속 찍어서 넘김)

    func startStream(onFrame: @escaping (Data) -> Void) -> Bool {
        guard ready else { return false }
        if capturing { captureToken += 1; capturing = false; capturingNow = false }
        streaming = true
        purpose = .stream
        onStreamFrame = onFrame
        streamFailures = 0
        streamUseFull = true
        busy = "🎥 안경 카메라 라이브"
        note("연속 촬영 시작")
        nextStreamFrame()
        return true
    }

    func stopStream() {
        guard streaming else { return }
        streaming = false
        onStreamFrame = nil
        captureToken += 1
        capturing = false
        capturingNow = false
        busy = ""
        purpose = .translate
        note("연속 촬영 멈춤")
        endAISession()
    }

    private func nextStreamFrame() {
        guard streaming, ready, !capturing else { return }
        // 04만 보내는 지름길은 이 안경에서 안 됨(사진이 안 와서 15초씩 낭비) → 항상 01 → 04
        shoot(full: true, timeout: 20)
    }

    private func analyze(_ jpeg: Data) {
        guard let settings = settings else { return }
        busy = "🤔 번역 중"
        let prompt = settings.photoPrompt + "\n" + settings.extraInstruction() + "\n" + GlassesLink.lowResNote + "\n" + AppSettings.speechRule
        let key = settings.apiKey
        let model = settings.model
        // 메모리·전송량을 줄이려고 긴 변을 1600px로
        let data = GlassesLink.shrink(jpeg, maxSide: 1600)
        Task { @MainActor in
            do {
                let ans = try await GeminiClient.generate(apiKey: key, model: model, prompt: prompt, jpeg: data)
                self.lastAnswer = ans
                self.note("답: \(ans.prefix(60))")
                TripLog.shared.add(kind: .photo, title: String(ans.prefix(40)), text: "안경 카메라\n\(ans)")
                self.say(ans)
            } catch {
                self.lastAnswer = "오류: \(error.localizedDescription)"
                self.note(self.lastAnswer)
                self.say("번역하지 못했어요.")
            }
        }
    }

    private func say(_ text: String) {
        busy = "🔊 읽는 중"
        endAfterSpeech = true
        if let live = live, live.isRunning {
            // 통역 중이면 통역 소리 흐름에 끼워서 읽음 (오디오 설정을 건드리지 않게)
            live.speakAside(text, language: "ko-KR")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.speechFinished() }
        } else if let sp = speaker {
            sp.speak(text, rate: settings?.speechRate ?? 0.5)
        } else {
            speechFinished()
        }
    }

    private func speechFinished() {
        guard endAfterSpeech else { return }
        endAfterSpeech = false
        busy = ""
        let wasVoiceAnswer = voiceStage == .answering && !voiceFailed
        if voiceStage == .answering { voiceStage = .idle; voiceToken += 1 }
        voiceFailed = false
        if wasVoiceAnswer && followUp && ready {
            // 버튼 없이 이어서 질문 받기 (5초 안에 말이 없으면 끝)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self = self, self.voiceStage == .idle else { return }
                self.startVoice(followUp: true)
            }
            return
        }
        endAISession()   // 공식 앱처럼 답을 다 읽으면 05로 AI 세션 종료
        endBackground()
    }

    // MARK: - 백그라운드에서 끝까지 처리

    private func beginBackground() {
        endBackground()
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "glasses") { [weak self] in
            self?.endBackground()
        }
    }

    private func endBackground() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    static let lowResNote = "이 사진은 안경 카메라(640x480 저화질)로 찍은 거야. 확실히 읽히는 글자만 번역하고, 흐리거나 작아서 안 읽히는 부분은 절대 짐작해서 지어내지 마. 핵심 글자가 안 읽히면 '더 가까이서 다시 찍어 주세요'라고 짧게 말해."
    static let liveNote = "지금 화면은 폰이 아니라 안경 카메라 사진이야. 640x480 저화질이고 약 8~10초마다 한 장씩 갱신돼서 조금 늦을 수 있어. 확실히 보이는 것만 말하고, 글자가 안 읽히면 지어내지 말고 '조금 더 가까이 보고 몇 초만 기다려 주세요'라고 말해."

    static func shrink(_ jpeg: Data, maxSide: CGFloat) -> Data {
        guard let img = UIImage(data: jpeg) else { return jpeg }
        let m = max(img.size.width, img.size.height)
        guard m > maxSide else { return jpeg }
        let s = maxSide / m
        let size = CGSize(width: img.size.width * s, height: img.size.height * s)
        let r = UIGraphicsImageRenderer(size: size)
        let out = r.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        return out.jpegData(compressionQuality: 0.85) ?? jpeg
    }
}

// MARK: - 사진 조각 맞추기 (헤더: 종류=3, 전체 수, 번호, 길이 · 각 2바이트)

struct PhotoAssembler {
    private var parts: [Data?] = []
    private(set) var count = 0
    var total: Int { parts.count }

    enum Failure: LocalizedError {
        case bad(String)
        var errorDescription: String? {
            switch self {
            case .bad(let s): return s
            }
        }
    }

    mutating func reset() {
        parts = []
        count = 0
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | (Int(b[i + 1]) << 8) }

    mutating func accept(_ v: Data) throws -> Data? {
        let b = [UInt8](v)
        guard b.count >= 8, PhotoAssembler.u16(b, 0) == 3 else { return nil }
        let total = PhotoAssembler.u16(b, 2)
        let index = PhotoAssembler.u16(b, 4)
        let len = PhotoAssembler.u16(b, 6)
        guard total >= 1, total <= 4096, index >= 1, index <= total, len >= 1, len <= b.count - 8 else {
            throw Failure.bad("조각 머리말이 이상해요")
        }
        let chunk = Data(b[8..<(8 + len)])
        if index == 1 && (len < 2 || b[8] != 0xFF || b[9] != 0xD8) {
            throw Failure.bad("JPEG 시작 표시 없음")
        }
        if parts.isEmpty || (index == 1 && (count == parts.count || (parts[0] != nil && parts[0] != chunk))) {
            parts = Array(repeating: nil, count: total)
            count = 0
        }
        guard parts.count == total else { throw Failure.bad("전체 조각 수가 바뀌었어요") }
        if let old = parts[index - 1] {
            if old == chunk { return nil }
            throw Failure.bad("같은 번호에 다른 조각")
        }
        parts[index - 1] = chunk
        count += 1
        guard count == total else { return nil }
        var all = Data()
        for p in parts { if let p = p { all.append(p) } }
        // 끝 표시(FF D9)까지만
        let a = [UInt8](all)
        var end = -1
        var i = a.count - 2
        while i >= 0 {
            if a[i] == 0xFF && a[i + 1] == 0xD9 { end = i + 2; break }
            i -= 1
        }
        guard end > 0 else { throw Failure.bad("JPEG 끝 표시 없음") }
        return all.prefix(end)
    }
}

// MARK: - 화면

struct GlassesLinkView: View {
    @ObservedObject var link = GlassesLink.shared
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Text(link.state)
                if let b = link.battery {
                    Text("배터리(추정) \(b)%" + (link.charging ? " · 충전 중" : ""))
                        .font(.caption)
                        .foregroundColor(b < 20 ? .red : .secondary)
                }
                if !link.busy.isEmpty { Text(link.busy).foregroundColor(.blue) }
                if !link.progress.isEmpty { Text(link.progress).font(.caption).foregroundColor(.secondary) }
                if link.ready {
                    Button("연결 끊기", role: .destructive) { link.disconnect() }
                } else {
                    Button("안경 연결하기") { link.connect() }
                }
                Toggle("앱을 켜면 자동 연결", isOn: $link.autoConnect)
                Button("안경 다시 찾기 (연결이 멈췄을 때)") {
                    link.forget()
                    link.connect()
                }
            } footer: {
                Text("먼저 Genimiro 앱을 완전히 종료하세요 (안경은 한 앱하고만 연결돼요). 안경 소리가 아이폰 블루투스 오디오로도 연결돼 있어야 답이 안경에서 들려요.")
            }

            Section("AI 버튼을 누르면") {
                Picker("동작", selection: $link.buttonAction) {
                    ForEach(GlassesLink.ButtonAction.allCases) { a in Text(a.title).tag(a) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Button(link.voiceStage == .recording ? "🛑 질문 끝" : "🎙 지금 물어보기 (시험)") {
                    if link.voiceStage == .recording { link.finishQuestion() } else { link.startVoice() }
                }
                .disabled(!link.ready || link.streaming || (link.voiceStage != .idle && link.voiceStage != .recording))
                Toggle("답한 뒤 이어서 듣기 (5초)", isOn: $link.followUp)
                HStack {
                    Text("대화 기억 \(link.memoryTurns)턴 (10분 지나면 새 대화)")
                        .font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Button("기억 지우기") { link.resetConversation() }
                        .font(.caption)
                        .disabled(link.memoryTurns == 0)
                }
                Button("📷 지금 안경으로 찍어 보기 (시험)") { link.capture() }
                    .disabled(!link.ready || link.streaming || link.capturingNow)
            }

            Section {
                Picker("촬영 명령 04의 값", selection: $link.photoParam) {
                    Text("1 (기본)").tag(1)
                    Text("2").tag(2)
                    Text("3").tag(3)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("실험: 사진 크기")
            } footer: {
                Text("값을 바꾸고 '지금 찍어 보기'를 해서 기록의 해상도가 달라지는지 보세요. 사진이 안 오면 1로 되돌리세요.")
            }

            if link.lastImage != nil || !link.lastAnswer.isEmpty {
                Section("마지막 결과") {
                    if let img = link.lastImage {
                        Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 260)
                    }
                    if !link.lastQuestion.isEmpty { Text("질문: " + link.lastQuestion).font(.footnote).foregroundColor(.secondary) }
                    if !link.lastAnswer.isEmpty { Text(link.lastAnswer) }
                }
            }

            Section {
                Button(copied ? "복사했어요" : "기록 전체 복사") {
                    UIPasteboard.general.string = link.log.reversed().joined(separator: "\n")
                    copied = true
                }
                ForEach(Array(link.log.prefix(150).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(.caption2, design: .monospaced))
                }
            } header: {
                Text("기록 (안 될 때 복사해서 보내 주세요)")
            }
        }
        .navigationTitle("안경 AI 버튼 (실험)")
    }
}

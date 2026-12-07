import Foundation
import AVFoundation
import MediaPlayer
import Combine

extension Notification.Name {
    /// 앱의 다른 소리(TTS 등)가 끝나서 오디오 세션이 비었을 때
    static let m88AudioIdle = Notification.Name("m88AudioIdle")
}

/// 짧은 알림음과 무음 버퍼 (24kHz float 모노)
enum AudioCue {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    static func silence(seconds: Double = 1.0) -> AVAudioPCMBuffer {
        let n = AVAudioFrameCount(24000 * seconds)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buf.frameLength = n
        if let p = buf.floatChannelData?[0] {
            for i in 0..<Int(n) { p[i] = 0 }
        }
        return buf
    }

    /// freqs 음을 차례로 0.12초씩
    static func tone(_ freqs: [Double]) -> AVAudioPCMBuffer {
        let per = 2880  // 0.12초
        let n = AVAudioFrameCount(per * freqs.count)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buf.frameLength = n
        guard let p = buf.floatChannelData?[0] else { return buf }
        for (k, f) in freqs.enumerated() {
            for i in 0..<per {
                let t = Double(i) / 24000.0
                let env = min(1.0, Double(i) / 240.0, Double(per - i) / 240.0)  // 클릭 소리 없게 페이드
                p[k * per + i] = Float(sin(2 * Double.pi * f * t) * 0.25 * env)
            }
        }
        return buf
    }

    static var start: AVAudioPCMBuffer { tone([660, 880]) }
    static var stop: AVAudioPCMBuffer { tone([880, 660]) }
    static var error: AVAudioPCMBuffer { tone([330, 0, 330]) }
}

/// 이어폰(또는 안경) 탭 = 재생/일시정지 신호를 받아 통역을 켜고 끕니다.
/// 신호를 받으려면 앱이 '지금 재생 중'이어야 해서, 대기 중에는 무음을 계속 재생합니다.
final class TapControl: ObservableObject {
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "tapControl")
            if enabled { startStandby(cue: false) } else { stopStandby() }
            updateNowPlaying()
        }
    }
    @Published var lastEvent = ""

    var onToggle: (() -> Void)?

    private var isLiveRunning = false
    private var standbyEngine: AVAudioEngine?
    private var standbyPlayer: AVAudioPlayerNode?
    private var cancellable: AnyCancellable?
    private var lastTap = Date.distantPast
    private var attached = false
    private var watchdog: Timer?
    private weak var live: LiveTranslator?
    private var pendingCue: AVAudioPCMBuffer?
    private var restartPending = false

    init() {
        enabled = UserDefaults.standard.bool(forKey: "tapControl")
        let cc = MPRemoteCommandCenter.shared()
        for cmd in [cc.togglePlayPauseCommand, cc.playCommand, cc.pauseCommand] {
            cmd.isEnabled = true
            cmd.addTarget { [weak self] _ in
                guard let self = self, self.enabled else { return .commandFailed }
                DispatchQueue.main.async { self.handleTap() }
                return .success
            }
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: .m88AudioIdle, object: nil, queue: .main) { [weak self] _ in
            self?.restartStandby()
        }
        // iOS가 오디오 구성을 바꾸며 대기 엔진을 멈추면 다시 켬 (멈춘 채로 두면 탭 신호가 음악 앱으로 감)
        nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            guard let self = self, let eng = note.object as? AVAudioEngine, eng === self.standbyEngine else { return }
            self.scheduleRestart()
        }
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            self?.scheduleRestart()
        }
        // 2초마다 대기 소리가 살아 있는지 확인
        watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.enabled, !self.isLiveRunning else { return }
            if !(self.standbyEngine?.isRunning ?? false) {
                self.restartStandby()
            }
        }
    }

    private func scheduleRestart() {
        guard !restartPending else { return }
        restartPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.restartPending = false
            self.restartStandby()
        }
    }

    private func restartStandby() {
        guard enabled, !isLiveRunning else { return }
        stopStandby()
        startStandby(cue: false)
    }

    /// 통역 상태가 바뀔 때마다 대기 소리를 켜고 끔
    func attach(live: LiveTranslator) {
        guard !attached else { return }
        attached = true
        self.live = live
        cancellable = live.$isRunning
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] running in
                guard let self = self else { return }
                self.isLiveRunning = running
                if running {
                    self.stopStandby()
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.startStandby(cue: true)
                    }
                }
                self.updateNowPlaying()
            }
        if enabled { startStandby(cue: false) }
    }

    private func handleTap() {
        // 일부 이어폰은 한 번 탭에 신호를 두 번 보내서 1초 안의 중복은 무시
        guard Date().timeIntervalSince(lastTap) > 1.0 else { return }
        lastTap = Date()
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        lastEvent = "\(f.string(from: Date())) 탭 신호 받음"
        // 통역이 켜져 있으면: 일시정지 ↔ 재개 (마이크를 새로 켜지 않아서 잠긴 화면에서도 됨)
        if let live = live, live.isRunning {
            if live.isPaused { live.resume() } else { live.pause() }
            lastEvent = "\(f.string(from: Date())) " + (live.isPaused ? "일시정지" : "재개")
            updateNowPlaying()
            return
        }
        let wasRunning = live?.isRunning ?? false
        stopStandby()
        onToggle?()
        if !wasRunning {
            // 시작했는데 2.5초 뒤에도 안 켜져 있으면 실패: 경고음 + 이유 기록
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                guard let live = self.live, !live.isRunning else { return }
                self.lastEvent = "\(f.string(from: Date())) 시작 실패 (잠긴 화면에서는 처음 시작이 안 돼요. 화면을 켜고 시작한 뒤 잠그면 탭으로 일시정지·재개할 수 있어요): \(live.status)"
                self.pendingCue = AudioCue.error
                self.restartStandby()
            }
        }
    }

    private func startStandby(cue: Bool) {
        guard enabled, !isLiveRunning, standbyEngine == nil else { return }
        let s = AVAudioSession.sharedInstance()
        do {
            // 통역과 같은 '녹음 가능' 모드로 켜 둬야 화면이 잠긴 상태에서도 마이크를 켤 수 있음
            if s.category != .playAndRecord {
                try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            }
            try? s.setActive(true)
            let eng = AVAudioEngine()
            let p = AVAudioPlayerNode()
            eng.attach(p)
            eng.connect(p, to: eng.mainMixerNode, format: AudioCue.format)
            eng.prepare()
            try eng.start()
            if let c = pendingCue {
                p.scheduleBuffer(c, completionHandler: nil)
                pendingCue = nil
            } else if cue {
                p.scheduleBuffer(AudioCue.stop, completionHandler: nil)
            }
            p.scheduleBuffer(AudioCue.silence(), at: nil, options: .loops, completionHandler: nil)
            p.play()
            standbyEngine = eng
            standbyPlayer = p
            updateNowPlaying()
        } catch {
            lastEvent = "대기 시작 실패: \(error.localizedDescription)"
        }
    }

    private func stopStandby() {
        standbyPlayer?.stop()
        standbyEngine?.stop()
        standbyPlayer = nil
        standbyEngine = nil
    }

    private func updateNowPlaying() {
        guard enabled else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "M88 통역",
            MPMediaItemPropertyArtist: !isLiveRunning ? "대기 중 · 화면 켜고 탭하면 시작"
                : ((live?.isPaused ?? false) ? "일시정지 · 탭하면 재개" : "통역 중 · 탭하면 일시정지"),
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
    }
}

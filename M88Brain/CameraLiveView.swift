import SwiftUI
import AVFoundation
import UIKit

// MARK: - 카메라: 화면을 초당 1장 JPEG로 만들어 넘겨줌

final class CameraController: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var authorized = false
    @Published var running = false
    @Published var message = ""

    let session = AVCaptureSession()
    var onFrame: ((Data) -> Void)?

    private let videoQueue = DispatchQueue(label: "kr.m88.camera")
    private let ciContext = CIContext()
    private var configured = false
    private var lastFrame = Date.distantPast
    var sending = false   // true일 때만 프레임을 넘김

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authorized = true
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    self.authorized = ok
                    if ok { self.configureAndRun() } else { self.message = "카메라 권한이 필요해요." }
                }
            }
        default:
            authorized = false
            message = "카메라 권한이 꺼져 있어요. 설정 > M88 Brain에서 카메라를 허용해 주세요."
        }
    }

    func stop() {
        videoQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async { self.running = false }
        }
    }

    private func configureAndRun() {
        videoQueue.async {
            if !self.configured {
                self.session.beginConfiguration()
                // 통역용 오디오 세션을 카메라가 건드리지 않게
                self.session.automaticallyConfiguresApplicationAudioSession = false
                self.session.sessionPreset = .high
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                      let input = try? AVCaptureDeviceInput(device: device),
                      self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async { self.message = "카메라를 열지 못했어요." }
                    return
                }
                self.session.addInput(input)
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.videoQueue)
                if self.session.canAddOutput(output) { self.session.addOutput(output) }
                if let conn = output.connection(with: .video), conn.isVideoOrientationSupported {
                    conn.videoOrientation = .portrait
                }
                self.session.commitConfiguration()
                self.configured = true
            }
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async { self.running = true }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard sending, Date().timeIntervalSince(lastFrame) >= 1.0,
              let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFrame = Date()
        let ci = CIImage(cvPixelBuffer: pixel)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent),
              let jpeg = ImageTools.jpegForUpload(image: UIImage(cgImage: cg), maxSide: 768) else { return }
        onFrame?(jpeg)
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

// MARK: - 카메라 라이브 탭

struct CameraLiveView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var live: LiveTranslator          // 통역 (켜져 있으면 끔)
    @StateObject private var assistant = LiveTranslator()
    @StateObject private var camera = CameraController()
    @AppStorage("cameraToSpeaker") private var toSpeaker = false
    @AppStorage("cameraSource") private var source = "phone"     // phone / glasses
    @ObservedObject private var glasses = GlassesLink.shared
    @State private var glassesError = ""
    @State private var visible = false
    @ObservedObject private var router = AppRouter.shared

    var body: some View {
        NavigationStack {
            List {
                OfflineBanner()
                Section {
                    ZStack(alignment: .bottomLeading) {
                        if source == "glasses" {
                            Color.black
                            if let img = glasses.lastImage {
                                Image(uiImage: img).resizable().scaledToFit()
                            } else {
                                Text(glasses.ready ? "라이브를 시작하면 안경 화면이 여기 보여요" : "안경이 연결되지 않았어요\n(설정 > 안경 AI 버튼에서 연결)")
                                    .multilineTextAlignment(.center)
                                    .foregroundColor(.white)
                                    .padding()
                            }
                        } else if camera.authorized {
                            CameraPreview(session: camera.session)
                        } else {
                            Color.black
                            Text(camera.message.isEmpty ? "카메라 준비 중" : camera.message)
                                .foregroundColor(.white)
                                .padding()
                        }
                        if assistant.isRunning {
                            Label(liveLabel, systemImage: "eye")
                                .font(.caption)
                                .padding(6)
                                .background(.ultraThinMaterial)
                                .cornerRadius(6)
                                .padding(8)
                        }
                    }
                    .frame(height: 360)
                    .listRowInsets(EdgeInsets())
                }

                Section {
                    Button {
                        if assistant.isRunning {
                            assistant.stop()
                        } else {
                            startLive()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Label(assistant.isRunning ? "라이브 멈추기" : "라이브 시작",
                                  systemImage: assistant.isRunning ? "stop.fill" : "video.fill")
                                .font(.headline)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                    .foregroundColor(assistant.isRunning ? .red : .accentColor)
                    Picker("카메라", selection: $source) {
                        Text("폰 카메라").tag("phone")
                        Text("안경 카메라").tag("glasses")
                    }
                    .pickerStyle(.segmented)
                    .disabled(assistant.isRunning)
                    if source == "glasses" {
                        Text(glassesStatus)
                            .font(.caption)
                            .foregroundColor(glasses.ready ? .green : .orange)
                        if !glassesError.isEmpty {
                            Text(glassesError).font(.caption).foregroundColor(.red)
                        }
                    }
                    Toggle("답을 폰 스피커로", isOn: $toSpeaker)
                        .disabled(assistant.isRunning)
                    Text(assistant.status).font(.footnote).foregroundColor(.secondary)
                    if assistant.isRunning && !assistant.latency.isEmpty {
                        Text(assistant.latency)
                            .font(.caption)
                            .foregroundColor(.blue)
                    }
                    if !assistant.stats.isEmpty {
                        Text(assistant.stats).font(.caption).foregroundColor(.secondary)
                    }
                } footer: {
                    Text("시작한 뒤 카메라로 비추면서 말로 물어보세요. 예: \"이 메뉴판 번역해 줘\", \"이 중에 안 매운 거 뭐야?\", \"이 표지판 뭐라고 써 있어?\" 말을 하면 답하던 중에도 끊고 새로 들어요. 켜 두는 동안 계속 요금이 나가니 다 쓰면 멈추세요.")
                }

                if !assistant.currentSource.isEmpty || !assistant.currentTarget.isEmpty {
                    Section("지금") {
                        if !assistant.currentSource.isEmpty {
                            Text("나: " + assistant.currentSource)
                                .font(.footnote).foregroundColor(.secondary)
                        }
                        if !assistant.currentTarget.isEmpty {
                            Text(assistant.currentTarget).font(.body.bold())
                        }
                    }
                }

                if !assistant.history.isEmpty {
                    Section("대화 기록 (최근이 위)") {
                        ForEach(assistant.history) { line in
                            VStack(alignment: .leading, spacing: 4) {
                                if !line.source.isEmpty {
                                    Text("나: " + line.source).font(.footnote).foregroundColor(.secondary)
                                }
                                if !line.target.isEmpty {
                                    Text(line.target)
                                }
                            }
                            .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("카메라 라이브")
            .onChange(of: router.autoStartCamera) { _ in autoStartIfRequested() }
            .onAppear {
                visible = true
                let a = assistant
                camera.onFrame = { [weak a] jpeg in
                    a?.sendVideoFrame(jpeg)
                }
                if source == "phone" { camera.start() }
                autoStartIfRequested()
            }
            .onDisappear {
                visible = false
                // 안경 카메라 라이브는 폰을 주머니에 넣고 쓰므로 탭을 떠나도 계속 (멈추기 버튼으로 끔)
                if assistant.isRunning && source == "phone" { assistant.stop() }
                camera.stop()
            }
            .onChange(of: assistant.isRunning) { running in
                // 카메라는 탭이 보이는 동안 계속 켜 두고, 라이브 중일 때만 화면을 보냄
                camera.sending = running && source == "phone"
                if !running { glasses.stopStream() }
            }
            .onChange(of: source) { s in
                if s == "phone" { camera.start() } else { camera.stop() }
            }
        }
    }

    /// 단축어·Siri·동작 버튼으로 '카메라 라이브 시작'이 오면 바로 시작
    private func autoStartIfRequested() {
        guard router.autoStartCamera else { return }
        router.autoStartCamera = false
        guard !assistant.isRunning else { return }
        startLive()
    }

    private var liveLabel: String {
        guard source == "glasses" else { return "Gemini가 보는 중 (초당 1장)" }
        if let s = glasses.frameSeconds { return String(format: "안경 화면 · 장당 %.0f초", s) }
        return "안경 화면 · 장당 약 9초"
    }

    private var glassesStatus: String {
        guard glasses.ready else { return "안경 연결 필요 (설정 > 안경 AI 버튼)" }
        if let b = glasses.battery { return "✓ 안경 연결됨 · 배터리(추정) \(b)%" }
        return "✓ 안경 연결됨"
    }

    private func startLive() {
        glassesError = ""
        if source == "glasses" && !glasses.ready {
            glassesError = "안경이 준비되지 않았어요. 설정 > 안경 AI 버튼에서 먼저 연결하세요."
            glasses.connect()
            return
        }
        if live.isRunning { live.stop() }
        var instruction = settings.cameraInstruction + "\n" + settings.extraInstruction()
        if source == "glasses" { instruction += "\n" + GlassesLink.liveNote }
        assistant.startAssistant(apiKey: settings.apiKey,
                                 model: settings.cameraModel,
                                 instruction: instruction,
                                 toSpeaker: toSpeaker)
        if source == "glasses" {
            let a = assistant
            if !glasses.startStream(onFrame: { [weak a] jpeg in a?.sendVideoFrame(jpeg) }) {
                glassesError = "안경 연속 촬영을 시작하지 못했어요."
            }
        }
    }
}

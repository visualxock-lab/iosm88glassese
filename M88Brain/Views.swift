import SwiftUI
import PhotosUI
import UIKit

// MARK: - 안경 탭: 검색 · 계열 판별

struct GlassesView: View {
    @EnvironmentObject var ble: BLEManager

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: "dot.radiowaves.left.and.right")
                        Text(ble.state)
                    }
                    Button {
                        if ble.isScanning { ble.stopScan() } else { ble.startScan() }
                    } label: {
                        Label(ble.isScanning ? "검색 멈추기" : "안경 검색 (15초)",
                              systemImage: ble.isScanning ? "stop.circle" : "magnifyingglass")
                    }
                } footer: {
                    Text("Genimiro 앱이 안경을 붙잡고 있으면 안 보일 수 있어요. Genimiro 앱을 완전히 종료하고 검색하세요. 이 화면은 안경에 아무 값도 쓰지 않아요.")
                }

                Section("검색된 기기 (안경 후보가 위로)") {
                    if ble.devices.isEmpty {
                        Text(ble.isScanning ? "찾는 중..." : "검색 버튼을 눌러 주세요")
                            .foregroundColor(.secondary)
                    }
                    ForEach(ble.devices) { d in
                        NavigationLink {
                            DeviceDetailView(deviceID: d.id, title: d.name)
                        } label: {
                            DeviceRow(device: d)
                        }
                    }
                }
            }
            .navigationTitle("안경 연결")
        }
    }
}

struct DeviceRow: View {
    let device: DiscoveredDevice

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(device.name).font(.headline)
                Spacer()
                Text(device.alreadyConnected ? "연결됨" : "\(device.rssi) dBm")
                    .font(.caption).foregroundColor(.secondary)
            }
            ForEach(device.families, id: \.self) { f in
                Text("✓ \(f.name)").font(.caption).foregroundColor(.green)
            }
            if device.families.isEmpty && device.looksLikeM88 {
                Text("이름이 M88 · HJT(57FF) 계열일 가능성이 높아요 (눌러서 확인)")
                    .font(.caption).foregroundColor(.orange)
            }
            if !device.serviceUUIDs.isEmpty {
                Text(device.serviceUUIDs.map { $0.uuidString }.joined(separator: ", "))
                    .font(.caption2).foregroundColor(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

struct DeviceDetailView: View {
    @EnvironmentObject var ble: BLEManager
    let deviceID: UUID
    let title: String
    @State private var copied = false

    var body: some View {
        List {
            Section("상태") {
                Text(ble.connectionStatus.isEmpty ? "연결 준비 중" : ble.connectionStatus)
            }

            let families = Array(Set(ble.services.compactMap { $0.family })).sorted { $0.name < $1.name }
            if !families.isEmpty {
                Section("판별 결과") {
                    ForEach(families, id: \.self) { f in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.name).font(.headline).foregroundColor(.green)
                            Text(f.note).font(.caption)
                        }
                    }
                }
            }

            ForEach(ble.services) { s in
                Section {
                    ForEach(s.characteristics) { c in
                        HStack {
                            Text(c.uuid).font(.system(.caption, design: .monospaced))
                            Spacer()
                            Text(c.properties).font(.caption2).foregroundColor(.secondary)
                        }
                    }
                } header: {
                    HStack {
                        Text(s.uuid).font(.system(.caption, design: .monospaced))
                        if let f = s.family {
                            Text("· \(f.name)").foregroundColor(.green)
                        }
                    }
                }
            }

            if !ble.services.isEmpty {
                Section {
                    Button(copied ? "복사했어요" : "결과 전체 복사") {
                        UIPasteboard.general.string = ble.reportText()
                        copied = true
                    }
                    ShareLink(item: ble.reportText()) {
                        Label("결과 공유", systemImage: "square.and.arrow.up")
                    }
                } footer: {
                    Text("이 결과를 Claude에게 보내 주시면 계열에 맞는 기능을 만들어 드려요.")
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { ble.connect(deviceID) }
        .onDisappear { ble.disconnect() }
    }
}

// MARK: - Gemini 탭: 질문 · 사진 번역 · 음성 출력 시험

struct GeminiTestView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var speaker: Speaker

    @State private var question = ""
    @State private var photoItem: PhotosPickerItem?
    @State private var photoData: Data?
    @State private var answer = ""
    @State private var busy = false
    @State private var route = Speaker.currentRoute

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("소리 출력: \(route)")
                    Button("음성 출력 시험") {
                        speaker.speak("안녕하세요. 이 소리가 안경에서 들리면 성공이에요.", rate: settings.speechRate)
                        route = Speaker.currentRoute
                    }
                } footer: {
                    Text("안경을 아이폰에 블루투스로 연결해 두면 답변이 안경 스피커로 나와요.")
                }

                Section("질문하기") {
                    TextField("예: 도쿄에서 '계산해 주세요'는 일본어로 뭐야?", text: $question, axis: .vertical)
                        .lineLimit(1...4)
                    Button("물어보기") {
                        run(prompt: question + "\n\n" + AppSettings.speechRule, jpeg: nil)
                    }
                    .disabled(busy || question.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                Section("사진 번역") {
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label(photoData == nil ? "사진 고르기" : "다른 사진 고르기", systemImage: "photo")
                    }
                    if let data = photoData, let img = UIImage(data: data) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 220)
                    }
                    Button("번역하기") {
                        guard let data = photoData else { return }
                        run(prompt: settings.photoPrompt + "\n\n" + AppSettings.speechRule, jpeg: data)
                    }
                    .disabled(busy || photoData == nil)
                }

                Section("답변") {
                    if busy {
                        HStack { ProgressView(); Text("Gemini가 생각하는 중...") }
                    }
                    if !answer.isEmpty {
                        Text(answer).textSelection(.enabled)
                        HStack {
                            Button("다시 읽기") { speaker.speak(answer, rate: settings.speechRate) }
                            Spacer()
                            Button("멈추기") { speaker.stop() }
                                .disabled(!speaker.isSpeaking)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .navigationTitle("Gemini 시험")
            .onChange(of: photoItem) { newItem in
                Task {
                    guard let newItem = newItem,
                          let raw = try? await newItem.loadTransferable(type: Data.self) else { return }
                    photoData = ImageTools.jpegForUpload(raw)
                }
            }
            .onAppear { route = Speaker.currentRoute }
        }
    }

    private func run(prompt: String, jpeg: Data?) {
        busy = true
        answer = ""
        let key = settings.apiKey
        let model = settings.model
        Task {
            do {
                let text = try await GeminiClient.generate(apiKey: key, model: model, prompt: prompt, jpeg: jpeg)
                answer = text
                speaker.speak(text, rate: settings.speechRate)
            } catch {
                answer = "오류: \(error.localizedDescription)"
            }
            busy = false
            route = Speaker.currentRoute
        }
    }
}

// MARK: - 설정 탭

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var keyDraft = ""
    @State private var saved = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(settings.apiKey.isEmpty ? "API 키 붙여 넣기" : "저장됨 (바꾸려면 새로 입력)", text: $keyDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(saved ? "저장했어요" : "API 키 저장") {
                        settings.saveKey(keyDraft)
                        keyDraft = ""
                        saved = true
                    }
                    .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let url = URL(string: "https://aistudio.google.com/apikey") {
                        Link("Google AI Studio에서 키 발급", destination: url)
                    }
                } header: {
                    Text("Gemini API 키")
                } footer: {
                    Text("키는 이 아이폰의 키체인에만 저장돼요.")
                }

                Section {
                    TextField("모델 ID", text: $settings.model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("기본값으로 (\(AppSettings.defaultModel))") {
                        settings.model = AppSettings.defaultModel
                    }
                } header: {
                    Text("모델")
                }

                Section {
                    TextField("실시간 통역 모델 ID", text: $settings.liveModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("기본값으로 (\(LiveTranslator.defaultModel))") {
                        settings.liveModel = LiveTranslator.defaultModel
                    }
                } header: {
                    Text("실시간 통역 모델")
                } footer: {
                    Text("연결이 안 되면 자동으로 \(LiveTranslator.fallbackModel)로 바꿔 시도해요.")
                }

                Section {
                    TextEditor(text: $settings.photoPrompt)
                        .frame(minHeight: 110)
                    Button("기본값으로") { settings.photoPrompt = AppSettings.defaultPhotoPrompt }
                } header: {
                    Text("사진 번역 지시문")
                }

                Section {
                    Slider(value: $settings.speechRate, in: 0.2...0.8)
                } header: {
                    Text("읽기 속도")
                }

                Section {
                    Text("M88 Brain v0.2.1 · 통역 재시작 수정")
                    Text("안경 촬영·음성 기능은 안경 계열을 확인한 뒤 추가돼요.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .navigationTitle("설정")
        }
    }
}

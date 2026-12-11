import SwiftUI
import PhotosUI
import UIKit

// MARK: - 안경 탭: 검색 · 계열 판별

struct GlassesView: View {
    @EnvironmentObject var ble: BLEManager

    var body: some View {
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

// MARK: - 설정 탭

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var keyDraft = ""
    @State private var saved = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        GlassesLinkView()
                    } label: {
                        Label("안경 AI 버튼 · 안경 카메라 (실험)", systemImage: "camera.metering.center.weighted")
                    }
                    NavigationLink {
                        GlassesView()
                    } label: {
                        Label("안경 검색·계열 판별", systemImage: "eyeglasses")
                    }
                    NavigationLink {
                        TripLogView()
                    } label: {
                        Label("여행 기록 · 영수증", systemImage: "book")
                    }
                    NavigationLink {
                        OfflineView()
                    } label: {
                        Label("오프라인 모드", systemImage: "wifi.slash")
                    }
                }

                TravelSettingsSection()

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
                    TextField("카메라 라이브 모델 ID", text: $settings.cameraModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("기본값으로 (\(LiveTranslator.assistantDefaultModel))") {
                        settings.cameraModel = LiveTranslator.assistantDefaultModel
                    }
                    TextEditor(text: $settings.cameraInstruction)
                        .frame(minHeight: 110)
                    Button("지시문 기본값으로") { settings.cameraInstruction = LiveTranslator.defaultAssistantInstruction }
                } header: {
                    Text("카메라 라이브")
                } footer: {
                    Text("모델 연결이 안 되면 자동으로 \(LiveTranslator.assistantFallbackModel)로 바꿔 시도해요.")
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
                    Text("M88 Brain v1.2 · 안경 AI 버튼·안경 카메라(실험)")
                    Text("안경 촬영·음성 기능은 안경 계열을 확인한 뒤 추가돼요.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .navigationTitle("설정")
        }
    }
}

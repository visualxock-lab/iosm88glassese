import SwiftUI
import PhotosUI
import UIKit

// MARK: - Gemini 탭: 사진 번역 + 사진에 대해 이어서 질문 + 자유 질문

struct ChatTurn: Identifiable {
    let id = UUID()
    let isUser: Bool
    let text: String
}

struct GeminiTestView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var speaker: Speaker

    @State private var photoItem: PhotosPickerItem?
    @State private var photoData: Data?
    @State private var showCamera = false
    @State private var photoChat: [ChatTurn] = []     // 화면 표시용
    @State private var photoContents: [[String: Any]] = []  // Gemini에 보낼 대화 기록
    @State private var followUp = ""

    @State private var question = ""
    @State private var answer = ""

    @State private var busy = false
    @State private var route = Speaker.currentRoute
    @State private var showLog = false

    private var cameraAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    var body: some View {
        NavigationStack {
            Form {
                OfflineBanner()
                photoSection
                if !photoChat.isEmpty { photoChatSection }
                questionSection
                outputSection
            }
            .navigationTitle("사진")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showLog = true } label: { Label("여행 기록", systemImage: "book") }
                }
            }
            .sheet(isPresented: $showLog) { TripLogSheet() }
            .onChange(of: photoItem) { newItem in
                Task {
                    guard let newItem = newItem,
                          let raw = try? await newItem.loadTransferable(type: Data.self),
                          let jpeg = ImageTools.jpegForUpload(raw) else { return }
                    photoData = jpeg
                    translatePhoto()
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { image in
                    if let jpeg = ImageTools.jpegForUpload(image: image) {
                        photoData = jpeg
                        translatePhoto()
                    }
                }
                .ignoresSafeArea()
            }
            .onAppear { route = Speaker.currentRoute }
        }
    }

    // MARK: 화면 구성

    private var photoSection: some View {
        Section {
            HStack {
                if cameraAvailable {
                    Button {
                        showCamera = true
                    } label: {
                        Label("사진 찍기", systemImage: "camera")
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                }
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label("앨범에서 고르기", systemImage: "photo")
                }
                .buttonStyle(.borderless)
            }
            .disabled(busy)

            if let data = photoData, let img = UIImage(data: data) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 220)
                Button("다시 번역하기") { translatePhoto() }
                    .disabled(busy)
            }
        } header: {
            Text("사진 번역")
        } footer: {
            Text("찍거나 고르면 바로 번역해서 읽어 줘요. 지시문은 설정 탭에서 바꿀 수 있어요.")
        }
    }

    private var photoChatSection: some View {
        Section("이 사진에 대해") {
            ForEach(photoChat) { turn in
                HStack(alignment: .top) {
                    Image(systemName: turn.isUser ? "person.fill" : "sparkles")
                        .foregroundColor(turn.isUser ? .secondary : .accentColor)
                        .frame(width: 20)
                    Text(turn.text)
                        .foregroundColor(turn.isUser ? .secondary : .primary)
                        .textSelection(.enabled)
                }
            }
            TextField("예: 이 중에 안 매운 거 뭐야?", text: $followUp, axis: .vertical)
                .lineLimit(1...3)
            Button("질문하기") { askAboutPhoto() }
                .disabled(busy || followUp.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var questionSection: some View {
        Section {
            TextField("예: '계산해 주세요'는 일본어로 뭐야?", text: $question, axis: .vertical)
                .lineLimit(1...4)
            Button("물어보기") { askFree() }
                .disabled(busy || question.trimmingCharacters(in: .whitespaces).isEmpty)
            if !answer.isEmpty {
                Text(answer).textSelection(.enabled)
            }
        } header: {
            Text("자유 질문 (사진 없이)")
        }
    }

    private var outputSection: some View {
        Section {
            if busy {
                HStack { ProgressView(); Text("Gemini가 생각하는 중...") }
            }
            HStack {
                Button("멈추기") { speaker.stop() }
                    .disabled(!speaker.isSpeaking)
                Spacer()
                Button("음성 출력 시험") {
                    speaker.speak("안녕하세요. 이 소리가 들리면 성공이에요.", rate: settings.speechRate)
                    route = Speaker.currentRoute
                }
            }
            .buttonStyle(.borderless)
            Text("소리 출력: \(route)")
                .font(.caption)
                .foregroundColor(.secondary)
        } header: {
            Text("소리")
        }
    }

    // MARK: 동작

    private func translatePhoto() {
        guard let jpeg = photoData else { return }
        let first: [String: Any] = [
            "role": "user",
            "parts": [
                ["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
                ["text": settings.photoPrompt + "\n" + settings.extraInstruction() + "\n\n" + AppSettings.speechRule],
            ] as [[String: Any]],
        ]
        photoContents = [first]
        photoChat = []
        followUp = ""
        send(contents: photoContents) { text, ok in
            if ok {
                photoContents.append(["role": "model", "parts": [["text": text]]])
                TripLog.shared.add(kind: .photo, title: text, text: text)
            }
            photoChat.append(ChatTurn(isUser: false, text: text))
        }
    }

    private func askAboutPhoto() {
        let q = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !photoContents.isEmpty else { return }
        followUp = ""
        photoChat.append(ChatTurn(isUser: true, text: q))
        var contents = photoContents
        contents.append(["role": "user", "parts": [["text": q + "\n\n" + AppSettings.speechRule]]])
        send(contents: contents) { text, ok in
            if ok {
                photoContents = contents
                photoContents.append(["role": "model", "parts": [["text": text]]])
                TripLog.shared.add(kind: .photo, title: q, text: "질문: \(q)\n답: \(text)")
            }
            photoChat.append(ChatTurn(isUser: false, text: text))
        }
    }

    private func askFree() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        answer = ""
        let contents: [[String: Any]] = [["role": "user", "parts": [["text": q + "\n\n" + AppSettings.speechRule]]]]
        send(contents: contents) { text, _ in
            answer = text
        }
    }

    /// done(텍스트, 성공 여부)
    private func send(contents: [[String: Any]], done: @escaping (String, Bool) -> Void) {
        busy = true
        let key = settings.apiKey
        let model = settings.model
        Task {
            do {
                let text = try await GeminiClient.generate(apiKey: key, model: model, contents: contents)
                done(text, true)
                speaker.speak(text, rate: settings.speechRate)
            } catch {
                done("오류: \(error.localizedDescription)", false)
            }
            busy = false
            route = Speaker.currentRoute
        }
    }
}

// MARK: - 카메라

struct CameraPicker: UIViewControllerRepresentable {
    var onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker

        init(_ parent: CameraPicker) {
            self.parent = parent
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = info[.originalImage] as? UIImage
            parent.dismiss()
            if let image = image {
                parent.onImage(image)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

import Foundation
import Security
import AVFoundation
import UIKit

// MARK: - API 키 저장 (키체인, 실패하면 앱 설정에 저장)

enum KeychainStore {
    private static let service = "kr.m88.brain"
    private static let account = "gemini_api_key"
    private static let fallbackKey = "gemini_api_key_fallback"

    static func save(_ value: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackKey)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        if SecItemAdd(add as CFDictionary, nil) != errSecSuccess {
            UserDefaults.standard.set(value, forKey: fallbackKey)
        }
    }

    static func load() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
           let data = out as? Data, let s = String(data: data, encoding: .utf8) {
            return s
        }
        return UserDefaults.standard.string(forKey: fallbackKey) ?? ""
    }
}

// MARK: - 설정

final class AppSettings: ObservableObject {
    static let defaultModel = "gemini-3.5-flash-lite"
    static let defaultPhotoPrompt = "사진 속 외국어(메뉴판, 표지판, 안내문 등)를 한국어로 번역해 줘. 메뉴판이면 메뉴 이름과 가격만 알려 줘. 외국어가 없으면 사진 내용을 한두 문장으로 설명해 줘."
    static let speechRule = "답은 소리 내어 읽어 줄 거야. 마크다운, 이모지, 표, URL 없이 자연스러운 구어체로 짧게 답해."

    @Published var apiKey: String
    @Published var model: String { didSet { UserDefaults.standard.set(model, forKey: "model") } }
    @Published var photoPrompt: String { didSet { UserDefaults.standard.set(photoPrompt, forKey: "photoPrompt") } }
    @Published var speechRate: Double { didSet { UserDefaults.standard.set(speechRate, forKey: "speechRate") } }
    @Published var liveModel: String { didSet { UserDefaults.standard.set(liveModel, forKey: "liveModel") } }
    @Published var cameraModel: String { didSet { UserDefaults.standard.set(cameraModel, forKey: "cameraModel") } }
    @Published var cameraInstruction: String { didSet { UserDefaults.standard.set(cameraInstruction, forKey: "cameraInstruction") } }
    // 여행 설정
    @Published var travelLanguage: String { didSet { UserDefaults.standard.set(travelLanguage, forKey: "travelLanguage") } }
    @Published var travelCurrency: String { didSet { UserDefaults.standard.set(travelCurrency, forKey: "travelCurrency") } }
    @Published var priceConvert: Bool { didSet { UserDefaults.standard.set(priceConvert, forKey: "priceConvert") } }
    @Published var foodPrefs: String { didSet { UserDefaults.standard.set(foodPrefs, forKey: "foodPrefs") } }
    @Published var foodCard: String { didSet { UserDefaults.standard.set(foodCard, forKey: "foodCard") } }

    init() {
        apiKey = KeychainStore.load()
        model = UserDefaults.standard.string(forKey: "model") ?? AppSettings.defaultModel
        photoPrompt = UserDefaults.standard.string(forKey: "photoPrompt") ?? AppSettings.defaultPhotoPrompt
        let rate = UserDefaults.standard.double(forKey: "speechRate")
        speechRate = rate > 0 ? rate : 0.5
        liveModel = UserDefaults.standard.string(forKey: "liveModel") ?? LiveTranslator.defaultModel
        cameraModel = UserDefaults.standard.string(forKey: "cameraModel") ?? LiveTranslator.assistantDefaultModel
        cameraInstruction = UserDefaults.standard.string(forKey: "cameraInstruction") ?? LiveTranslator.defaultAssistantInstruction
        let d = UserDefaults.standard
        travelLanguage = d.string(forKey: "travelLanguage") ?? "일본어"
        travelCurrency = d.string(forKey: "travelCurrency") ?? "JPY"
        priceConvert = d.object(forKey: "priceConvert") as? Bool ?? true
        foodPrefs = d.string(forKey: "foodPrefs") ?? ""
        foodCard = d.string(forKey: "foodCard") ?? ""
    }

    /// 사진 번역·카메라 라이브 지시문 뒤에 붙는 여행 정보 (원화 환산, 음식 조건)
    func extraInstruction() -> String {
        var lines: [String] = []
        if priceConvert, let r = ExchangeRates.cachedRate(travelCurrency) {
            lines.append(String(format: "가격이 나오면 %@ 금액 뒤에 원화 환산을 괄호로 붙여 줘 (1 %@ = %.4f원, 대략 백 원 단위로).",
                                travelCurrency, travelCurrency, r))
        }
        let f = foodPrefs.trimmingCharacters(in: .whitespacesAndNewlines)
        if !f.isEmpty {
            lines.append("사용자의 음식 조건: \(f). 메뉴나 음식이 나오면 이 조건에 맞지 않을 수 있는 것을 꼭 짚어 줘.")
        }
        return lines.joined(separator: "\n")
    }

    func saveKey(_ key: String) {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        KeychainStore.save(k)
        apiKey = k
    }
}

// MARK: - Gemini 호출 (generateContent)

enum GeminiError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

enum GeminiClient {
    /// 한 번 묻고 답하기
    static func generate(apiKey: String, model: String, prompt: String, jpeg: Data? = nil) async throws -> String {
        var parts: [[String: Any]] = [["text": prompt]]
        if let jpeg = jpeg {
            parts.append(["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]])
        }
        return try await generate(apiKey: apiKey, model: model, contents: [["role": "user", "parts": parts]])
    }

    /// 여러 턴 대화 (contents: [{role, parts}])
    static func generate(apiKey: String, model: String, contents: [[String: Any]], json: Bool = false) async throws -> String {
        guard !apiKey.isEmpty else { throw GeminiError.message("설정 탭에서 Gemini API 키를 먼저 저장하세요.") }
        guard model.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil,
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")
        else { throw GeminiError.message("모델 ID를 확인하세요.") }

        let body: [String: Any] = [
            "contents": contents,
            "generationConfig": json
                ? ["maxOutputTokens": 2048, "responseMimeType": "application/json"] as [String: Any]
                : ["maxOutputTokens": 2048] as [String: Any],
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        guard code == 200 else {
            let serverMsg = ((json?["error"] as? [String: Any])?["message"] as? String)
                ?? String(data: data, encoding: .utf8) ?? ""
            var hint = ""
            switch code {
            case 400, 403: hint = " (API 키나 프로젝트 설정 확인)"
            case 404: hint = " (모델 ID 확인)"
            case 429: hint = " (무료 한도/요청 제한)"
            default: break
            }
            throw GeminiError.message("HTTP \(code)\(hint)\n\(serverMsg.prefix(300))")
        }

        guard let candidates = json?["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let resultParts = content["parts"] as? [[String: Any]]
        else { throw GeminiError.message("응답이 비었어요 (안전 필터일 수 있어요).") }

        let text = resultParts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw GeminiError.message("텍스트 답변이 없어요.") }
        return text
    }
}

// MARK: - 음성 읽기 (블루투스로 연결된 안경 스피커로 나감)

final class Speaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var isSpeaking = false
    private let synth = AVSpeechSynthesizer()

    override init() {
        super.init()
        synth.delegate = self
    }

    func speak(_ text: String, rate: Double = 0.5, language: String = "ko-KR") {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        let u = AVSpeechUtterance(string: Speaker.clean(text))
        u.voice = AVSpeechSynthesisVoice(language: language)
        let minR = Double(AVSpeechUtteranceMinimumSpeechRate)
        let maxR = Double(AVSpeechUtteranceMaximumSpeechRate)
        u.rate = Float(minR + (maxR - minR) * min(max(rate, 0), 1))
        synth.speak(u)
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
    }

    static var currentRoute: String {
        let outs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }
        return outs.isEmpty ? "알 수 없음" : outs.joined(separator: ", ")
    }

    /// 마크다운 기호·URL·이모지 등 읽기 거슬리는 것 제거
    static func clean(_ s: String) -> String {
        var t = s
        let patterns = ["(?s)```.*?```", "https?://\\S+", "(?m)^\\s*#{1,6}\\s*", "(?m)^\\s*[-*•>]\\s+", "[*_`~|]"]
        for p in patterns {
            t = t.replacingOccurrences(of: p, with: " ", options: .regularExpression)
        }
        t = String(t.unicodeScalars.filter { !$0.properties.isEmojiPresentation })
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finished() {
        DispatchQueue.main.async {
            self.isSpeaking = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            NotificationCenter.default.post(name: .m88AudioIdle, object: nil)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.isSpeaking = true }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished()
    }
}

// MARK: - 사진 줄이기 (전송 속도용)

enum ImageTools {
    static func jpegForUpload(_ data: Data, maxSide: CGFloat = 1280) -> Data? {
        guard let img = UIImage(data: data) else { return nil }
        return jpegForUpload(image: img, maxSide: maxSide)
    }

    static func jpegForUpload(image img: UIImage, maxSide: CGFloat = 1280) -> Data? {
        let size = img.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let out = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            img.draw(in: CGRect(origin: .zero, size: target))
        }
        return out.jpegData(compressionQuality: 0.8)
    }
}

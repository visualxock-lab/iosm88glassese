import Foundation
import Combine
import UserNotifications

/// 대화 도우미: 대화가 멈추면 다음에 할 말을 상대 언어로 추천(발음·뜻 포함)하고,
/// 알아 두면 좋은 팁이 있으면 함께 알림으로 보냄.
final class ConversationCoach: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    struct Suggestion {
        let language: String
        let voice: String
        let sentence: String
        let pronunciation: String
        let meaning: String
        let tip: String
    }

    @Published var autoSuggest: Bool {
        didSet {
            UserDefaults.standard.set(autoSuggest, forKey: "coachAuto")
            if autoSuggest { requestNotificationPermission() }
        }
    }
    @Published var speakSuggestion: Bool {
        didSet { UserDefaults.standard.set(speakSuggestion, forKey: "coachSpeak") }
    }
    @Published var last: Suggestion?
    @Published var busy = false
    @Published var message = ""

    static let silenceSeconds = 4.0     // 대화가 이만큼 멈추면 추천
    static let minInterval = 20.0       // 자동 추천 최소 간격

    private weak var live: LiveTranslator?
    private var settings: AppSettings?
    private var cancellable: AnyCancellable?
    private var changeToken = 0
    private var lastAutoTime = Date.distantPast
    private var lastSuggestedCount = -1

    override init() {
        autoSuggest = UserDefaults.standard.bool(forKey: "coachAuto")
        speakSuggestion = UserDefaults.standard.object(forKey: "coachSpeak") as? Bool ?? true
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func attach(live: LiveTranslator, settings: AppSettings) {
        guard self.live == nil else { return }
        self.live = live
        self.settings = settings
        // 대화 기록이 늘어날 때마다, 그 뒤로 몇 초간 조용하면 추천
        cancellable = live.$history
            .dropFirst()
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.changeToken += 1
                let token = self.changeToken
                DispatchQueue.main.asyncAfter(deadline: .now() + ConversationCoach.silenceSeconds) {
                    self.autoCheck(token: token)
                }
            }
    }

    private func autoCheck(token: Int) {
        guard autoSuggest, token == changeToken, let live = live,
              live.isRunning, !live.isPaused,
              live.currentSource.isEmpty, live.currentTarget.isEmpty,
              live.history.count != lastSuggestedCount,
              Date().timeIntervalSince(lastAutoTime) > ConversationCoach.minInterval else { return }
        lastAutoTime = Date()
        suggest()
    }

    /// 지금 대화를 보고 다음 말 추천받기 (버튼에서도 호출)
    func suggest() {
        guard !busy, let live = live, let settings = settings else { return }
        let transcript = live.recentTranscript()
        guard !transcript.isEmpty else {
            message = "아직 대화 내용이 없어요. 통역을 켜고 대화한 뒤 눌러 주세요."
            return
        }
        lastSuggestedCount = live.history.count
        busy = true
        message = ""
        let prompt = """
        다음은 해외에서 한국인 사용자가 현지 사람과 나눈 대화를 실시간으로 받아쓰고 번역한 기록이야 (오래된 것부터).
        '원문'에는 상대의 말과 사용자의 한국어 말이 섞여 있을 수 있어.

        \(transcript)

        대화가 잠시 멈췄어. 사용자가 다음에 상대에게 말하면 자연스러운 짧은 문장 하나를 상대의 언어로 추천해 줘.
        또 지금 상황에서 사용자가 꼭 알면 좋은 짧은 팁(예: 결제 방법, 주의할 점, 상대가 한 말의 숨은 뜻)이 있으면 한 문장으로, 없으면 빈 문자열로.
        아래 JSON 형식으로만 답해:
        {"language": "상대 언어 이름(한국어)", "voice": "그 언어의 BCP-47 코드 (예: ja-JP, en-US, zh-CN)", "sentence": "추천 문장(상대 언어)", "pronunciation": "추천 문장의 발음을 한글로", "meaning": "한국어 뜻", "tip": "팁 또는 빈 문자열"}
        """
        let contents: [[String: Any]] = [["role": "user", "parts": [["text": prompt]]]]
        let key = settings.apiKey
        let model = settings.model
        Task {
            do {
                let text = try await GeminiClient.generate(apiKey: key, model: model, contents: contents, json: true)
                guard let s = ConversationCoach.parse(text) else {
                    await MainActor.run {
                        self.message = "추천을 해석하지 못했어요."
                        self.busy = false
                    }
                    return
                }
                await MainActor.run {
                    self.last = s
                    self.busy = false
                    self.deliver(s)
                }
            } catch {
                await MainActor.run {
                    self.message = "추천 실패: \(error.localizedDescription)"
                    self.busy = false
                }
            }
        }
    }

    private static func parse(_ text: String) -> Suggestion? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}") { t = String(t[a...b]) }
        guard let d = t.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let sentence = o["sentence"] as? String, !sentence.isEmpty else { return nil }
        return Suggestion(language: o["language"] as? String ?? "",
                          voice: o["voice"] as? String ?? "",
                          sentence: sentence,
                          pronunciation: o["pronunciation"] as? String ?? "",
                          meaning: o["meaning"] as? String ?? "",
                          tip: (o["tip"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func deliver(_ s: Suggestion) {
        // 1) 알림 (잠금 화면·애플워치에서도 보임)
        let c = UNMutableNotificationContent()
        c.title = "💬 \(s.sentence)"
        var body: [String] = []
        if !s.pronunciation.isEmpty { body.append("발음: \(s.pronunciation)") }
        if !s.meaning.isEmpty { body.append("뜻: \(s.meaning)") }
        if !s.tip.isEmpty { body.append("💡 \(s.tip)") }
        c.body = body.joined(separator: "\n")
        let req = UNNotificationRequest(identifier: "coach-\(UUID().uuidString)", content: c, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)

        // 2) 추천 문장을 원어민 발음으로 이어폰에 한 번
        if speakSuggestion, let live = live, live.isRunning, !live.isPaused {
            live.speakAside(s.sentence, language: s.voice.isEmpty ? "en-US" : s.voice)
        }
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // 앱이 켜져 있을 때도 알림 배너를 보여 줌
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}

import SwiftUI

// MARK: - 여행지 통화·언어

struct TravelCurrency: Hashable {
    let code: String
    let name: String
}

struct TravelLanguage: Hashable {
    let name: String    // Gemini에 줄 이름
    let voice: String   // 읽어 줄 때 쓸 목소리 (BCP-47)
}

enum Travel {
    static let currencies: [TravelCurrency] = [
        TravelCurrency(code: "JPY", name: "일본 엔"),
        TravelCurrency(code: "USD", name: "미국 달러"),
        TravelCurrency(code: "CNY", name: "중국 위안"),
        TravelCurrency(code: "TWD", name: "대만 달러"),
        TravelCurrency(code: "HKD", name: "홍콩 달러"),
        TravelCurrency(code: "EUR", name: "유로"),
        TravelCurrency(code: "THB", name: "태국 바트"),
        TravelCurrency(code: "VND", name: "베트남 동"),
    ]

    static let languages: [TravelLanguage] = [
        TravelLanguage(name: "일본어", voice: "ja-JP"),
        TravelLanguage(name: "영어", voice: "en-US"),
        TravelLanguage(name: "중국어(간체)", voice: "zh-CN"),
        TravelLanguage(name: "중국어(번체)", voice: "zh-TW"),
        TravelLanguage(name: "태국어", voice: "th-TH"),
        TravelLanguage(name: "베트남어", voice: "vi-VN"),
        TravelLanguage(name: "프랑스어", voice: "fr-FR"),
        TravelLanguage(name: "스페인어", voice: "es-ES"),
    ]

    static func voice(for languageName: String) -> String {
        languages.first(where: { $0.name == languageName })?.voice ?? "ja-JP"
    }
}

// MARK: - 환율 (하루 한 번 받아서 저장 → 오프라인에서도 마지막 값 사용)

enum ExchangeRates {
    /// 1 currency = ? 원
    static func cachedRate(_ currency: String) -> Double? {
        let v = UserDefaults.standard.double(forKey: "rate_\(currency)")
        return v > 0 ? v : nil
    }

    static func cachedDate(_ currency: String) -> Date? {
        UserDefaults.standard.object(forKey: "rateDate_\(currency)") as? Date
    }

    static func refresh(_ currency: String, force: Bool = false) async {
        if !force, let d = cachedDate(currency), Date().timeIntervalSince(d) < 12 * 3600 { return }
        guard let url = URL(string: "https://open.er-api.com/v6/latest/\(currency)") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let rates = o["rates"] as? [String: Any],
                  let krw = (rates["KRW"] as? NSNumber)?.doubleValue, krw > 0 else { return }
            UserDefaults.standard.set(krw, forKey: "rate_\(currency)")
            UserDefaults.standard.set(Date(), forKey: "rateDate_\(currency)")
        } catch {
            // 통신이 안 되면 마지막 값을 계속 씀
        }
    }
}

// MARK: - 크게 보여주기 (상대에게 화면을 돌려 보여줄 때)

struct BigTextView: View {
    let text: String
    let korean: String
    let voice: String
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var speaker: Speaker
    @EnvironmentObject var live: LiveTranslator
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        ZStack {
            Color.white.ignoresSafeArea()
            VStack(spacing: 24) {
                Spacer()
                Text(text)
                    .font(.system(size: 54, weight: .bold))
                    .foregroundColor(.black)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.3)
                    .padding(.horizontal)
                if !korean.isEmpty {
                    Text(korean)
                        .font(.title3)
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                Spacer()
                HStack(spacing: 16) {
                    Button {
                        if live.isRunning {
                            live.speakAside(text, language: voice)
                        } else {
                            speaker.speak(text, rate: settings.speechRate, language: voice)
                        }
                    } label: {
                        Label("소리로 읽기", systemImage: "speaker.wave.2.fill")
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            .background(Color.black.opacity(0.08))
                            .cornerRadius(12)
                    }
                    Button {
                        dismiss()
                    } label: {
                        Label("닫기", systemImage: "xmark")
                            .padding(.horizontal, 18).padding(.vertical, 12)
                            .background(Color.black.opacity(0.08))
                            .cornerRadius(12)
                    }
                }
                .foregroundColor(.black)
                .padding(.bottom, 30)
            }
        }
    }
}

// MARK: - 상대에게 보여주기 (통역 탭 안 섹션)

struct ShowToOtherSection: View {
    @EnvironmentObject var settings: AppSettings

    @State private var input = ""
    @State private var translated = ""
    @State private var shownKorean = ""
    @State private var busy = false
    @State private var error = ""
    @State private var showBig = false
    @State private var showCard = false

    static let presets = ["계산해 주세요", "화장실이 어디예요?", "이거 하나 주세요", "카드 결제 되나요?",
                          "추천 메뉴가 뭐예요?", "두 명이에요", "포장해 주세요", "조금 천천히 말해 주세요"]

    var body: some View {
        Section {
            TextField("한국어로 쓰기 (키보드 마이크로 말해도 돼요)", text: $input, axis: .vertical)
                .lineLimit(1...3)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(ShowToOtherSection.presets, id: \.self) { p in
                        Button(p) { input = p; translate() }
                            .font(.caption)
                            .buttonStyle(.bordered)
                    }
                }
            }
            Button {
                translate()
            } label: {
                HStack {
                    Label("\(settings.travelLanguage)로 크게 보여주기", systemImage: "rectangle.and.text.magnifyingglass")
                    if busy { Spacer(); ProgressView() }
                }
            }
            .disabled(busy || input.trimmingCharacters(in: .whitespaces).isEmpty)
            if !settings.foodCard.isEmpty {
                Button {
                    showCard = true
                } label: {
                    Label("음식 조건 카드 보여주기", systemImage: "fork.knife")
                }
            }
            if !error.isEmpty {
                Text(error).font(.caption).foregroundColor(.red)
            }
        } header: {
            Text("상대에게 보여주기")
        } footer: {
            Text("시끄러운 곳에서는 화면을 돌려 보여주는 게 빨라요. 여행지 언어는 설정 탭에서 바꿔요.")
        }
        .fullScreenCover(isPresented: $showBig) {
            BigTextView(text: translated, korean: shownKorean, voice: Travel.voice(for: settings.travelLanguage))
        }
        .fullScreenCover(isPresented: $showCard) {
            BigTextView(text: settings.foodCard, korean: settings.foodPrefs, voice: Travel.voice(for: settings.travelLanguage))
        }
    }

    private func translate() {
        let ko = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ko.isEmpty, !busy else { return }
        busy = true
        error = ""
        let prompt = "다음 한국어를 \(settings.travelLanguage)로 번역해. 현지 가게 직원이나 행인에게 보여 줄 공손하고 자연스러운 문장으로. 번역문만 출력해.\n\n\(ko)"
        let key = settings.apiKey
        let model = settings.model
        Task {
            do {
                let t = try await GeminiClient.generate(apiKey: key, model: model, prompt: prompt)
                translated = t
                shownKorean = ko
                busy = false
                showBig = true
            } catch {
                self.error = error.localizedDescription
                busy = false
            }
        }
    }
}

// MARK: - 설정 탭의 여행 설정 섹션

struct TravelSettingsSection: View {
    @EnvironmentObject var settings: AppSettings
    @State private var making = false
    @State private var cardError = ""
    @State private var rateText = ""

    var body: some View {
        Section {
            Picker("여행지 언어", selection: $settings.travelLanguage) {
                ForEach(Travel.languages, id: \.self) { l in Text(l.name).tag(l.name) }
            }
            Picker("여행지 통화", selection: $settings.travelCurrency) {
                ForEach(Travel.currencies, id: \.self) { c in Text("\(c.name) (\(c.code))").tag(c.code) }
            }
            Toggle("가격에 원화 환산 붙이기", isOn: $settings.priceConvert)
            HStack {
                Text(rateText).font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("환율 새로고침") {
                    Task {
                        await ExchangeRates.refresh(settings.travelCurrency, force: true)
                        updateRateText()
                    }
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        } header: {
            Text("여행 설정")
        } footer: {
            Text("사진 번역과 카메라 라이브에서 가격이 나오면 원화를 괄호로 붙여 줘요. 환율은 하루 한 번 받아 두고, 통신이 안 되면 마지막 값을 써요.")
        }
        .onAppear { updateRateText() }
        .onChange(of: settings.travelCurrency) { c in
            Task {
                await ExchangeRates.refresh(c)
                updateRateText()
            }
        }

        Section {
            TextEditor(text: $settings.foodPrefs)
                .frame(minHeight: 70)
            Button {
                makeCard()
            } label: {
                HStack {
                    Label("점원용 카드 만들기 (\(settings.travelLanguage))", systemImage: "fork.knife")
                    if making { Spacer(); ProgressView() }
                }
            }
            .disabled(making || settings.foodPrefs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !settings.foodCard.isEmpty {
                Text(settings.foodCard).font(.footnote)
            }
            if !cardError.isEmpty {
                Text(cardError).font(.caption).foregroundColor(.red)
            }
        } header: {
            Text("음식 조건")
        } footer: {
            Text("예: 돼지고기 안 먹어요, 매운 거 못 먹어요, 날것 싫어요. 메뉴를 번역할 때 맞지 않는 음식을 짚어 주고, 통역 탭의 '음식 조건 카드'로 점원에게 보여줄 수 있어요.")
        }
    }

    private func updateRateText() {
        let c = settings.travelCurrency
        if let r = ExchangeRates.cachedRate(c) {
            let f = DateFormatter()
            f.dateFormat = "M/d HH:mm"
            let d = ExchangeRates.cachedDate(c).map { f.string(from: $0) } ?? "-"
            rateText = String(format: "1 %@ = %.2f원 (%@ 기준)", c, r, d)
        } else {
            rateText = "환율 정보 없음"
        }
    }

    private func makeCard() {
        let prefs = settings.foodPrefs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefs.isEmpty else { return }
        making = true
        cardError = ""
        let prompt = "식당 점원에게 보여 줄 카드 문구를 \(settings.travelLanguage)로 써 줘. 손님의 음식 조건: \(prefs). 정중하고 짧게 2~4문장, 이 조건에 맞게 조리하거나 메뉴를 추천해 달라는 부탁을 포함해. 카드 문구만 출력해."
        let key = settings.apiKey
        let model = settings.model
        Task {
            do {
                let t = try await GeminiClient.generate(apiKey: key, model: model, prompt: prompt)
                settings.foodCard = t
            } catch {
                cardError = error.localizedDescription
            }
            making = false
        }
    }
}

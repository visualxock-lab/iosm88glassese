import SwiftUI
import PhotosUI

// MARK: - 여행 기록 저장소 (앱 안 문서 폴더에 JSON으로)

enum LogKind: String, Codable, CaseIterable {
    case interpret = "통역"
    case camera = "카메라"
    case photo = "사진"
    case navigate = "길안내"
    case receipt = "영수증"
    case offline = "오프라인"

    var icon: String {
        switch self {
        case .interpret: return "waveform"
        case .camera: return "camera.viewfinder"
        case .photo: return "photo"
        case .navigate: return "map"
        case .receipt: return "receipt"
        case .offline: return "wifi.slash"
        }
    }
}

struct LogEntry: Codable, Identifiable {
    var id = UUID()
    var date: Date
    var kind: LogKind
    var title: String
    var text: String
    var amountKRW: Double?
}

final class TripLog: ObservableObject {
    static let shared = TripLog()
    @Published private(set) var entries: [LogEntry] = []

    private let url: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("triplog.json")
    }()
    private var saveWork: DispatchWorkItem?

    private init() {
        if let d = try? Data(contentsOf: url) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            entries = (try? dec.decode([LogEntry].self, from: d)) ?? []
        }
    }

    func add(kind: LogKind, title: String, text: String, amountKRW: Double? = nil) {
        let e = LogEntry(date: Date(), kind: kind,
                         title: String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)),
                         text: text, amountKRW: amountKRW)
        DispatchQueue.main.async {
            self.entries.append(e)
            if self.entries.count > 3000 { self.entries.removeFirst(self.entries.count - 3000) }
            self.scheduleSave()
        }
    }

    func clear() {
        entries.removeAll()
        scheduleSave()
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let snapshot = entries
        let target = url
        let w = DispatchWorkItem {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            if let d = try? enc.encode(snapshot) { try? d.write(to: target, options: .atomic) }
        }
        saveWork = w
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0, execute: w)
    }

    /// Gemini에 넘길 기록 텍스트 (최근 것 위주, 길이 제한)
    func contextText(day: Date? = nil, maxChars: Int = 30000) -> String {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        let cal = Calendar.current
        var lines: [String] = []
        var total = 0
        for e in entries.reversed() {
            if let day = day, !cal.isDate(e.date, inSameDayAs: day) { continue }
            let line = "[\(f.string(from: e.date)) \(e.kind.rawValue)] \(e.title)\n\(e.text)"
            total += line.count
            if total > maxChars { break }
            lines.append(line)
        }
        return lines.reversed().joined(separator: "\n\n")
    }

    var days: [Date] {
        let cal = Calendar.current
        let set = Set(entries.map { cal.startOfDay(for: $0.date) })
        return set.sorted(by: >)
    }

    func entries(on day: Date) -> [LogEntry] {
        let cal = Calendar.current
        return entries.filter { cal.isDate($0.date, inSameDayAs: day) }.sorted { $0.date > $1.date }
    }

    func spentKRW(on day: Date? = nil) -> Double {
        let cal = Calendar.current
        return entries.filter { $0.kind == .receipt && (day == nil || cal.isDate($0.date, inSameDayAs: day!)) }
            .compactMap { $0.amountKRW }.reduce(0, +)
    }
}

// MARK: - 영수증 읽기

enum ReceiptReader {
    struct Result {
        let title: String
        let text: String
        let krw: Double?
    }

    static func read(jpeg: Data, apiKey: String, model: String, defaultCurrency: String) async throws -> Result {
        let prompt = """
        영수증 사진이야. 아래 JSON으로만 답해:
        {"store": "가게 이름(현지 표기)", "store_ko": "가게 이름 한국어 설명", "date": "영수증 날짜 또는 빈 문자열",
         "items": [{"name": "품목(현지 표기)", "ko": "한국어 이름", "price": 숫자}],
         "total": 숫자, "currency": "통화 코드(예: JPY)",
         "note": "면세(tax-free) 가능 여부나 주의할 점을 한국어 한 문장, 없으면 빈 문자열"}
        """
        let parts: [[String: Any]] = [
            ["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
            ["text": prompt],
        ]
        let raw = try await GeminiClient.generate(apiKey: apiKey, model: model,
                                                  contents: [["role": "user", "parts": parts]], json: true)
        var t = raw
        if let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}") { t = String(t[a...b]) }
        guard let d = t.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
            throw GeminiError.message("영수증을 읽지 못했어요.")
        }
        let currency = (o["currency"] as? String).flatMap { $0.isEmpty ? nil : $0.uppercased() } ?? defaultCurrency
        if currency != "KRW" { await ExchangeRates.refresh(currency) }
        let rate: Double? = currency == "KRW" ? 1 : ExchangeRates.cachedRate(currency)
        func num(_ v: Any?) -> Double? {
            if let n = v as? NSNumber { return n.doubleValue }
            if let s = v as? String { return Double(s.replacingOccurrences(of: ",", with: "")) }
            return nil
        }
        func won(_ v: Double) -> String {
            guard let r = rate else { return "" }
            let k = (v * r / 100).rounded() * 100
            return " (약 \(Int(k).formatted())원)"
        }
        var lines: [String] = []
        let store = o["store"] as? String ?? ""
        let storeKo = o["store_ko"] as? String ?? ""
        if let date = o["date"] as? String, !date.isEmpty { lines.append("날짜: \(date)") }
        for item in (o["items"] as? [[String: Any]] ?? []) {
            let name = item["ko"] as? String ?? item["name"] as? String ?? ""
            if let p = num(item["price"]) {
                lines.append("· \(name) \(p.formatted()) \(currency)\(won(p))")
            } else {
                lines.append("· \(name)")
            }
        }
        let total = num(o["total"])
        if let tt = total { lines.append("합계: \(tt.formatted()) \(currency)\(won(tt))") }
        if let note = o["note"] as? String, !note.isEmpty { lines.append("💡 \(note)") }
        let krw: Double? = (total != nil && rate != nil) ? total! * rate! : nil
        let title = "🧾 " + (storeKo.isEmpty ? store : "\(store) · \(storeKo)")
        return Result(title: title, text: lines.joined(separator: "\n"), krw: krw)
    }
}

// MARK: - 여행 기록 화면

/// 시트로 띄울 때
struct TripLogSheet: View {
    var body: some View {
        NavigationStack { TripLogView() }
    }
}

struct TripLogView: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject private var log = TripLog.shared
    @Environment(\.dismiss) private var dismiss

    @State private var question = ""
    @State private var answer = ""
    @State private var busy = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showCamera = false
    @State private var confirmClear = false

    var body: some View {
        List {
            Section {
                HStack {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { showCamera = true } label: { Label("영수증 찍기", systemImage: "camera") }
                            .buttonStyle(.borderless)
                        Spacer()
                    }
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("앨범에서", systemImage: "photo")
                    }
                    .buttonStyle(.borderless)
                }
                .disabled(busy)
                let today = log.spentKRW(on: Date())
                let all = log.spentKRW()
                Text("오늘 지출 약 \(Int(today).formatted())원 · 전체 약 \(Int(all).formatted())원")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } header: {
                Text("영수증")
            } footer: {
                Text("영수증을 찍으면 품목·금액을 한국어와 원화로 정리하고, 면세 관련 팁이 있으면 알려줘요.")
            }

            Section {
                TextField("예: 어제 그 우동집 이름 뭐였지?", text: $question, axis: .vertical)
                    .lineLimit(1...3)
                HStack {
                    Button("기록에게 묻기") { ask(question, day: nil) }
                        .disabled(busy || question.trimmingCharacters(in: .whitespaces).isEmpty)
                    Spacer()
                    Button("오늘 요약") {
                        ask("오늘 하루를 시간 순서로 간단히 요약해 줘. 간 곳, 먹은 것, 산 것, 쓴 돈 위주로.", day: Date())
                    }
                    .disabled(busy || log.entries(on: Date()).isEmpty)
                }
                .buttonStyle(.borderless)
                if busy { HStack { ProgressView(); Text("정리하는 중...") } }
                if !answer.isEmpty {
                    Text(answer).textSelection(.enabled)
                }
            } header: {
                Text("기록에게 묻기")
            }

            ForEach(log.days, id: \.self) { day in
                Section(dayTitle(day)) {
                    ForEach(log.entries(on: day)) { e in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: e.kind.icon).foregroundColor(.accentColor)
                                Text(e.title).font(.subheadline.bold()).lineLimit(1)
                                Spacer()
                                Text(timeText(e.date)).font(.caption2).foregroundColor(.secondary)
                            }
                            Text(e.text).font(.footnote).foregroundColor(.secondary).lineLimit(6)
                        }
                        .textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle("여행 기록")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button("닫기") { dismiss() }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    ShareLink(item: log.contextText(maxChars: 500000)) {
                        Label("기록 내보내기", systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) { confirmClear = true } label: {
                        Label("기록 전부 지우기", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("여행 기록을 전부 지울까요?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("전부 지우기", role: .destructive) { log.clear() }
        }
        .onChange(of: photoItem) { item in
            Task {
                guard let item = item, let raw = try? await item.loadTransferable(type: Data.self),
                      let jpeg = ImageTools.jpegForUpload(raw, maxSide: 1600) else { return }
                readReceipt(jpeg)
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                if let jpeg = ImageTools.jpegForUpload(image: image, maxSide: 1600) { readReceipt(jpeg) }
            }
            .ignoresSafeArea()
        }
    }

    private func dayTitle(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "M월 d일 (E)"
        let spent = log.spentKRW(on: d)
        return f.string(from: d) + (spent > 0 ? " · 약 \(Int(spent).formatted())원" : "")
    }

    private func timeText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    private func readReceipt(_ jpeg: Data) {
        busy = true
        answer = ""
        let key = settings.apiKey
        let model = settings.model
        let cur = settings.travelCurrency
        Task {
            do {
                let r = try await ReceiptReader.read(jpeg: jpeg, apiKey: key, model: model, defaultCurrency: cur)
                TripLog.shared.add(kind: .receipt, title: r.title, text: r.text, amountKRW: r.krw)
                answer = r.title + "\n" + r.text
            } catch {
                answer = "오류: \(error.localizedDescription)"
            }
            busy = false
        }
    }

    private func ask(_ q: String, day: Date?) {
        let context = log.contextText(day: day)
        guard !context.isEmpty else {
            answer = "아직 기록이 없어요."
            return
        }
        busy = true
        answer = ""
        let prompt = "다음은 내 여행 기록이야 (통역, 카메라 대화, 사진 번역, 길안내, 영수증).\n\n\(context)\n\n질문: \(q)\n\n기록에 있는 내용만 근거로 한국어로 짧게 답해. 기록에 없으면 없다고 말해."
        let key = settings.apiKey
        let model = settings.model
        Task {
            do {
                answer = try await GeminiClient.generate(apiKey: key, model: model, prompt: prompt)
            } catch {
                answer = "오류: \(error.localizedDescription)"
            }
            busy = false
        }
    }
}

import SwiftUI

// MARK: - 통역 탭: 마이크 → Gemini Live Translate → 안경 스피커

struct InterpretView: View {
    @EnvironmentObject var live: LiveTranslator
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var tap: TapControl
    @ObservedObject private var router = AppRouter.shared

    @AppStorage("liveLang") private var langCode = "ko"
    @AppStorage("liveMic") private var micRaw = LiveTranslator.MicSource.phone.rawValue
    @AppStorage("liveToSpeaker") private var toSpeaker = false

    var body: some View {
        NavigationStack {
            List {
                OfflineBanner()
                Section {
                    Picker("번역할 언어", selection: $langCode) {
                        ForEach(LiveTranslator.languages, id: \.self) { l in
                            Text(l.name).tag(l.code)
                        }
                    }
                    Picker("듣는 마이크", selection: $micRaw) {
                        ForEach(LiveTranslator.MicSource.allCases) { m in
                            Text(m.rawValue).tag(m.rawValue)
                        }
                    }
                    Toggle("번역 음성을 폰 스피커로", isOn: $toSpeaker)
                } footer: {
                    Text("원문 언어는 자동으로 알아내요. 아이폰 마이크: 상대방 말이나 TV·PC 영상 소리를 들을 때 (추천). 안경 마이크: 통화 품질이라 음질이 낮고, 번역 음성이 나오는 동안은 마이크를 잠깐 꺼요(반복 번역 방지). 폰 스피커: 내 말을 상대에게 들려줄 때 켜세요.")
                }
                .disabled(live.isRunning)

                Section {
                    Button {
                        if live.isRunning {
                            live.stop()
                        } else {
                            live.start(apiKey: settings.apiKey,
                                       model: settings.liveModel,
                                       lang: langCode,
                                       mic: LiveTranslator.MicSource(rawValue: micRaw) ?? .phone,
                                       toSpeaker: toSpeaker)
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Label(live.isRunning ? "통역 멈추기" : "통역 시작",
                                  systemImage: live.isRunning ? "stop.fill" : "play.fill")
                                .font(.headline)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                    .foregroundColor(live.isRunning ? .red : .accentColor)

                    if live.isRunning {
                        Button {
                            if live.isPaused { live.resume() } else { live.pause() }
                        } label: {
                            Label(live.isPaused ? "재개" : "일시정지",
                                  systemImage: live.isPaused ? "play.circle" : "pause.circle")
                        }
                    }
                    Text(live.status)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if live.isRunning && !live.latency.isEmpty {
                        Text(live.latency)
                            .font(.caption)
                            .foregroundColor(.blue)
                    }
                    if !live.stats.isEmpty {
                        Text(live.stats)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if live.isRunning {
                        HStack {
                            Text("입력").font(.caption).foregroundColor(.secondary)
                            ProgressView(value: live.level)
                        }
                    }
                } footer: {
                    Text("영상 번역: TV·PC로 영상을 틀고 아이폰을 스피커 가까이 두세요. 화면을 끄고 주머니에 넣어도 계속 통역해요. 켜 두는 동안 계속 요금이 나갈 수 있으니 다 쓰면 멈추세요.")
                }

                Section {
                    Toggle("이어폰 탭으로 켜고 끄기", isOn: $tap.enabled)
                    if tap.enabled && !tap.lastEvent.isEmpty {
                        Text(tap.lastEvent).font(.caption).foregroundColor(.secondary)
                    }
                } footer: {
                    Text("통역이 꺼져 있을 때: 화면이 켜진 상태에서 이어폰을 탭하면 시작해요(잠긴 화면에서는 iOS가 막아요). 통역이 켜져 있을 때: 탭하면 일시정지 ↔ 재개, 잠긴 화면에서도 돼요. 재개 '띠링↑', 일시정지 '띠링↓'. 완전히 끄려면 통역 멈추기 버튼을 누르세요. 이 스위치를 켜 두면 다른 음악 앱의 재생/일시정지는 이 앱이 받아요.")
                }

                ShowToOtherSection()

                CoachSection()

                if !live.currentSource.isEmpty || !live.currentTarget.isEmpty {
                    Section("지금") {
                        if !live.currentSource.isEmpty {
                            Text(live.currentSource)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        if !live.currentTarget.isEmpty {
                            Text(live.currentTarget)
                                .font(.title3.bold())
                        }
                    }
                }

                if !live.history.isEmpty {
                    Section("기록 (최근이 위)") {
                        ForEach(live.history) { line in
                            VStack(alignment: .leading, spacing: 4) {
                                if !line.source.isEmpty {
                                    Text(line.source)
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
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
            .navigationTitle("실시간 통역")
            .onAppear { autoStartIfRequested() }
            .onChange(of: router.autoStartInterpret) { _ in autoStartIfRequested() }
        }
    }

    /// 단축어·Siri로 '통역 시작'이 오면 마지막 설정으로 바로 시작
    private func autoStartIfRequested() {
        guard router.autoStartInterpret else { return }
        router.autoStartInterpret = false
        guard !live.isRunning else { return }
        live.start(apiKey: settings.apiKey,
                   model: settings.liveModel,
                   lang: langCode,
                   mic: LiveTranslator.MicSource(rawValue: micRaw) ?? .phone,
                   toSpeaker: toSpeaker)
    }
}

// MARK: - 대화 도우미 섹션 (통역 탭 안)

struct CoachSection: View {
    @EnvironmentObject var live: LiveTranslator
    @EnvironmentObject var coach: ConversationCoach

    var body: some View {
        Section {
            Toggle("대화가 멈추면 다음 말 추천", isOn: $coach.autoSuggest)
            Toggle("추천 문장을 소리로 들려주기", isOn: $coach.speakSuggestion)
            Button {
                coach.suggest()
            } label: {
                HStack {
                    Label("지금 다음 말 추천받기", systemImage: "text.bubble")
                    if coach.busy { Spacer(); ProgressView() }
                }
            }
            .disabled(coach.busy)
            if let s = coach.last {
                VStack(alignment: .leading, spacing: 6) {
                    Text(s.sentence).font(.title3.bold())
                    if !s.pronunciation.isEmpty {
                        Text("발음: \(s.pronunciation)").foregroundColor(.accentColor)
                    }
                    if !s.meaning.isEmpty {
                        Text("뜻: \(s.meaning)").font(.footnote).foregroundColor(.secondary)
                    }
                    if !s.tip.isEmpty {
                        Text("💡 \(s.tip)").font(.footnote)
                    }
                    Button("다시 듣기") {
                        live.speakAside(s.sentence, language: s.voice.isEmpty ? "en-US" : s.voice)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!live.isRunning)
                }
                .textSelection(.enabled)
            }
            if !coach.message.isEmpty {
                Text(coach.message).font(.caption).foregroundColor(.secondary)
            }
        } header: {
            Text("대화 도우미")
        } footer: {
            Text("대화가 4초쯤 멈추면 지금까지의 대화를 보고 다음에 할 말을 상대 언어로 추천해요. 잠금 화면 알림으로 문장·한글 발음·뜻이 오고, 켜 두면 원어민 발음으로 한 번 들려줘요. 알아 두면 좋은 팁이 있으면 함께 와요.")
        }
    }
}

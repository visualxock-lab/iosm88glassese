import SwiftUI

// MARK: - 통역 탭: 마이크 → Gemini Live Translate → 안경 스피커

struct InterpretView: View {
    @EnvironmentObject var live: LiveTranslator
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var tap: TapControl

    @AppStorage("liveLang") private var langCode = "ko"
    @AppStorage("liveMic") private var micRaw = LiveTranslator.MicSource.phone.rawValue
    @AppStorage("liveToSpeaker") private var toSpeaker = false

    var body: some View {
        NavigationStack {
            List {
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
                    Text("원문 언어는 자동으로 알아내요. 아이폰 마이크: 상대방 말이나 TV·PC 영상 소리를 들을 때 (추천). 안경 마이크: 통화 품질이라 음질이 낮아요. 폰 스피커: 내 말을 상대에게 들려줄 때 켜세요.")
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

                    Text(live.status)
                        .font(.footnote)
                        .foregroundColor(.secondary)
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
                    Text("이어폰의 재생/일시정지 동작(보통 두 번 탭)으로 통역을 시작하고 멈춰요. 시작하면 '띠링↑', 멈추면 '띠링↓' 소리가 나요. 켜 두면 대기 중에도 무음을 재생해서, 그동안 다른 음악 앱의 재생/일시정지는 이 앱이 받아요.")
                }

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
        }
    }
}

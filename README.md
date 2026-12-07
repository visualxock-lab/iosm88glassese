# M88 Brain (iOS) v0.2

M88 스마트 안경에 Gemini를 연결하기 위한 아이폰 앱의 기본판입니다.

- **통역 탭 (v0.2)**: 아이폰 마이크(또는 안경 마이크)로 들은 말을 Gemini Live Translate로 실시간 번역해서 안경 스피커로 들려줍니다. TV·PC 영상 소리 번역에도 쓸 수 있습니다.
- **안경 탭**: 주변 BLE 기기를 검색하고, 안경이 어느 계열(HJT 57FF / SC / Dh / DF)인지 판별합니다. 안경에 값을 쓰지 않는 읽기 전용입니다.
- **Gemini 탭**: 질문이나 사진(사진 앱에서 선택)을 Gemini에 보내고, 답을 음성으로 읽어 줍니다. 안경이 블루투스로 연결돼 있으면 안경 스피커로 나옵니다.
- **설정 탭**: API 키(키체인에 저장), 모델, 사진 번역 지시문, 읽기 속도를 바꿉니다.

안경 촬영과 음성 버튼 기능은 계열을 확인한 뒤 추가합니다.

## 1. GitHub에서 앱 파일(IPA) 만들기

1. GitHub에서 새 저장소를 만듭니다 (예: `m88-brain`, Private 권장).
2. 저장소 첫 화면의 **uploading an existing file**을 누르고, 이 폴더 안의 내용 전체(`project.yml`, `M88Brain` 폴더, `.github` 폴더, `README.md`)를 끌어다 놓은 뒤 **Commit changes**를 누릅니다.
3. **Actions** 탭으로 가면 `Build IPA`가 자동으로 실행됩니다 (5~10분). 안 보이면 `Build IPA` → **Run workflow**를 누르세요.
4. 초록색 체크가 뜨면 실행 기록을 열고, 아래쪽 **Artifacts**의 `M88Brain-ipa`를 내려받아 압축을 풀면 `M88Brain.ipa`가 나옵니다.
5. 빨간색 X가 뜨면 실행 기록의 `Build (unsigned)` 단계에 나온 `error:` 줄을 복사해서 Claude에게 보내 주세요.

## 2. 아이폰에 설치하기 (Windows + Sideloadly)

1. Apple 웹사이트에서 **iTunes(마이크로소프트 스토어 버전이 아닌 것)** 를 설치하고, Sideloadly를 설치합니다.
2. 아이폰을 USB로 연결하고 아이폰에서 "이 컴퓨터를 신뢰"를 누릅니다.
3. Sideloadly에 `M88Brain.ipa`를 끌어다 놓고, Apple ID를 입력한 뒤 **Start**를 누릅니다.
4. 아이폰: **설정 → 일반 → VPN 및 기기 관리**에서 내 Apple ID를 눌러 **신뢰**합니다.
5. 앱이 열리지 않으면 **설정 → 개인정보 보호 및 보안 → 개발자 모드**를 켜고 재시동합니다.
6. 무료 Apple ID로 설치한 앱은 7일마다 다시 서명해야 합니다. Sideloadly에서 같은 IPA를 다시 설치하면 데이터는 유지됩니다.

## 업데이트 올리는 법

GitHub 저장소에서 **Add file → Upload files**를 누르고, 새 버전 폴더의 `M88Brain` 폴더, `project.yml`, `README.md`를 끌어다 놓은 뒤 **Commit changes**를 누릅니다. 같은 이름의 파일은 새 내용으로 바뀌고, 빌드가 자동으로 다시 돌아갑니다. `.github` 폴더는 바뀌지 않았으면 올리지 않아도 됩니다.

## 3. 처음 시험하기

1. **설정** 탭에서 Gemini API 키를 저장합니다.
2. **Gemini** 탭에서 "음성 출력 시험"을 누르고, 메뉴판 사진으로 "사진 번역"을 해 봅니다.
3. 안경이 오면 Genimiro 앱을 완전히 종료하고 **안경** 탭에서 검색합니다. 안경을 눌러 나온 결과를 "결과 전체 복사"로 Claude에게 보내 주세요.

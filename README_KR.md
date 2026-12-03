# Dumoni iPad 앱

Windows PC의 Dumoni 서버가 송출하는 **WebRTC(H.264) 확장 화면을 iPad에서 수신**하는 네이티브 앱입니다.
기존 웹페이지(`/screen`)와 **완전히 같은 방식**으로 PC에 붙습니다.

- 시그널링: `POST http://<PC주소>/webrtc/offer` 에 JSON `{ "type": "offer", "sdp": "..." }` 전송 → answer JSON 수신 (non-trickle)
- ICE: STUN 없이 같은 LAN의 호스트 후보만 사용 (PC 서버와 동일)
- 영상: recvonly 비디오 1개, H.264

> ## ⚠️ Expo Go에서는 실행할 수 없습니다
>
> 이 앱은 `react-native-webrtc`를 사용하는데, 이 라이브러리는 네이티브 모듈이라
> **Expo Go에 포함돼 있지 않습니다.** Expo Go로 열면 WebRTC 관련 코드에서 바로 오류가 납니다.
> 반드시 아래 두 경로 중 하나로 **네이티브 빌드**를 만들어 설치해야 합니다.
> (이 주의는 `app.json`에도 적혀 있습니다. `eas.json`은 EAS 스키마가 주석 필드를
> 허용하지 않아 파일 안에 직접 적을 수 없어서 여기에 명시합니다.)

## 빌드/설치 경로 2가지

맥이 없어도 됩니다. 두 경로 모두 클라우드 맥에서 빌드합니다.

### 경로 A — AltStore (무료) ← GitHub Actions unsigned .ipa

GitHub Actions의 macOS 러너가 **서명 없는 .ipa**를 만들고, 설치할 때 AltStore가
본인의 무료 Apple ID로 서명해서 iPad에 넣는 방식입니다.

- 비용: 무료
- 단점: 무료 서명은 **7일마다 만료**됩니다. 같은 네트워크에 AltServer(Windows PC)가
  켜져 있으면 AltStore가 백그라운드에서 자동 갱신하지만, PC가 오래 꺼져 있으면
  만료돼서 앱이 안 열릴 수 있습니다. 무료 계정은 앱 ID 개수 등에도 제한이 있습니다.

**진행 순서**

1. 이 프로젝트를 본인 GitHub 저장소에 올립니다 (push).
2. GitHub 저장소 → **Actions** 탭 → **Build unsigned IPA** → **Run workflow**.
   빌드가 끝나면 Artifacts에서 `Dumoni-unsigned-ipa`(Dumoni-unsigned.ipa)를 내려받습니다.
3. 아래 "사용자가 직접 해야 할 단계 (경로 A)"를 마친 뒤, AltStore에서 .ipa를 골라 설치합니다.

**사용자가 직접 해야 할 단계 (경로 A)** — 계정 로그인이 필요해서 대신 해줄 수 없는 부분입니다.

1. Windows PC에 **AltServer** 설치 (altstore.io에서 다운로드).
   - Wi-Fi 동기화를 쓰려면 Apple 공식 사이트에서 받은 **iTunes와 iCloud**가 필요합니다
     (Microsoft Store 버전은 Wi-Fi 동기화가 안 되는 경우가 있습니다).
2. AltServer 실행 → 트레이 아이콘에서 본인 **Apple ID로 로그인**.
3. iPad를 USB로 PC에 연결하고 AltServer 메뉴에서 **Install AltStore** → 본인 iPad 선택.
4. iPad에서 설정 → 일반 → VPN 및 기기 관리에서 본인 Apple ID 프로파일 **신뢰**.
   (iOS 16 이상은 설정 → 개인정보 보호 및 보안 → **개발자 모드**도 켜야 합니다.)
5. iPad의 AltStore 앱 → **+** 버튼 → 내려받은 `Dumoni-unsigned.ipa` 선택해 설치.
6. 이후에는 PC에서 AltServer가 켜져 있고 iPad와 같은 네트워크에 있으면 7일 만료 전에
   자동 갱신됩니다. 가끔 AltStore 앱에서 남은 기간을 확인하세요.

### 경로 B — TestFlight (Apple 개발자 계정 필요)

- 비용: **Apple Developer Program 연 99달러** (본인 명의로 직접 가입·결제)
- 장점: 7일 만료가 없고(베타 빌드는 90일), 설치·갱신이 가장 깔끔합니다.

**진행 순서**

```bash
# 프로젝트 폴더에서 (EAS CLI는 npx로 실행 가능)
npx eas-cli@latest login
npx eas-cli@latest build --profile production --platform ios
npx eas-cli@latest submit --platform ios
```

빌드·제출이 끝나면 App Store Connect의 TestFlight에 빌드가 올라가고,
iPad의 TestFlight 앱에서 설치합니다.

**사용자가 직접 해야 할 단계 (경로 B)** — 마찬가지로 계정/결제가 필요해 대신 할 수 없습니다.

1. developer.apple.com에서 **Apple Developer Program 가입** (본인 Apple ID, 연 99달러 결제).
2. Expo 계정 가입 후 위의 `eas login`을 본인 계정으로 로그인.
   빌드 과정에서 Apple 계정 로그인(인증서·프로파일 자동 생성 허용)이 필요합니다.
3. App Store Connect에서 앱이 생성된 것을 확인하고, TestFlight에서 본인을 테스터로 추가.
4. iPad에 **TestFlight** 앱 설치 후 초대 수락/코드 입력해 Dumoni 설치.

### 개발용 빌드 (dev-client)

개발 중에는 `development` 프로파일로 개발 빌드를 한 번 설치해 두면, 이후 JS 코드 수정은
`npx expo start --dev-client` 로 띄운 서버에 붙어 바로 반영됩니다(네이티브 변경 시 재빌드 필요).

```bash
npx eas-cli@latest build --profile development --platform ios
```

## 앱 사용법

1. PC에서 **Dumoni 앱(v7 이상, WebRTC 송출 버전)이 실행 중**이어야 합니다.
2. iPad와 PC가 **같은 Wi-Fi/네트워크**에 있어야 합니다.
3. 앱을 열고 PC 주소를 입력합니다. 기본값은 `DESKTOP-ONUDBU4.local:8765`이고,
   입력한 주소는 저장돼서 다음 실행 때 그대로 뜹니다.
   - IP로 입력해도 됩니다. 예: `192.168.2.58:8765`
   - 포트를 생략하면 자동으로 `:8765`가 붙습니다.
4. **연결**을 누르면 전체화면으로 PC 화면이 표시됩니다. 오른쪽 아래 "연결 끊기"로 돌아갑니다.
5. 처음 연결할 때 iOS가 **로컬 네트워크 접근 허용** 팝업을 띄웁니다. 반드시 **허용**을 눌러
   주세요. 실수로 거부했다면 iPad 설정 → Dumoni → 로컬 네트워크를 켜면 됩니다.

## 프로젝트 구조

```
dumoni-ipad-app/
├─ App.tsx                        # 앱 전체 (주소 입력 → WebRTC 연결 → RTCView 전체화면)
├─ index.ts                       # 진입점 (registerRootComponent)
├─ app.json                       # Expo 설정 (가로 고정, iPad 전용, 로컬 네트워크 권한 문구 등)
├─ eas.json                       # EAS Build 프로파일 (development/preview/production)
├─ .github/workflows/
│  └─ build-unsigned-ipa.yml      # 서명 없는 .ipa 빌드 (macOS 러너, CODE_SIGNING_ALLOWED=NO)
├─ assets/                        # 아이콘 등 기본 에셋
└─ package.json
```

주요 의존성: `react-native-webrtc` + `@config-plugins/react-native-webrtc`(네이티브 설정 플러그인),
`expo-dev-client`, `@react-native-async-storage/async-storage`(PC 주소 저장), `expo-keep-awake`(수신 중 화면 꺼짐 방지).

## 검증 상태 / 한계

- 이 저장소가 만들어진 환경(Linux)에서는 **의존성 설치, TypeScript 타입 체크, JS 번들 생성까지만**
  검증했습니다.
- **iOS 실빌드(prebuild → CocoaPods → xcodebuild)는 macOS가 필요**해서 여기서 직접 돌려보지
  못했습니다. 실제 빌드는 GitHub Actions(macOS 러너) 또는 EAS Build에서 처음 확인하게 됩니다.
  첫 빌드에서 네이티브 쪽 오류가 나오면 그 로그를 기준으로 수정이 필요할 수 있습니다.
- PC 주소의 `.local` 이름 해석이 안 되는 네트워크에서는 IP 주소로 입력하면 됩니다.

# DumoniNative fix18 — 키프레임 워치독 외 (앱 전용)

PC v7.39와 함께 쓰는 것을 권장합니다 (PC 키프레임 간격 30프레임 기준).
PC 변경은 없습니다. 아이패드 앱 소스 3개 파일만 바뀝니다.

## 바뀐 것

### 1. 키프레임 워치독 (StreamClient.swift, ContentView.swift)
- 지금까지 앱은 PC가 보내는 키프레임 플래그를 버리고, 디코더가
  탈동기돼도 키프레임을 요청하지 않았습니다 (연결 시·주기·워치독
  요청이 아예 없었음). 이제 `StreamClient`가 마지막 영상 AU와
  마지막 키프레임 시각, 키프레임 이후 AU 개수를 기록합니다
  (`lastVideoAt` / `lastKeyframeAt` / `framesSinceKeyframe`,
  `videoTimestamps()`로 읽음. `onVideo` 콜백 서명은 그대로).
- `SessionController`가 스트리밍 중에만 0.5초 간격 워치독을
  돌립니다. 최근 2초 안에 영상 AU가 왔는데(PC가 보내고 있음)
  키프레임이 60프레임 넘게 안 오면 `requestKeyframe()`을
  부릅니다. 화면이 정적이면 PC가 AU를 안 보내므로 요청하지
  않습니다 (쓸데없는 인코더 재시작 방지). 기존 1초 쓰로틀 유지.
- 연결 직후(`onState .connected`)와 `sendWake()` 직후에도
  키프레임을 한 번씩 요청합니다.

### 2. 레이어 busy 시 드롭 정책 (VideoFeeder.swift)
- 레이어가 받을 준비가 안 됐을 때 지금까지는 드롭할 때마다
  바로 키프레임을 요청했고, PC 인코더 재시작(0.5~2초 무프레임)
  과 드롭이 연쇄했습니다. 이제 조용히 버리고, 3회 연속 드롭
  또는 1초 지속일 때만 한 번 요청합니다.
- 헤더 주석의 "다음 IDR에서 최대 1초 안에 복구"는 v7.39 현실
  (30프레임 GOP, 저fps에서는 몇 초)에 맞게 고쳤습니다.

### 3. 수신·디코딩 분리 (StreamClient.swift)
- `receiveMore()`에서 다음 TCP 수신을 먼저 걸고 파싱을
  나중에 합니다. 파싱·디코딩이 느려도 TCP 읽기가 막히지
  않습니다 (완료 핸들러가 직렬 큐에서 돌아 순서 유지).

### 4. 화면보호기 깨우기 재동기화 (ContentView.swift)
- `sendWake()`가 키프레임도 함께 요청합니다.
- 영상 AU가 도착하면 `screensaverActive = false`로 내립니다.
  PC의 화면보호기 끄기 신호가 유실돼도 검은 오버레이가
  남지 않습니다.

## 건드리지 않은 것

- 영상 레이어 설정 (DisplayImmediately, PTS 처리 그대로),
  커서 경로 (type-2 메시지 → 오버레이, 영상과 독립),
  클립보드 동기화, PiP, 파일 주고받기.

## 적용 방법

1. 이 zip 안의 3개 파일을 저장소의 같은 경로에 덮어씁니다
   (`native/DumoniNative/DumoniNative/`).
2. 커밋하고 푸시하면 GitHub Actions "Build native IPA"가
   빌드해 Releases에 `.ipa`를 올립니다.
3. AltStore에서 업데이트해 테스트합니다. PC는 v7.39를
   쓰고 있어야 키프레임 간격 개선이 함께 적용됩니다.

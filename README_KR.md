# DumoniNative fix19 — 커서 오버레이 제거

## 무엇을 바꾸나

확장 화면에서 커서가 두 개로 보이던 문제를 없앤다. PC가 영상 안에
실제 Windows 마우스 커서를 합성해서 보내는데, 아이패드 앱이 type 2
커서 메시지로 그 위에 자체 커서 오버레이를 한 번 더 그려서, 늦게 뜨는
영상 속 커서와 즉시 움직이는 오버레이 커서가 따로 보였다. 이제 영상
속 실제 커서만 보인다.

## 파일별 변경

**VideoLayerView.swift**
- 커서 오버레이 렌더링을 통째로 제거했다. `cursorView`,
  `updateCursor()`, `layoutCursor()`, `cursorVisible` 가드,
  `CursorView` 화살표 그리기 클래스 전부 삭제. `layoutSubviews()`는
  이제 `displayLayer.frame = bounds`만 한다. 영상 레이어와
  DisplayImmediately/PTS 처리는 손대지 않았다.
- `videoSize` 프로퍼티는 남겨뒀다. 렌더링에는 더 이상 쓰지 않지만,
  `onInfo` 배선이 그대로 `hostView.videoSize`를 갱신하므로
  컴파일을 위해 유지한다.

**ContentView.swift**
- `client.onCursor` 배선을 제거했다(설명 주석으로 대체). 영상,
  info, 화면보호기, 키프레임 워치독(fix18), PiP, 클립보드 동기화,
  파일 주고받기는 손대지 않았다.

**StreamClient.swift — 변경 없음**
- type 2 커서 메시지 파싱은 그대로 둔다. 파서는 길이 기준이라
  type 2 페이로드를 소비하고 `onCursor`를 호출하는데, 전달처가
  없어서 no-op이 된다. type 1 영상·type 3 제어 경로, `receiveMore`,
  `appendAndParse`, 키프레임 로직은 전혀 건드리지 않았다.

## 적용 방법

1. 이 zip 안의 두 파일을 저장소 같은 경로에 덮어쓴다.
   - `native/DumoniNative/DumoniNative/VideoLayerView.swift`
   - `native/DumoniNative/DumoniNative/ContentView.swift`
2. 커밋하고 푸시하면 GitHub Actions "Build native IPA"가 Releases에
   `.ipa`를 올린다.
3. AltStore에서 받아 설치한다. PC 쪽 변경은 없다(v7.42 그대로).

## 확인 방법

- 확장 화면에 접속해 마우스를 움직이면 커서가 하나만 보인다.
  (영상 속 커서라 0.1~0.2초 정도 늦게 뜨는 것은 v7.41 하트비트
  구조상 정상이다. 더 빠르게 하려면 15:13 인코더 교체(v7.43)
  이후를 봐야 한다.)
- 대시보드·PiP·화면보호기·파일 주고받기는 그대로 동작한다.

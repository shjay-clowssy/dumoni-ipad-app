import AVFoundation
import SwiftUI
import UIKit

/// 세션 컨트롤러 (대시보드형).
///
/// 대시보드가 홈이다. 연결하면 클립보드 동기화가 시작되고,
/// "확장 화면 시작"으로 영상이 전체화면으로 뜬다.
/// 상태창(PiP)은 대시보드의 상태창 카드 안에 있는 실제 호스트 뷰의
/// 레이어에서 시작한다 — PiP가 뜨면 그 내용이 작은 창으로 옮겨 간다.
/// 상태창을 닫으면 (참조 앱과 같은 규칙으로) 연결이 끊긴다.
final class SessionController: ObservableObject {
    @Published var connected = false
    @Published var isStreaming = false
    @Published var isConnectingVideo = false
    /// 헤더 아래 상태 문구.
    @Published var headerStatus = "노트북과 연결되어 있지 않습니다"
    @Published var errorText: String?
    /// PiP 창이 실제로 떴는가.
    @Published var pipStarted = false
    /// PiP 시작 중 진단 문자열 (상태창 카드에 표시).
    @Published var pipDiagnostics = ""
    /// PiP 컨트롤러가 살아 있는가 (미리보기 오버레이 표시 기준).
    @Published var pipSessionExists = false
    /// fix15: PC가 보낸 화면보호기 신호 상태.
    @Published var screensaverActive = false

    // 공유 설정 (UserDefaults에 저장).
    @Published var mouseKeyboardEnabled: Bool
    @Published var clipboardEnabled: Bool
    @Published var syncPcToIpad: Bool
    @Published var syncIpadToPc: Bool

    let hostView = VideoHostView()
    private let feeder = VideoFeeder()

    private var stream: StreamClient?
    private var sync: ClipboardSync?
    private var pip: PipStatusController?
    private weak var pipHostView: PipHostView?
    private var host = ""
    private var syncOnline = false
    private var lastStatusText = ""
    private var pipRestoreHandled = false
    private var pendingPiP = false
    private var tearingDown = false
    private var pipDiagTimer: Timer?
    /// fix18: 키프레임 워치독 타이머 (스트리밍 중에만 돈다).
    private var keyframeWatchdogTimer: Timer?

    init() {
        let defaults = UserDefaults.standard
        mouseKeyboardEnabled = defaults.object(forKey: "dumoni.mouseKeyboard") as? Bool ?? true
        clipboardEnabled = defaults.object(forKey: "dumoni.clipboard") as? Bool ?? true
        syncPcToIpad = defaults.object(forKey: "dumoni.syncPcToIpad") as? Bool ?? true
        syncIpadToPc = defaults.object(forKey: "dumoni.syncIpadToPc") as? Bool ?? true
    }

    // MARK: - 연결/해제

    func connect(addressInput: String) {
        let normalized = Self.normalizeHost(addressInput)
        guard !normalized.isEmpty else {
            errorText = "주소를 입력해 주세요. 예: 192.168.2.58"
            return
        }
        // fix12: 새 연결은 이전 해제의 잔여 상태를 안고 시작하지
        // 않는다 (tearingDown은 PiP가 실제로 떠 있을 때만
        // onStopped가 해제하는데, 안 떠 있던 해제가 한 번이라도
        // 있으면 영원히 걸려 무장이 막히는 문제가 있었다).
        tearingDown = false
        errorText = nil
        host = normalized
        sync?.stop()
        let sync = ClipboardSync(host: host) { [weak self] online in
            self?.syncOnline = online
            self?.refreshStatusText()
        }
        // fix16: 대시보드에서는 웹 채널이 화면보호기 상태를 맡는다.
        // 확장 화면 송출 중에는 스트림 채널(즉시 신호)이 맡으므로
        // 그때는 웹 쪽 값을 무시한다.
        sync.onScreensaver = { [weak self] on in
            guard let self, !self.isStreaming else { return }
            self.screensaverActive = on
        }
        sync.allowsPcToIpad = syncPcToIpad
        sync.allowsIpadToPc = syncIpadToPc
        self.sync = sync
        connected = true
        if clipboardEnabled { sync.start() }
        // fix17: 앱을 연 것 자체가 아이패드 사용 시작이다. PC의
        // 화면보호기 타이머 기준점을 지금으로 찍어 둔다 (앱을
        // 열자마자 화면보호기가 덮는 것 방지).
        sendWake()
        refreshStatusText()
        updatePiPArming()
    }

    func disconnect() {
        tearingDown = true
        screensaverActive = false
        pipRestoreHandled = false
        pendingPiP = false
        pipStarted = false
        stopVideoInternal()
        sync?.stop()
        sync = nil
        // fix12: 상태창 컨트롤러는 상시 유지한다. 자동 시작만
        // 해제하고, 떠 있는 PiP가 있으면 멈춘다 (그 멈춤의
        // onStopped는 tearingDown을 보고 세션 종료로 이어지지
        // 않는다).
        pip?.setAutoStartEnabled(false)
        let pipWasActive = pip?.isActive ?? false
        pip?.stop()
        if !pipWasActive {
            // 떠 있던 PiP가 없으면 onStopped 콜백이 오지 않으니
            // 여기서 바로 해제한다 (콜백만 기다리면 tearingDown이
            // 영원히 걸려 다음 연결의 무장이 막힌다).
            tearingDown = false
        }
        connected = false
        syncOnline = false
        lastStatusText = ""
        refreshStatusText()
    }

    // MARK: - 확장 화면

    func startExtendedScreen() {
        guard connected else { return }
        errorText = nil
        isConnectingVideo = true
        feeder.reset()
        let client = StreamClient()
        stream = client
        client.onVideo = { [weak self] au, _ in
            guard let self else { return }
            // fix18: 영상 AU가 도착했다는 건 전송이 재개됐다는
            // 뜻이다. 화면보호기 끄기 신호가 유실돼도 검은
            // 오버레이가 남지 않게 여기서 내린다.
            if self.screensaverActive {
                DispatchQueue.main.async { self.screensaverActive = false }
            }
            self.feeder.feed(accessUnit: au, into: self.hostView.displayLayer)
        }
        client.onCursor = { [weak self] cursor in
            self?.hostView.updateCursor(
                x: cursor.x, y: cursor.y,
                visible: cursor.v == 1,
                width: cursor.w, height: cursor.h
            )
        }
        client.onInfo = { [weak self] width, height in
            if width > 0, height > 0 {
                self?.hostView.videoSize = CGSize(width: width, height: height)
            }
        }
        client.onScreensaver = { [weak self] on in
            self?.screensaverActive = on
        }
        client.onState = { [weak self] state in
            DispatchQueue.main.async {
                guard let self else { return }
                switch state {
                case .connected:
                    self.isConnectingVideo = false
                    self.isStreaming = true
                    // fix18: 연결 직후 키프레임을 한 번 요청해
                    // 디코더를 IDR부터 시작하게 한다. 워치독도
                    // 여기서부터 돈다.
                    self.stream?.requestKeyframe()
                    self.startKeyframeWatchdog()
                case .failed(let message):
                    self.isConnectingVideo = false
                    self.isStreaming = false
                    self.stopKeyframeWatchdog()
                    if !self.pipStarted {
                        self.errorText = "PC 연결 실패: \(message)"
                    }
                case .closed:
                    if self.isStreaming || self.isConnectingVideo {
                        self.isConnectingVideo = false
                        self.isStreaming = false
                        self.stopKeyframeWatchdog()
                        if !self.pipStarted {
                            self.errorText = "PC와의 연결이 끊겼습니다."
                        }
                    }
                case .connecting:
                    break
                }
                self.updatePiPArming()
                self.refreshStatusText()
            }
        }
        feeder.onNeedKeyframe = { [weak client] in
            client?.requestKeyframe()
        }
        client.connect(host: host)
        refreshStatusText()
    }

    /// fix15/fix16: 화면보호기에서 화면을 눌렀을 때. 로컬에서
    /// 먼저 내리고, PC에도 깨우기를 보내 타이머를 리셋시킨다.
    /// 어느 채널이 살아 있는지는 모른 채 둘 다 보낸다.
    func sendWake() {
        screensaverActive = false
        stream?.sendWake()
        // fix18: 깨운 뒤에는 영상이 바로 보이게 키프레임도
        // 한 번 요청한다 (1초 쓰로틀은 requestKeyframe 안).
        stream?.requestKeyframe()
        sync?.sendWake()
    }

    func stopExtendedScreen() {
        stopVideoInternal()
        updatePiPArming()
        refreshStatusText()
    }

    private func stopVideoInternal() {
        stopKeyframeWatchdog()
        stream?.disconnect()
        stream = nil
        isStreaming = false
        isConnectingVideo = false
    }

    // MARK: - 키프레임 워치독 (fix18)

    /// 스트리밍 중에만 0.5초 간격으로 돈다. PC가 영상을
    /// 보내고 있는데(최근 2초 내 AU 도착) 키프레임이
    /// 60프레임 넘게 안 오면 키프레임을 요청한다. 화면이
    /// 정적이면 PC가 AU를 안 보내므로 요청하지 않는다
    /// (쓸데없는 인코더 재시작 방지).
    private func startKeyframeWatchdog() {
        stopKeyframeWatchdog()
        keyframeWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.keyframeWatchdogFired()
        }
    }

    private func stopKeyframeWatchdog() {
        keyframeWatchdogTimer?.invalidate()
        keyframeWatchdogTimer = nil
    }

    private func keyframeWatchdogFired() {
        guard isStreaming, let stream else { return }
        let snap = stream.videoTimestamps()
        // PC가 보내고 있지 않으면(정적 화면) 요청하지 않는다.
        guard Date().timeIntervalSince(snap.video) <= 2.0 else { return }
        guard snap.framesSinceKeyframe > 60 else { return }
        stream.requestKeyframe()
    }

    // MARK: - PiP 상태창

    func registerPipHost(_ view: PipHostView) {
        pipHostView = view
        // fix12: 상태창 컨트롤러는 한 번만 만들어 상시 유지하고,
        // 카드는 컨트롤러의 전용 레이어를 빌려 보여주기만 한다.
        // 확장 화면을 다녀와 카드가 새로 생겨도 같은 레이어를
        // 다시 거는 것이라 PiP 대상이 바뀌지 않는다.
        ensurePipController()
        if let pip { view.host(pip.layer) }
        updatePiPArming()
    }

    /// 대시보드가 화면에 나타날 때 호출된다 (확장 화면에서 돌아온
    /// 경우 PiP 자동 시작 무장을 현재 상태와 다시 맞춘다).
    func dashboardDidAppear() {
        updatePiPArming()
    }

    /// fix10: 앱이 비활성화되는 순간(홈으로 나가거나 다른 앱으로
    /// 전환)에 호출된다. 시스템 자동 시작이 걸리지 않은 경우를
    /// 대비한 2차 트리거로, 무장 상태(연결됨 + 확장 화면 아님)면
    /// PiP 시작을 직접 건다. 호출 여부와 탈락 사유를 진단 줄에
    /// 남긴다 (자동=N(사유)).
    private var resignCount = 0
    private var resignNote = "-"
    func appWillResignActive() {
        resignCount += 1
        guard connected else { resignNote = "연결안됨"; return }
        guard !tearingDown else { resignNote = "종료중"; return }
        guard !isStreaming, !isConnectingVideo else { resignNote = "전송중"; return }
        guard let pip else { resignNote = "창없음"; return }
        resignNote = "시작시도"
        pip.startIfNeeded(status: lastStatusText)
    }

    /// PiP 자동 시작 무장을 세션 상태와 맞춘다.
    /// 규칙: 연결됨 + 확장 화면이 아닐 때 → 무장 (앱을 나가면
    /// 상태창이 유튜브처럼 자동으로 뜬다). 확장 화면 전체화면
    /// 중에는 무장을 푼다. fix12: 컨트롤러는 상시 존재하므로
    /// 무장은 오디오 활성화와 자동 시작 스위치만으로 이뤄진다.
    func updatePiPArming() {
        guard !tearingDown else { return }
        guard connected else {
            pip?.setAutoStartEnabled(false)
            return
        }
        if isStreaming || isConnectingVideo {
            pip?.setAutoStartEnabled(false)
            return
        }
        ensurePipController()
        pip?.armAutoStart(status: lastStatusText)
    }

    /// fix11: 수동 시작. 자동 트리거(시스템 자동 시작, 비활성화
    /// 직접 시작)와 별개로 시작 경로 자체를 시험하는 버튼용.
    func enterPiP() {
        guard connected, !tearingDown, !isStreaming, !isConnectingVideo else { return }
        ensurePipController()
        pip?.start(status: lastStatusText)
    }

    /// fix12: 상태창 컨트롤러를 한 번만 만들어 앱이 살아 있는
    /// 내내 유지한다 (지정된 상태창 구조). 전용 레이어에 상시
    /// 프레임을 공급하므로, 시작 요청이 언제 걸려도 대상은
    /// 이미 자리를 잡고 재생 중인 상태다. PiP가 멈추거나
    /// 연결이 끊겨도 컨트롤러는 버리지 않는다.
    private func ensurePipController() {
        if pip != nil { return }
        let pip = PipStatusController()
        self.pip = pip
        pipSessionExists = true
        pipStarted = false
        pip.onStarted = { [weak self] in
            self?.pipStarted = true
        }
        pip.onRestore = { [weak self] in
            guard let self else { return }
            self.pipRestoreHandled = true
            self.startExtendedScreen()
        }
        pip.onStopped = { [weak self] in
            guard let self else { return }
            // fix12: 컨트롤러는 상시 유지한다. 멈춤은 세션
            // 상태에만 반영한다.
            self.pipStarted = false
            if self.tearingDown {
                self.tearingDown = false
                return
            }
            if self.pipRestoreHandled {
                self.pipRestoreHandled = false
                return
            }
            // 사용자가 PiP 창을 닫은 경우: 세션 종료 (참조 앱과 같은 규칙).
            self.disconnect()
        }
        pip.onError = { [weak self] message in
            guard let self else { return }
            // fix12: 오류가 나도 컨트롤러는 유지한다 (다음
            // 시도에서 그대로 다시 쓴다).
            self.errorText = "상태창 시작 실패: \(message)"
        }
        if let host = pipHostView { host.host(pip.layer) }
        pip.startFrameFeeding()
        startPipDiagnostics()
        refreshStatusText(force: true)
    }

    private func startPipDiagnostics() {
        if pipDiagTimer != nil { return }
        pipDiagTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pipDiagnostics = (self.pip?.diagnosticsText ?? "") + " 자동=\(self.resignCount)(\(self.resignNote))"
        }
    }

    // MARK: - 공유 설정

    func setMouseKeyboardEnabled(_ on: Bool) {
        mouseKeyboardEnabled = on
        UserDefaults.standard.set(on, forKey: "dumoni.mouseKeyboard")
    }

    func setClipboardEnabled(_ on: Bool) {
        clipboardEnabled = on
        UserDefaults.standard.set(on, forKey: "dumoni.clipboard")
        guard connected, let sync else { return }
        if on {
            sync.start()
        } else {
            sync.stop()
            syncOnline = false
        }
        refreshStatusText(force: true)
    }

    func setSyncPcToIpad(_ on: Bool) {
        syncPcToIpad = on
        UserDefaults.standard.set(on, forKey: "dumoni.syncPcToIpad")
        sync?.allowsPcToIpad = on
    }

    func setSyncIpadToPc(_ on: Bool) {
        syncIpadToPc = on
        UserDefaults.standard.set(on, forKey: "dumoni.syncIpadToPc")
        sync?.allowsIpadToPc = on
    }

    // MARK: - 상태 문구

    private func refreshStatusText(force: Bool = false) {
        if !connected {
            headerStatus = "노트북과 연결되어 있지 않습니다"
        } else if isStreaming {
            headerStatus = "확장 화면 전송 중 · \(host)"
        } else if !clipboardEnabled {
            headerStatus = "노트북이 확장 화면을 멈췄습니다"
        } else if syncOnline {
            headerStatus = "노트북이 확장 화면을 멈췄습니다"
        } else {
            headerStatus = "노트북 응답을 기다리는 중… · \(host)"
        }

        let text: String
        if !connected {
            text = ""
        } else if !clipboardEnabled {
            text = "연결됨 · \(host)\n클립보드 공유 꺼짐"
        } else if syncOnline {
            text = "연결됨 · \(host)\n클립보드 동기화 중"
        } else {
            text = "PC 연결 끊김 · \(host)\n다시 연결을 기다리는 중…"
        }
        if force || text != lastStatusText {
            lastStatusText = text
            pip?.updateStatus(text)
        }
    }

    // MARK: - 주소 정규화

    /// "http://192.168.2.58:8765/screen" 같은 입력에서도 호스트만 뽑는다.
    static func normalizeHost(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http://") { text = String(text.dropFirst("http://".count)) }
        if text.hasPrefix("https://") { text = String(text.dropFirst("https://".count)) }
        if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }
        if let colon = text.firstIndex(of: ":") {
            text = String(text[..<colon])
        }
        return text
    }
}

// MARK: - 색상

// fix14: 다른 파일(FilesView)도 쓰는 공용 팔레트라 private을 뗀다.
extension Color {
    static let dumoniBG = Color(red: 0.035, green: 0.045, blue: 0.07)
    static let dumoniCard = Color(red: 0.09, green: 0.105, blue: 0.14)
    static let dumoniBlue = Color(red: 0.30, green: 0.50, blue: 1.0)
    static let dumoniGray = Color(red: 0.55, green: 0.60, blue: 0.68)
}

// MARK: - 화면

struct ContentView: View {
    @StateObject private var session = SessionController()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("dumoni.address") private var address = ""
    @State private var addressInput = ""
    @State private var showHelp = false
    @State private var showStatusHelp = false
    @State private var showSensitivityInfo = false
    @State private var showClipboardSheet = false
    @State private var showFilesSheet = false
    @State private var clipboardText = ""

    var body: some View {
        ZStack {
            Color.dumoniBG.ignoresSafeArea()
            if session.isStreaming || session.isConnectingVideo {
                viewerView
            } else {
                dashboardView
                    // fix17: 대시보드를 만지는 것도 아이패드 사용이다.
                    // 버튼 동작은 그대로 두고, 누를 때마다 PC의
                    // 화면보호기 타이머를 리셋한다.
                    .simultaneousGesture(TapGesture().onEnded { session.sendWake() })
            }
            if session.screensaverActive {
                ScreensaverView { session.sendWake() }
                    .transition(.opacity)
            }
        }
        .onAppear {
            if addressInput.isEmpty { addressInput = address }
        }
        .onChange(of: scenePhase) { _, newPhase in
            // fix10: 앱이 비활성화되는 순간이 자동 PiP의 2차 트리거.
            if newPhase == .inactive {
                session.appWillResignActive()
            }
        }
        .alert("도움말", isPresented: $showHelp) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("노트북 주소를 입력해 연결하면 클립보드 공유가 시작됩니다. 확장 화면 시작을 누르면 아이패드가 두 번째 화면이 되고, 앱을 나가면 상태창이 자동으로 떠서 작은 창을 띄운 채 다른 앱을 쓸 수 있습니다.")
        }
        .alert("상태창", isPresented: $showStatusHelp) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("상태창은 화면 속 화면(PiP)으로 떠 있는 작은 창입니다. 떠 있는 동안 클립보드 동기화가 계속됩니다. 상태창을 닫으면 연결이 끊기고, 펼치면 확장 화면으로 돌아옵니다.")
        }
        .alert("포인터 감도", isPresented: $showSensitivityInfo) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("아이패드 모드의 포인터 속도는 PC 프로그램 상태창의 'iPad 포인터 속도'에서 바꿉니다.")
        }
        .sheet(isPresented: $showClipboardSheet) {
            clipboardSheetView
        }
        .sheet(isPresented: $showFilesSheet) {
            FilesView()
        }
    }

    // MARK: 대시보드

    private var dashboardView: some View {
        ScrollView {
            VStack(spacing: 18) {
                headerView
                if !session.connected {
                    addressRow
                }
                mainButton
                if let error = session.errorText {
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                }
                HStack(alignment: .top, spacing: 16) {
                    statusCard
                    settingsCard
                }
                if session.connected {
                    filesCard
                }
                if session.connected {
                    disconnectButton
                }
            }
            .frame(maxWidth: 1080)
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            session.dashboardDidAppear()
        }
    }

    private var headerView: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("DUMONI")
                    .font(.system(size: 36, weight: .black, design: .rounded))
                    .foregroundColor(.white)
                Text(session.headerStatus)
                    .font(.subheadline)
                    .foregroundColor(.dumoniGray)
            }
            Spacer()
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "pawprint.fill")
                        .font(.caption)
                        .foregroundColor(.dumoniGray)
                    Text(session.connected ? "연결됨" : "연결 안 됨")
                        .font(.subheadline)
                        .foregroundColor(.white)
                    Circle()
                        .fill(session.connected ? Color.green : Color.gray)
                        .frame(width: 8, height: 8)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.dumoniCard)
                .clipShape(Capsule())
                Button {
                    showHelp = true
                } label: {
                    Image(systemName: "questionmark")
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.dumoniCard)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var addressRow: some View {
        TextField("노트북 주소 (숫자 IP 권장) — 예: 192.168.2.58", text: $addressInput)
            .textFieldStyle(.plain)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .background(Color.dumoniCard)
            .cornerRadius(10)
    }

    private var mainButton: some View {
        Button {
            if session.connected {
                session.startExtendedScreen()
            } else {
                address = addressInput
                session.connect(addressInput: addressInput)
            }
        } label: {
            HStack(spacing: 8) {
                Text(session.connected ? "확장 화면 시작" : "노트북 연결")
                    .font(.headline)
                Image(systemName: "wifi")
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(Color.dumoniBlue)
            .cornerRadius(12)
        }
        .buttonStyle(.plain)
    }

    private var disconnectButton: some View {
        Button {
            session.disconnect()
        } label: {
            Text("연결 해제")
                .font(.headline)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.white.opacity(0.25), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: 상태창 카드

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("상태창")
                    .font(.headline)
                    .foregroundColor(.white)
                Button {
                    showStatusHelp = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .foregroundColor(.dumoniGray)
                }
                .buttonStyle(.plain)
                Spacer()
                if session.pipStarted {
                    Text("떠 있음")
                        .font(.caption.bold())
                        .foregroundColor(.green)
                } else if session.connected {
                    // fix11: 수동 시작 버튼 복원. 자동 트리거가 안
                    // 걸리는 상황에서 시작 경로 자체가 되는지를
                    // 확정하는 용도를 겸한다.
                    Button {
                        session.enterPiP()
                    } label: {
                        Text("열기")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.dumoniBlue)
                    }
                    .buttonStyle(.plain)
                }
            }
            previewView
            if !session.pipDiagnostics.isEmpty && !session.pipStarted {
                Text(session.pipDiagnostics)
                    .font(.caption2.monospaced())
                    .foregroundColor(.yellow)
                    .multilineTextAlignment(.leading)
            }
            Text("상태창을 닫으면 연결이 끊깁니다 · 숨기기는 가능합니다")
                .font(.caption)
                .foregroundColor(.dumoniGray)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dumoniCard)
        .cornerRadius(16)
    }

    private var previewView: some View {
        ZStack {
            PipHostViewRepresentable { view in
                session.registerPipHost(view)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !session.connected {
                replicaView
            } else if !session.pipSessionExists {
                Text("앱을 나가면 상태창이 자동으로 뜹니다")
                    .font(.caption)
                    .foregroundColor(.dumoniGray)
            }
        }
        .aspectRatio(1.62, contentMode: .fit)
        .background(Color.black)
        .cornerRadius(10)
        .clipped()
    }

    /// 연결 전 미리보기 (참조 앱의 상태창 미리보기 형태).
    private var replicaView: some View {
        ZStack {
            Color.black
            HStack {
                VStack(alignment: .leading, spacing: 10) {
                    Text("DUMONI")
                        .font(.system(size: 17, weight: .black, design: .rounded))
                        .foregroundColor(.white)
                    HStack(spacing: 14) {
                        Image(systemName: "computermouse")
                        Image(systemName: "keyboard")
                        Image(systemName: "doc.on.clipboard")
                        Image(systemName: "headphones")
                    }
                    .font(.system(size: 15))
                    .foregroundColor(Color(red: 0.45, green: 0.55, blue: 0.95))
                    HStack(spacing: 10) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                        Image(systemName: "wifi")
                        Image(systemName: "battery.100")
                    }
                    .font(.system(size: 12))
                    .foregroundColor(.green)
                    Text("상태창을 닫으면 연결이 끊깁니다\n숨기기는 가능합니다")
                        .font(.system(size: 10))
                        .foregroundColor(.dumoniGray)
                }
                Spacer()
                RoundedRectangle(cornerRadius: 16)
                    .stroke(style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                    .foregroundColor(Color.gray.opacity(0.7))
                    .frame(width: 128, height: 94)
            }
            .padding(14)
        }
    }

    // MARK: 공유 설정 카드

    // fix14: 파일 주고받기 카드. PC 웹 서버의 파일 계약(/files,
    // /download, /upload)을 쓰는 FilesView 시트를 연다.
    private var filesCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder")
                .font(.headline)
                .foregroundColor(.white)
            VStack(alignment: .leading, spacing: 2) {
                Text("파일 주고받기")
                    .font(.headline)
                    .foregroundColor(.white)
                Text("PC의 shared_files 폴더와 파일을 주고받습니다")
                    .font(.subheadline)
                    .foregroundColor(.dumoniGray)
            }
            Spacer()
            Button("열기") {
                showFilesSheet = true
            }
            .font(.subheadline)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dumoniCard)
        .cornerRadius(16)
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                DumoniCheckbox(checked: session.mouseKeyboardEnabled, size: 24) {
                    session.setMouseKeyboardEnabled(!session.mouseKeyboardEnabled)
                }
                Text("마우스·키보드 공유")
                    .font(.headline)
                    .foregroundColor(.white)
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.caption)
                    .foregroundColor(.dumoniGray)
                Spacer()
                Button("감도") {
                    showSensitivityInfo = true
                }
                .font(.subheadline)
            }
            Text("키보드는 커서가 있는 기기에 입력됩니다")
                .font(.subheadline)
                .foregroundColor(.dumoniGray)
                .padding(.leading, 34)
                .padding(.top, 6)

            Divider()
                .background(Color.white.opacity(0.08))
                .padding(.vertical, 14)

            HStack(spacing: 10) {
                DumoniCheckbox(checked: session.clipboardEnabled, size: 24) {
                    session.setClipboardEnabled(!session.clipboardEnabled)
                }
                Text("클립보드 공유")
                    .font(.headline)
                    .foregroundColor(.white)
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.caption)
                    .foregroundColor(.dumoniGray)
                Image(systemName: "wifi")
                    .font(.caption)
                    .foregroundColor(.dumoniGray)
                Spacer()
                Button("클립보드 보기") {
                    clipboardText = UIPasteboard.general.string ?? ""
                    showClipboardSheet = true
                }
                .font(.subheadline)
            }
            HStack(spacing: 0) {
                Rectangle()
                    .fill(Color.white.opacity(0.12))
                    .frame(width: 2)
                    .padding(.leading, 11)
                VStack(alignment: .leading, spacing: 12) {
                    directionRow("노트북 → 아이패드", checked: session.syncPcToIpad) {
                        session.setSyncPcToIpad(!session.syncPcToIpad)
                    }
                    directionRow("아이패드 → 노트북", checked: session.syncIpadToPc) {
                        session.setSyncIpadToPc(!session.syncIpadToPc)
                    }
                }
                .padding(.leading, 12)
            }
            .padding(.top, 12)
            .opacity(session.clipboardEnabled ? 1 : 0.35)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dumoniCard)
        .cornerRadius(16)
    }

    private func directionRow(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            DumoniCheckbox(checked: checked, size: 20, action: action)
            Text(title)
                .foregroundColor(.white)
                .font(.body)
        }
    }

    private var clipboardSheetView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("현재 아이패드 클립보드")
                    .font(.headline)
                Spacer()
                Button("닫기") { showClipboardSheet = false }
            }
            ScrollView {
                Text(clipboardText.isEmpty ? "(텍스트 없음)" : clipboardText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            if UIPasteboard.general.hasImages {
                Text("이미지가 포함되어 있습니다.")
                    .font(.caption)
                    .foregroundColor(.gray)
            }
        }
        .padding(20)
    }

    // MARK: 확장 화면 (전체화면)

    private var viewerView: some View {
        ZStack {
            VideoLayerView(hostView: session.hostView)
                .ignoresSafeArea()
            VStack {
                HStack {
                    Text(session.isConnectingVideo ? "연결 중…" : session.headerStatus)
                        .font(.footnote)
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.55))
                        .cornerRadius(8)
                    Spacer()
                }
                Spacer()
                HStack(spacing: 12) {
                    Button("대시보드") {
                        session.stopExtendedScreen()
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    Button("연결 끊기") {
                        session.disconnect()
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
                .padding(.bottom, 10)
            }
            .padding(12)
        }
    }
}

// MARK: - 체크박스

struct DumoniCheckbox: View {
    let checked: Bool
    var size: CGFloat = 24
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.28)
                    .fill(checked ? Color.dumoniBlue : Color.clear)
                RoundedRectangle(cornerRadius: size * 0.28)
                    .stroke(Color.gray.opacity(checked ? 0 : 0.6), lineWidth: 1.5)
                if checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: size * 0.55, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - PiP 호스트 뷰

/// PiP의 원본이 되는 실제 뷰. 백킹 레이어 자체가
/// 상태창 카드의 미리보기 자리. fix12부터는 백킹 레이어가
/// 아니라, PipStatusController가 소유한 전용 레이어를
/// 서브레이어로 빌려 보여주는 자리다. 카드가 사라졌다가
/// 다시 생겨도 같은 레이어를 다시 걸기만 하면 된다.
final class PipHostView: UIView {
    private var hostedLayer: AVSampleBufferDisplayLayer?

    /// 컨트롤러의 전용 레이어를 이 뷰에 건다. 이미 걸려 있던
    /// 레이어는 떼어 낸다 (레이어의 소유자는 컨트롤러로 고정).
    func host(_ layer: AVSampleBufferDisplayLayer) {
        if hostedLayer === layer {
            layoutHostedLayer()
            return
        }
        hostedLayer?.removeFromSuperlayer()
        hostedLayer = layer
        self.layer.addSublayer(layer)
        layoutHostedLayer()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutHostedLayer()
    }

    private func layoutHostedLayer() {
        hostedLayer?.frame = bounds
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}

struct PipHostViewRepresentable: UIViewRepresentable {
    let onMake: (PipHostView) -> Void

    func makeUIView(context: Context) -> PipHostView {
        let view = PipHostView()
        onMake(view)
        return view
    }

    func updateUIView(_ uiView: PipHostView, context: Context) {}
}

// MARK: - 화면보호기 (fix15)

// PC가 설정된 시간 동안 입력이 없음을 알리면 뜨는 전체 화면.
// 검은 배경에 시계와 턱시도 고양이가 분마다 조금씩 자리를 옮긴다.
// 마우스·키보드 입력이 생기면 PC가 끄라는 신호를 보내고, 화면을
// 눌러도 깨울 수 있다 (SessionController.sendWake).
private struct ScreensaverView: View {
    let onWake: () -> Void

    private static let offsets: [CGSize] = [
        CGSize(width: 0, height: 0),
        CGSize(width: -120, height: -60),
        CGSize(width: 110, height: -40),
        CGSize(width: -90, height: 70),
        CGSize(width: 130, height: 50),
        CGSize(width: 0, height: -90),
    ]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let minute = Calendar.current.component(.minute, from: context.date)
            ZStack {
                Color.black
                VStack(spacing: 18) {
                    Image("SaverCat")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 240)
                    Text(context.date.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 64, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                    Text(context.date.formatted(date: .complete, time: .omitted))
                        .font(.title3)
                        .foregroundColor(.gray)
                    Text("마우스를 움직이거나 화면을 누르면 돌아옵니다")
                        .font(.footnote)
                        .foregroundColor(.gray.opacity(0.7))
                        .padding(.top, 12)
                }
                .offset(Self.offsets[minute % Self.offsets.count])
            }
            .contentShape(Rectangle())
            .onTapGesture { onWake() }
        }
        .ignoresSafeArea()
    }
}

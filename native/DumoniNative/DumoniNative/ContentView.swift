import SwiftUI

/// 세션 상태 기계: 연결 폼 → 확장 화면 시청 → PiP 상태창 → 복귀.
/// 클립보드 동기화는 연결 시 시작해 PiP 동안에도 유지되고,
/// 연결 끊기에서만 멈춘다.
final class SessionController: ObservableObject {
    enum Phase: Equatable {
        case form
        case connecting
        case streaming
        case pip
        case failed(String)
    }

    @Published var phase: Phase = .form
    @Published var statusLine = ""
    /// PiP 창이 실제로 떴는가 (placeholder 문구와 복귀 동작의 기준).
    @Published var pipStarted = false

    let hostView = VideoHostView()
    private let feeder = VideoFeeder()

    private var stream: StreamClient?
    private var sync: ClipboardSync?
    private var pip: PipStatusController?
    private var host = ""
    private var syncOnline = false
    private var lastStatusText = ""
    private var pipRestoreHandled = false
    private var resumeByButton = false

    // MARK: - 연결/해제

    func connect(addressInput: String) {
        let normalized = Self.normalizeHost(addressInput)
        guard !normalized.isEmpty else {
            phase = .failed("주소를 입력해 주세요. 예: 192.168.2.58")
            return
        }
        host = normalized
        sync?.stop()
        let sync = ClipboardSync(host: host) { [weak self] online in
            self?.syncOnline = online
            self?.refreshStatusText()
        }
        self.sync = sync
        sync.start()
        startVideo()
    }

    func disconnect() {
        resumeByButton = false
        pipRestoreHandled = false
        pipStarted = false
        stream?.disconnect()
        stream = nil
        sync?.stop()
        sync = nil
        pip?.stop()
        pip = nil
        phase = .form
        statusLine = ""
        lastStatusText = ""
    }

    // MARK: - 확장 화면

    private func startVideo() {
        phase = .connecting
        feeder.reset()
        let client = StreamClient()
        stream = client
        client.onVideo = { [weak self] au, _ in
            guard let self else { return }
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
        client.onState = { [weak self] state in
            DispatchQueue.main.async {
                guard let self else { return }
                switch state {
                case .connected:
                    if self.phase == .connecting { self.phase = .streaming }
                case .failed(let message):
                    if self.phase != .pip {
                        self.phase = .failed("PC 연결 실패: \(message)")
                    }
                case .closed:
                    if self.phase == .streaming || self.phase == .connecting {
                        self.phase = .failed("PC와의 연결이 끊겼습니다.")
                    }
                case .connecting:
                    break
                }
            }
        }
        feeder.onNeedKeyframe = { [weak client] in
            client?.requestKeyframe()
        }
        client.connect(host: host)
        refreshStatusText()
    }

    // MARK: - PiP 상태창

    func enterPiP() {
        guard PipStatusController.isSupported else {
            phase = .failed("이 기기에서는 상태창(PiP)을 사용할 수 없습니다.")
            return
        }
        // 영상 전송은 멈추고 (PC에서 전송도 함께 멈춘다) 동기화만 유지한다.
        stream?.disconnect()
        stream = nil
        let pip = PipStatusController()
        self.pip = pip
        pipStarted = false
        pip.onStarted = { [weak self] in
            self?.pipStarted = true
        }
        pip.onRestore = { [weak self] in
            guard let self else { return }
            self.pipRestoreHandled = true
            self.startVideo()
        }
        pip.onStopped = { [weak self] in
            guard let self else { return }
            if self.pipRestoreHandled {
                self.pipRestoreHandled = false
                return
            }
            if self.resumeByButton {
                self.resumeByButton = false
                self.startVideo()
                return
            }
            // 사용자가 PiP 창을 닫은 경우: 세션 종료.
            self.disconnect()
        }
        pip.onError = { [weak self] message in
            self?.phase = .failed("상태창 시작 실패: \(message)")
        }
        phase = .pip
        refreshStatusText(force: true)
        pip.start(status: lastStatusText)
    }

    /// PiP가 떠 있는 동안 앱 화면에서 누르는 복귀 버튼.
    /// PiP가 실제로 떠 있을 때만 정지 콜백을 기다리고, 아직 안 떴거나
    /// 열리다 만 상태면 콜백을 기다리지 않고 바로 영상을 다시 붙인다
    /// (안 떠 있는 PiP를 stop하면 콜백이 영원히 오지 않는다).
    func resumeFromPiP() {
        if let pip, pip.isActive {
            resumeByButton = true
            pip.stop()
        } else {
            pip?.cancelPendingStart()
            pipStarted = false
            startVideo()
        }
    }

    // MARK: - 상태 문구

    private func refreshStatusText(force: Bool = false) {
        let text = syncOnline
            ? "연결됨 · \(host)\n클립보드 동기화 중"
            : "PC 연결 끊김 · \(host)\n다시 연결을 기다리는 중…"
        if force || text != lastStatusText {
            lastStatusText = text
            statusLine = text.replacingOccurrences(of: "\n", with: " · ")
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

// MARK: - 화면

struct ContentView: View {
    @StateObject private var session = SessionController()
    @AppStorage("dumoni.address") private var address = ""
    @State private var addressInput = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch session.phase {
            case .form, .failed:
                formView
            case .connecting, .streaming:
                viewerView
            case .pip:
                pipPlaceholderView
            }
        }
        .onAppear {
            if addressInput.isEmpty { addressInput = address }
        }
    }

    private var formView: some View {
        VStack(spacing: 16) {
            Text("Dumoni")
                .font(.largeTitle.bold())
                .foregroundColor(.white)
            Text("노트북 주소 (숫자 IP 권장)")
                .font(.subheadline)
                .foregroundColor(.gray)
            TextField("예: 192.168.2.58", text: $addressInput)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .frame(maxWidth: 420)
            if case .failed(let message) = session.phase {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            Button("연결") {
                address = addressInput
                session.connect(addressInput: addressInput)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(24)
    }

    private var viewerView: some View {
        ZStack {
            VideoLayerView(hostView: session.hostView)
                .ignoresSafeArea()
            VStack {
                HStack {
                    Text(session.phase == .connecting ? "연결 중…" : session.statusLine)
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
                    Button("상태창으로 전환") {
                        session.enterPiP()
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

    private var pipPlaceholderView: some View {
        VStack(spacing: 16) {
            Text(session.pipStarted ? "상태창이 떠 있습니다" : "상태창 여는 중…")
                .font(.title2.bold())
                .foregroundColor(.white)
            Text(session.pipStarted
                ? "다른 앱을 사용해도 클립보드 동기화가 계속됩니다.\n상태창의 펼치기 버튼을 누르면 확장 화면으로 돌아옵니다."
                : "잠시만 기다려 주세요. 상태창이 열리지 않으면 오류 화면으로 넘어갑니다.")
                .font(.subheadline)
                .foregroundColor(.gray)
                .multilineTextAlignment(.center)
            Button("확장 화면으로 복귀") {
                session.resumeFromPiP()
            }
            .buttonStyle(.borderedProminent)
            Button("연결 끊기") {
                session.disconnect()
            }
            .buttonStyle(.bordered)
            .tint(.red)
        }
        .padding(24)
    }
}

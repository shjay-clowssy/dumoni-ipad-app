import Foundation
import Network

/// PC 네이티브 전송(TCP 8766) 클라이언트.
///
/// 와이어 형식: [type: 1바이트][길이: 4바이트 LE][페이로드]
///   type 1: 영상 액세스 유닛. 페이로드 = [flags: 1][ptsMs: 8][Annex B]
///   type 2: 커서 JSON {"x","y","v","w","h"}
///   type 3: 제어 JSON. 수신 {"kind":"info","width","height"},
///           송신 {"cmd":"keyframe"}
final class StreamClient {
    enum State {
        case connecting
        case connected
        case failed(String)
        case closed
    }

    struct CursorMessage: Decodable {
        let x: Double
        let y: Double
        let v: Int
        let w: Int
        let h: Int
    }

    private struct ControlMessage: Decodable {
        let kind: String?
        let width: Int?
        let height: Int?
        let on: Bool?
    }

    var onState: ((State) -> Void)?
    /// (액세스 유닛, 키프레임 여부). 네트워크 큐에서 호출된다.
    var onVideo: ((Data, Bool) -> Void)?
    /// 메인 큐에서 호출된다.
    var onCursor: ((CursorMessage) -> Void)?
    /// 메인 큐에서 호출된다.
    var onInfo: ((Int, Int) -> Void)?
    /// fix15: PC의 화면보호기 신호. 메인 큐에서 호출된다.
    var onScreensaver: ((Bool) -> Void)?

    private var connection: NWConnection?
    private var pending: [UInt8] = []
    private let queue = DispatchQueue(label: "dumoni.native.stream")
    private var lastKeyframeRequest = Date.distantPast
    /// fix18: 키프레임 워치독용 타임스탬프. 네트워크 큐에서 기록한다.
    private var lastVideoAt = Date.distantPast
    private var lastKeyframeAt = Date.distantPast
    /// fix18: 마지막 키프레임 이후 도착한 영상 AU 개수.
    private var framesSinceKeyframe = 0
    private var closed = false
    private var becameReady = false
    private var watchdog: DispatchWorkItem?

    func connect(host: String, port: UInt16 = 8766) {
        disconnect()
        closed = false
        let endpoint = NWEndpoint.Host(host)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            onState?(.failed("포트 번호가 올바르지 않습니다."))
            return
        }
        let connection = NWConnection(host: endpoint, port: nwPort, using: .tcp)
        self.connection = connection
        becameReady = false
        onState?(.connecting)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.becameReady = true
                self.watchdog?.cancel()
                self.onState?(.connected)
                self.receiveMore()
            case .failed(let error):
                if !self.closed { self.onState?(.failed(error.localizedDescription)) }
            case .cancelled:
                if !self.closed { self.onState?(.closed) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        // PC가 없거나 주소가 틀렸을 때 "연결 중"에 영원히 머물지 않게.
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.closed, !self.becameReady else { return }
            self.connection?.cancel()
            self.onState?(.failed("연결 시간 초과 (15초) — PC 프로그램이 켜져 있는지, 주소가 맞는지 확인해 주세요."))
        }
        self.watchdog = watchdog
        queue.asyncAfter(deadline: .now() + 15, execute: watchdog)
    }

    func disconnect() {
        closed = true
        watchdog?.cancel()
        watchdog = nil
        connection?.cancel()
        connection = nil
        pending.removeAll()
    }

    /// 인코더 재시작(새 SPS/PPS + IDR)을 요청한다. 남발 방지로 1초에 한 번까지.
    func requestKeyframe() {
        let now = Date()
        guard now.timeIntervalSince(lastKeyframeRequest) >= 1.0 else { return }
        lastKeyframeRequest = now
        sendControl(["cmd": "keyframe"])
    }

    /// fix18: 키프레임 워치독이 읽는 스냅샷. 네트워크 큐에서
    /// 동기화해 읽으므로, 메인 큐 등 다른 큐에서 호출할 것
    /// (네트워크 큐 안에서 부르면 교착한다).
    func videoTimestamps() -> (video: Date, keyframe: Date, framesSinceKeyframe: Int) {
        queue.sync { (lastVideoAt, lastKeyframeAt, framesSinceKeyframe) }
    }

    /// fix15: 화면보호기에서 화면을 눌러 깨우기.
    func sendWake() {
        sendControl(["cmd": "wake"])
    }

    private func sendControl(_ object: [String: String]) {
        guard let connection,
              let payload = try? JSONSerialization.data(withJSONObject: object) else { return }
        var frame = Data()
        frame.append(3)
        var len = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(payload)
        connection.send(content: frame, completion: .idempotent)
    }

    private func receiveMore() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            // fix18: 다음 수신을 먼저 걸어 둔다. 파싱·디코딩이
            // 느려도 TCP 읽기가 막히지 않는다. 완료 핸들러가
            // 직렬 큐에서 돌므로 순서가 유지된다.
            if error == nil, !isComplete {
                self.receiveMore()
            }
            if let data, !data.isEmpty {
                self.appendAndParse(data)
            }
        }
    }

    private func appendAndParse(_ data: Data) {
        pending.append(contentsOf: data)
        while pending.count >= 5 {
            let len = Int(pending[1])
                | Int(pending[2]) << 8
                | Int(pending[3]) << 16
                | Int(pending[4]) << 24
            guard len >= 0, pending.count >= 5 + len else { return }
            let type = pending[0]
            let payload = Data(pending[5 ..< (5 + len)])
            pending.removeFirst(5 + len)
            handle(type: type, payload: payload)
        }
    }

    private func handle(type: UInt8, payload: Data) {
        switch type {
        case 1:
            guard payload.count > 9 else { return }
            let isKeyframe = (payload[payload.startIndex] & 1) == 1
            // fix18: 키프레임 플래그를 버리지 않고 워치독용으로
            // 기록한다. onVideo 콜백 서명은 그대로 둔다.
            lastVideoAt = Date()
            if isKeyframe {
                lastKeyframeAt = Date()
                framesSinceKeyframe = 0
            } else {
                framesSinceKeyframe += 1
            }
            let au = payload.subdata(in: (payload.startIndex + 9) ..< payload.endIndex)
            onVideo?(au, isKeyframe)
        case 2:
            if let cursor = try? JSONDecoder().decode(CursorMessage.self, from: payload) {
                DispatchQueue.main.async { [weak self] in self?.onCursor?(cursor) }
            }
        case 3:
            if let control = try? JSONDecoder().decode(ControlMessage.self, from: payload) {
                if control.kind == "info" {
                    let width = control.width ?? 0
                    let height = control.height ?? 0
                    DispatchQueue.main.async { [weak self] in self?.onInfo?(width, height) }
                } else if control.kind == "screensaver" {
                    let on = control.on ?? false
                    DispatchQueue.main.async { [weak self] in self?.onScreensaver?(on) }
                }
            }
        default:
            break
        }
    }
}

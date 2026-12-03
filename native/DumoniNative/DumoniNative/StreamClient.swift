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
    }

    var onState: ((State) -> Void)?
    /// (액세스 유닛, 키프레임 여부). 네트워크 큐에서 호출된다.
    var onVideo: ((Data, Bool) -> Void)?
    /// 메인 큐에서 호출된다.
    var onCursor: ((CursorMessage) -> Void)?
    /// 메인 큐에서 호출된다.
    var onInfo: ((Int, Int) -> Void)?

    private var connection: NWConnection?
    private var pending: [UInt8] = []
    private let queue = DispatchQueue(label: "dumoni.native.stream")
    private var lastKeyframeRequest = Date.distantPast
    private var closed = false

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
        onState?(.connecting)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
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
    }

    func disconnect() {
        closed = true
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
            if let data, !data.isEmpty {
                self.appendAndParse(data)
            }
            if error == nil, !isComplete {
                self.receiveMore()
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
            let au = payload.subdata(in: (payload.startIndex + 9) ..< payload.endIndex)
            onVideo?(au, isKeyframe)
        case 2:
            if let cursor = try? JSONDecoder().decode(CursorMessage.self, from: payload) {
                DispatchQueue.main.async { [weak self] in self?.onCursor?(cursor) }
            }
        case 3:
            if let control = try? JSONDecoder().decode(ControlMessage.self, from: payload),
               control.kind == "info" {
                let width = control.width ?? 0
                let height = control.height ?? 0
                DispatchQueue.main.async { [weak self] in self?.onInfo?(width, height) }
            }
        default:
            break
        }
    }
}

import Foundation
import UIKit

/// PC 웹 클립보드와의 동기화 (기존 계약 그대로, PC 변경 없음).
///
///   GET  /clipboard -> {text, updated_at, source, image_version, image_updated_at}
///   POST /clipboard {text}
///   GET  /image     -> PNG 바이트 (없으면 404)
///   POST /image     {png_base64}
///
/// 규칙은 이전 앱(v8.3)에서 검증된 것과 같다.
/// - 세션 시작 시점의 클립보드 상태를 기준점으로 삼아, 그 전에 복사한
///   것은 옮기지 않고 연결 후 새로 복사한 것부터 동기화한다.
/// - PC가 알려주는 source("ipad"/"ipad-image")와 updated_at/
///   image_version으로 변경을 감지하고, 내가 방금 쓴 것은
///   changeCount 기준값을 같이 올려 에코를 막는다.
final class ClipboardSync {
    private let baseURL: String
    private let onStatus: (Bool) -> Void

    /// fix16: PC의 화면보호기 상태 (GET /clipboard 응답에 실려 온다).
    /// 메인 액터에서 호출된다.
    var onScreensaver: ((Bool) -> Void)?

    /// 동기화 방향 게이트 (앱의 공유 설정에서 조정).
    /// 꺼진 방향은 옮기지 않는다. 온라인 판정 자체는 방향과 무관하다.
    var allowsPcToIpad = true
    var allowsIpadToPc = true

    private var timer: Timer?
    private var ticking = false
    private var primed = false

    private var lastTextAt: Double?
    private var lastImageVersion: Int?
    private var lastKnownText: String?
    private var lastKnownImageBase64: String?
    private var lastChangeCount: Int?

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config)
    }()

    init(host: String, onStatus: @escaping (Bool) -> Void) {
        baseURL = "http://\(host):8765"
        self.onStatus = onStatus
    }

    func start() {
        stop()
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - 폴링

    private func tick() {
        if ticking { return }
        ticking = true
        Task { [weak self] in
            await self?.tickAsync()
            self?.ticking = false
        }
    }

    private func tickAsync() async {
        guard let url = URL(string: "\(baseURL)/clipboard") else { return }
        var snapshot: [String: Any]?
        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                snapshot = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
        } catch {
            snapshot = nil
        }
        guard let snapshot else {
            await MainActor.run { onStatus(false) }
            return
        }
        await MainActor.run { onStatus(true) }

        // fix16: 화면보호기 상태는 기준점 회차부터 바로 반영한다.
        let saverOn = snapshot["screensaver"] as? Bool ?? false
        await MainActor.run { onScreensaver?(saverOn) }

        if !primed {
            // 기준점만 기록하고 이번 회차는 아무것도 옮기지 않는다.
            lastTextAt = snapshot["updated_at"] as? Double
            lastImageVersion = snapshot["image_version"] as? Int
            let local = await MainActor.run { () -> (String?, String?, Int) in
                var imageBase64: String?
                if let image = UIPasteboard.general.image {
                    imageBase64 = image.pngData()?.base64EncodedString()
                }
                return (UIPasteboard.general.string, imageBase64, UIPasteboard.general.changeCount)
            }
            lastKnownText = local.0
            lastKnownImageBase64 = local.1
            lastChangeCount = local.2
            primed = true
            return
        }

        let source = snapshot["source"] as? String ?? ""
        if allowsPcToIpad {
            await pullImageIfNeeded(snapshot: snapshot, source: source)
            await pullTextIfNeeded(snapshot: snapshot, source: source)
        }
        await pushLocalIfNeeded()
    }

    private func pullImageIfNeeded(snapshot: [String: Any], source: String) async {
        guard let version = snapshot["image_version"] as? Int,
              version != lastImageVersion else { return }
        lastImageVersion = version
        if source == "ipad-image" || source == "ipad" { return }
        guard let url = URL(string: "\(baseURL)/image") else { return }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let image = UIImage(data: data) else { return }
            await MainActor.run {
                UIPasteboard.general.image = image
                self.lastChangeCount = UIPasteboard.general.changeCount
                self.lastKnownImageBase64 = image.pngData()?.base64EncodedString()
            }
        } catch {
            // 다음 폴링에서 다시 시도된다.
        }
    }

    private func pullTextIfNeeded(snapshot: [String: Any], source: String) async {
        guard let updatedAt = snapshot["updated_at"] as? Double,
              updatedAt != lastTextAt else { return }
        lastTextAt = updatedAt
        if source == "ipad" { return }
        guard let text = snapshot["text"] as? String,
              !text.isEmpty, text != lastKnownText else { return }
        await MainActor.run {
            UIPasteboard.general.string = text
            self.lastChangeCount = UIPasteboard.general.changeCount
            self.lastKnownText = text
        }
    }

    private func pushLocalIfNeeded() async {
        if !allowsIpadToPc { return }
        let state = await MainActor.run { () -> (Int, Bool, Bool) in
            let pb = UIPasteboard.general
            return (pb.changeCount, pb.hasImages, pb.hasStrings)
        }
        let changeCount = state.0
        if changeCount == lastChangeCount { return }
        lastChangeCount = changeCount

        if state.1 {
            let pngBase64 = await MainActor.run { () -> String? in
                UIPasteboard.general.image?.pngData()?.base64EncodedString()
            }
            if let pngBase64, pngBase64 != lastKnownImageBase64 {
                lastKnownImageBase64 = pngBase64
                await post(path: "/image", json: ["png_base64": pngBase64])
            }
            return
        }
        if state.2 {
            let text = await MainActor.run { UIPasteboard.general.string }
            if let text, text != lastKnownText {
                lastKnownText = text
                await post(path: "/clipboard", json: ["text": text])
            }
        }
    }

    private func post(path: String, json: [String: String]) async {
        guard let url = URL(string: "\(baseURL)\(path)"),
              let body = try? JSONSerialization.data(withJSONObject: json) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        _ = try? await session.data(for: request)
    }

    /// fix16: 대시보드의 화면보호기를 눌러 깨우기 (웹 채널).
    func sendWake() {
        Task { await post(path: "/saver-wake", json: [:]) }
    }
}

import AVFoundation
import AVKit
import UIKit

/// PiP 상태창. AVPictureInPictureController +
/// AVSampleBufferDisplayLayer 방식으로, 상태 문구를 CoreGraphics로
/// 그린 프레임을 샘플 버퍼로 계속 밀어 넣는다. PiP가 떠 있는 동안
/// 앱 프로세스가 백그라운드에서도 살아 있어 클립보드 동기화가
/// 계속 돌 수 있다. (이전 앱의 네이티브 모듈에서 검증된 방식을
/// 앱 내부 클래스로 옮긴 것이다.)
final class PipStatusController: NSObject {
    /// 사용자가 PiP 창의 펼치기 버튼을 눌러 앱 복귀를 요청했다.
    var onRestore: (() -> Void)?
    /// PiP가 실제로 시작됐다.
    var onStarted: (() -> Void)?
    /// PiP가 완전히 멈췄다 (복귀/닫기 공통, 이후 처리는 호출자 판단).
    var onStopped: (() -> Void)?
    var onError: ((String) -> Void)?

    /// 지금 PiP 창이 실제로 떠 있는가.
    var isActive: Bool {
        pipController?.isPictureInPictureActive ?? false
    }

    private var pipController: AVPictureInPictureController?
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var hostView: UIView?
    private var statusText = "Dumoni"
    private var frameTimer: Timer?
    private var frameCounter: Int64 = 0
    private var audioSessionActivated = false
    private var restoreRequested = false
    private var possibleObservation: NSKeyValueObservation?
    private var startDeadline: Timer?

    private let renderWidth = 640
    private let renderHeight = 360

    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func start(status: String) {
        assert(Thread.isMainThread)
        guard Self.isSupported else {
            onError?("이 기기에서는 상태창(PiP)을 사용할 수 없습니다.")
            return
        }
        statusText = status
        if let controller = pipController, controller.isPictureInPictureActive {
            return
        }
        restoreRequested = false
        activateAudioSession()
        setupPiPIfNeeded()
        enqueueFrame()
        startFrameTimer()
        beginStartWhenPossible()
    }

    /// startPictureInPicture()는 isPictureInPicturePossible이 false인
    /// 동안에는 아무 일도 없이 무시된다 (오류 콜백도 오지 않는다).
    /// 컨트롤러를 만든 직후에는 아직 false인 경우가 많아서, true가 될
    /// 때까지 기다렸다가 시작하고, 3초를 넘기면 오류로 알린다.
    private func beginStartWhenPossible() {
        guard let controller = pipController else { return }
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
            return
        }
        possibleObservation = controller.observe(
            \.isPictureInPicturePossible, options: [.new]
        ) { [weak self] controller, _ in
            guard controller.isPictureInPicturePossible else { return }
            self?.possibleObservation = nil
            self?.startDeadline?.invalidate()
            self?.startDeadline = nil
            controller.startPictureInPicture()
        }
        startDeadline?.invalidate()
        startDeadline = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            guard let self, !self.isActive else { return }
            self.possibleObservation = nil
            self.onError?("상태창을 열 수 없었습니다. 다시 시도해 주세요.")
        }
    }

    func stop() {
        assert(Thread.isMainThread)
        pipController?.stopPictureInPicture()
    }

    /// 시작 대기(possible 대기/마감 타이머)를 취소한다.
    /// 아직 안 뜬 PiP가 나중에 저절로 뜨는 일을 막는다.
    func cancelPendingStart() {
        possibleObservation = nil
        startDeadline?.invalidate()
        startDeadline = nil
    }

    func updateStatus(_ status: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.statusText != status else { return }
            self.statusText = status
            self.enqueueFrame()
        }
    }

    // MARK: - 준비

    private func activateAudioSession() {
        if audioSessionActivated { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            audioSessionActivated = true
        } catch {
            // 실패해도 PiP 시작은 시도한다. 진짜 실패는 delegate로 온다.
        }
    }

    private func setupPiPIfNeeded() {
        if pipController != nil { return }

        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        displayLayer = layer

        // 레이어는 윈도우 계층 안에 있어야 PiP가 동작한다.
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 16, height: 9))
        view.backgroundColor = .black
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        hostView = view
        if let window = keyWindow() {
            window.insertSubview(view, at: 0)
        }

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        pipController = controller
    }

    private func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    // MARK: - 프레임 렌더링/공급

    private func startFrameTimer() {
        if frameTimer != nil { return }
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.enqueueFrame()
        }
    }

    private func stopFrameTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    private func enqueueFrame() {
        guard let layer = displayLayer else { return }
        if layer.status == .failed {
            layer.flush()
        }
        guard layer.isReadyForMoreMediaData,
              let pixelBuffer = makePixelBuffer() else { return }

        var formatDescription: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard let formatDescription else { return }

        frameCounter += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMTime(value: frameCounter, timescale: 1),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        layer.enqueue(sampleBuffer)
    }

    private func makePixelBuffer() -> CVPixelBuffer? {
        let width = renderWidth
        let height = renderHeight
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        var optionalBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, attrs as CFDictionary, &optionalBuffer
        ) == kCVReturnSuccess, let pixelBuffer = optionalBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        context.setFillColor(UIColor(red: 0.07, green: 0.07, blue: 0.10, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        drawStatusText(width: width, height: height)
        UIGraphicsPopContext()
        return pixelBuffer
    }

    private func drawStatusText(width: Int, height: Int) {
        let lines = statusText.components(separatedBy: "\n").filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        var sizes: [CGFloat] = []
        var totalHeight: CGFloat = 0
        for (index, line) in lines.enumerated() {
            var size: CGFloat = index == 0 ? 38 : 30
            let minSize: CGFloat = 18
            while size > minSize {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: size, weight: index == 0 ? .bold : .regular),
                ]
                if (line as NSString).size(withAttributes: attrs).width <= CGFloat(width) - 32 {
                    break
                }
                size -= 2
            }
            sizes.append(size)
            totalHeight += size * 1.35
        }

        var y = (CGFloat(height) - totalHeight) / 2
        for (index, line) in lines.enumerated() {
            let size = sizes[index]
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: size, weight: index == 0 ? .bold : .regular),
                .foregroundColor: index == 0
                    ? UIColor.white
                    : UIColor(red: 0.72, green: 0.80, blue: 0.92, alpha: 1),
                .paragraphStyle: paragraph,
            ]
            let rect = CGRect(x: 16, y: y, width: CGFloat(width) - 32, height: size * 1.35)
            (line as NSString).draw(in: rect, withAttributes: attrs)
            y += size * 1.35
        }
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension PipStatusController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        startDeadline?.invalidate()
        startDeadline = nil
        possibleObservation = nil
        onStarted?()
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        onError?(error.localizedDescription)
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        stopFrameTimer()
        startDeadline?.invalidate()
        startDeadline = nil
        possibleObservation = nil
        onStopped?()
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        restoreRequested = true
        onRestore?()
        completionHandler(true)
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension PipStatusController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        // 상태창은 재생/일시정지 개념이 없다. 계속 프레임을 공급한다.
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ controller: AVPictureInPictureController
    ) -> Bool {
        false
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping @Sendable () -> Void
    ) {
        // 필수 메서드. 건너뛸 구간이 없으므로 완료만 통지한다.
        completionHandler()
    }
}

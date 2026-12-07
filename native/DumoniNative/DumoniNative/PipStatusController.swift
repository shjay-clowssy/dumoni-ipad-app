import AVFoundation
import AVKit
import UIKit

/// PiP 상태창 컨트롤러.
///
/// v2 (구조 변경): 이전 판은 16x9로 숨긴 호스트 뷰의 레이어를 썼는데,
/// 그 방식으로는 PiP가 실제로 뜬 적이 한 번도 없었다 (RN 앱 시절부터
/// 동일). 이번에는 화면에 실제로 보이는 전용 호스트 뷰(PipHostView)의
/// 백킹 레이어를 그대로 쓴다 — 샘플 앱들이 쓰는 표준 구조다.
///
/// fix12 (상시 고정 구조): 레이어는 이제 컨트롤러가 직접 소유하는
/// 전용 AVSampleBufferDisplayLayer다. 상태창 카드는 그 레이어를
/// 서브레이어로 빌려 보여주기만 하고, 컨트롤러는 앱이 살아 있는
/// 내내 유지되며 프레임 공급도 멈추지 않는다 — 진짜 Dumoni의
/// "지정된 상태창"과 같은 구조로, 시작 대상이 항상 자리를
/// 잡고 재생 중인 상태가 된다.
///
/// 시작 절차의 방어선:
/// - startPictureInPicture()는 isPictureInPicturePossible이 false면
///   오류 없이 무시되므로, true가 될 때까지 기다렸다가 호출한다.
/// - 3초 안에 시작되지 않으면 layer 상태와 오디오 세션 결과를 담은
///   오류를 올려서 원인이 화면에 보이게 한다.
/// - 타임스탬프는 호스트 클록 기준으로 찍는다.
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

    private let displayLayer: AVSampleBufferDisplayLayer
    private var pipController: AVPictureInPictureController?
    private var statusText = "Dumoni"
    private var frameTimer: Timer?
    private var audioSessionActivated = false
    private var audioError: String?
    private var restoreRequested = false
    private var possibleObservation: NSKeyValueObservation?
    private var startWatchdog: Timer?
    private var startRequested = false
    private var startRetries = 0
    private(set) var framesEnqueued = 0

    /// 지금 막힌 지점을 가리키는 진단 문자열 (화면 표시용).
    var diagnosticsText: String {
        let layerState: String
        switch displayLayer.status {
        case .unknown: layerState = "unknown"
        case .rendering: layerState = "rendering"
        case .failed: layerState = "failed"
        @unknown default: layerState = "?"
        }
        let possible = pipController?.isPictureInPicturePossible ?? false
        let audio = audioError ?? "ok"
        return "possible=\(possible) active=\(isActive) start요청=\(startRequested) 재시도=\(startRetries) "
            + "layer=\(layerState) frames=\(framesEnqueued) audio=\(audio)"
    }

    private let renderWidth = 640
    private let renderHeight = 360

    /// fix12: 상태창 전용 레이어는 컨트롤러가 직접 소유한다.
    /// 예전에는 상태창 카드 뷰의 백킹 레이어를 빌렸는데, 확장
    /// 화면을 열면 카드가 사라졌다가 새 레이어로 교체돼서,
    /// 컨트롤러가 화면에서 떨어진 옛 레이어를 붙잡는 문제가
    /// 있었다. 이제 카드는 이 레이어를 서브레이어로 빌려
    /// 보여주기만 하고, PiP는 항상 같은 레이어를 들어 올린다.
    var layer: AVSampleBufferDisplayLayer { displayLayer }

    override init() {
        self.displayLayer = AVSampleBufferDisplayLayer()
        super.init()
        displayLayer.videoGravity = .resizeAspect
        // PiP 렌더러가 이 레이어의 타임라인을 "재생 중"으로 인식하려면
        // 컨트롤 타임베이스가 필요하다. 호스트 클록에 맞추고 1배속으로 돌린다.
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        ) == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1.0)
            displayLayer.controlTimebase = timebase
        }
    }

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
        startRequested = false
        startRetries = 0
        activateAudioSession()
        setupControllerIfNeeded()
        enqueueFrame()
        startFrameTimer()
        beginStartWhenPossible()
    }

    func stop() {
        assert(Thread.isMainThread)
        pipController?.stopPictureInPicture()
    }

    /// fix10: 아직 떠 있지 않을 때만 시작한다. 시스템 자동 시작이
    /// 이미 걸었거나 시작 중이면 start() 내부 관문이 걸러 낸다.
    /// 자동 시작 하나만으로는 기기/상황에 따라 걸리지 않는 경우가
    /// 있어, 앱 비활성화 순간의 직접 시작과 이중으로 건다.
    func startIfNeeded(status: String) {
        assert(Thread.isMainThread)
        if isActive { return }
        start(status: status)
    }

    /// fix9: 자동 시작 무장. start()와 같은 준비(오디오 세션,
    /// 컨트롤러, 프레임 공급)를 하되 시작 호출은 하지 않는다 —
    /// 앱이 백그라운드로 갈 때 시스템이 자동으로 시작한다.
    func armAutoStart(status: String) {
        assert(Thread.isMainThread)
        guard Self.isSupported else {
            onError?("이 기기에서는 상태창(PiP)을 사용할 수 없습니다.")
            return
        }
        statusText = status
        restoreRequested = false
        activateAudioSession()
        setupControllerIfNeeded()
        enqueueFrame()
        startFrameTimer()
    }

    /// fix9: 자동 시작 켜고 끄기 (확장 화면 전체화면 중에는 끈다).
    func setAutoStartEnabled(_ on: Bool) {
        pipController?.canStartPictureInPictureAutomaticallyFromInline = on
    }

    /// fix12: 상시 프레임 공급 시작. 컨트롤러가 살아 있는 내내
    /// 프레임을 넣어 레이어의 타임라인이 멈추지 않게 한다 —
    /// 시작 요청이 걸리는 순간 "재생 중"으로 보이는 것이
    /// 상시 구조의 핵심이다. 이미 돌고 있으면 아무 일도 안 한다.
    func startFrameFeeding() {
        assert(Thread.isMainThread)
        enqueueFrame()
        startFrameTimer()
    }

    /// 시작 대기(possible 관찰)를 취소한다.
    func cancelPendingStart() {
        possibleObservation = nil
        startWatchdog?.invalidate()
        startWatchdog = nil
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
            // PiP 자격 요건: 재생 카테고리 + 앱의 audio 백그라운드 모드.
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            audioSessionActivated = true
            audioError = nil
        } catch {
            // 실패해도 시작은 시도하되, 원인을 마감 오류 메시지에 남긴다.
            audioError = error.localizedDescription
        }
    }

    private func setupControllerIfNeeded() {
        if pipController != nil { return }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        // fix9: 유튜브처럼 앱이 백그라운드로 가면 시스템이 자동으로
        // PiP를 시작하게 한다. 확장 화면 전체화면 중에는 호출자가
        // setAutoStartEnabled(false)로 꺼 둔다.
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller
    }

    private func beginStartWhenPossible() {
        guard pipController != nil else { return }
        armWatchdog()
        if pipController?.isPictureInPicturePossible == true {
            performStart()
            return
        }
        possibleObservation = pipController?.observe(
            \.isPictureInPicturePossible, options: [.new]
        ) { [weak self] controller, _ in
            guard controller.isPictureInPicturePossible else { return }
            self?.possibleObservation = nil
            self?.performStart()
        }
    }

    private func performStart() {
        // 첫 프레임이 실제로 화면에 제시된 뒤에 시작해야 시스템이
        // 호출을 삼키지 않는다 — 0.35초 늦춰서 건다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, let controller = self.pipController, !self.isActive else { return }
            self.startRequested = true
            controller.startPictureInPicture()
        }
    }

    private func armWatchdog() {
        startWatchdog?.invalidate()
        startWatchdog = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: false) { [weak self] _ in
            guard let self, !self.isActive else { return }
            if self.startRetries < 1 {
                // 시작 호출이 조용히 삼켜진 경우를 위해 한 번만 재시도한다.
                self.startRetries += 1
                self.startRequested = true
                self.pipController?.startPictureInPicture()
                self.armWatchdog()
                return
            }
            self.possibleObservation = nil
            self.onError?("상태창이 시작되지 않았습니다. [\(self.diagnosticsText)]")
        }
    }

    // MARK: - 프레임 렌더링/공급

    private func startFrameTimer() {
        if frameTimer != nil { return }
        // 상태가 그대로여도 재생 타임라인이 앞으로 가도록 1초마다 프레임을 넣는다.
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.enqueueFrame()
        }
    }

    private func enqueueFrame() {
        let layer = displayLayer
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

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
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

        // 도착 즉시 표시되게 한다 (상태 문구 변경이 바로 반영되도록).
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
        framesEnqueued += 1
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

        // UIKit 텍스트 좌표계(좌상단 원점)에 맞춘다.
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
        startWatchdog?.invalidate()
        startWatchdog = nil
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
        // fix12: 프레임 공급은 멈추지 않는다 (상시 구조).
        startWatchdog?.invalidate()
        startWatchdog = nil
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

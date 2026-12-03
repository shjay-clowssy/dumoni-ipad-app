import ExpoModulesCore
import AVFoundation
import AVKit
import UIKit

/// Dumoni PiP 상태창 + UIPasteboard 브리지.
///
/// PiP는 AVPictureInPictureController + AVSampleBufferDisplayLayer 방식으로,
/// 상태 문구를 CoreGraphics로 그린 프레임을 샘플 버퍼로 계속 밀어 넣는다.
/// PiP가 떠 있는 동안에는 앱 프로세스가 백그라운드에서도 살아 있어
/// JS 쪽 클립보드 동기화 폴링이 계속 돌 수 있다.
///
/// [구조 메모] AVPictureInPictureControllerDelegate와
/// AVPictureInPictureSampleBufferPlaybackDelegate는 둘 다 NSObjectProtocol을
/// 요구하는 @objc 프로토콜이다. NSObject를 상속하지 않는 ExpoModulesCore의
/// Module 클래스는 이 프로토콜들을 채택할 수 없어서(첫 실빌드 오류 2건),
/// PiP 실체는 NSObject 서브클래스인 DumoniPipController가 전담한다.
/// 모듈은 헬퍼를 소유하고, Promise 처리와 sendEvent는 헬퍼의 콜백을 통해
/// 모듈 쪽에서 수행한다.
public class DumoniPipModule: Module {
  // PiP 헬퍼. 콜백 클로저는 전부 [weak self]로 잡아
  // 모듈 → 헬퍼 → 클로저 → 모듈 순환 참조를 막는다.
  // (AVPictureInPictureController.delegate는 weak라 헬퍼는 모듈이 붙든다.)
  private lazy var pip: DumoniPipController = {
    let controller = DumoniPipController()
    controller.onDidStart = { [weak self] in
      guard let self else { return }
      self.startPromise?.resolve(true)
      self.startPromise = nil
      self.sendEvent("onPiPStart", [:])
    }
    controller.onFailedToStart = { [weak self] error in
      guard let self else { return }
      self.startPromise?.reject("ERR_PIP_START", error.localizedDescription)
      self.startPromise = nil
      self.sendEvent("onPiPError", ["message": error.localizedDescription])
    }
    controller.onDidStop = { [weak self] in
      self?.sendEvent("onPiPStop", [:])
    }
    controller.onRestoreUserInterface = { [weak self] in
      self?.sendEvent("onPiPRestore", [:])
    }
    return controller
  }()

  private var startPromise: Promise?

  public func definition() -> ModuleDefinition {
    Name("DumoniPip")

    Events("onPiPStart", "onPiPStop", "onPiPRestore", "onPiPError")

    Function("isPiPSupported") { () -> Bool in
      AVPictureInPictureController.isPictureInPictureSupported()
    }

    AsyncFunction("startPiP") { (status: String, promise: Promise) in
      DispatchQueue.main.async {
        self.beginStartPiP(status: status, promise: promise)
      }
    }

    Function("stopPiP") {
      DispatchQueue.main.async {
        self.pip.stop()
      }
    }

    Function("updateStatus") { (status: String) in
      DispatchQueue.main.async {
        self.pip.applyStatus(status)
      }
    }

    // MARK: - UIPasteboard

    Function("getPasteboardInfo") { () -> [String: Any] in
      let pb = UIPasteboard.general
      return [
        "changeCount": pb.changeCount,
        "hasText": pb.hasStrings,
        "hasImage": pb.hasImages,
      ]
    }

    Function("getPasteboardText") { () -> String? in
      UIPasteboard.general.string
    }

    Function("setPasteboardText") { (text: String) in
      UIPasteboard.general.string = text
    }

    Function("getPasteboardImageBase64") { () -> String? in
      guard let image = UIPasteboard.general.image,
            let data = image.pngData() else {
        return nil
      }
      return data.base64EncodedString()
    }

    Function("setPasteboardImageBase64") { (base64: String) in
      guard let data = Data(base64Encoded: base64),
            let image = UIImage(data: data) else {
        return
      }
      UIPasteboard.general.image = image
    }
  }

  // MARK: - PiP 시작

  private func beginStartPiP(status: String, promise: Promise) {
    guard AVPictureInPictureController.isPictureInPictureSupported() else {
      promise.reject("ERR_PIP_UNSUPPORTED", "이 기기에서는 PiP를 사용할 수 없습니다.")
      return
    }
    pip.statusText = status

    if pip.isPictureInPictureActive {
      promise.resolve(true)
      return
    }
    // 이미 시작 진행 중이면 이전 대기자에게 미완료를 알리고 교체한다.
    if let pending = startPromise {
      pending.resolve(false)
      startPromise = nil
    }
    startPromise = promise

    pip.start()
  }
}

// MARK: - PiP 전담 헬퍼

/// AVPictureInPictureController와 AVSampleBufferDisplayLayer, 프레임 타이머,
/// 상태 문구 렌더링을 소유한다. 상태는 전부 메인 스레드에서만 접근한다
/// (모듈이 메인 큐로 디스패치하고, 델리게이트 콜백과 타이머도 메인에서 온다).
final class DumoniPipController: NSObject {
  // 모듈로의 콜백. Promise resolve/reject와 sendEvent는 모듈이 수행한다.
  var onDidStart: (() -> Void)?
  var onFailedToStart: ((Error) -> Void)?
  var onDidStop: (() -> Void)?
  var onRestoreUserInterface: (() -> Void)?

  private var pipController: AVPictureInPictureController?
  private var displayLayer: AVSampleBufferDisplayLayer?
  private var hostView: UIView?
  var statusText: String = "Dumoni"
  private var frameTimer: Timer?
  private var frameCounter: Int64 = 0
  private var audioSessionActivated = false

  // 렌더링 해상도 (PiP 창 비율 16:9)
  private let renderWidth = 640
  private let renderHeight = 360

  var isPictureInPictureActive: Bool {
    pipController?.isPictureInPictureActive ?? false
  }

  func start() {
    activateAudioSession()
    setupPiPIfNeeded()
    enqueueFrame()
    startFrameTimer()
    pipController?.startPictureInPicture()
  }

  func stop() {
    pipController?.stopPictureInPicture()
  }

  func applyStatus(_ status: String) {
    if statusText == status { return }
    statusText = status
    enqueueFrame()
  }

  // MARK: - 준비

  private func activateAudioSession() {
    if audioSessionActivated { return }
    do {
      let session = AVAudioSession.sharedInstance()
      // PiP 자격 요건: 재생 카테고리 + 앱의 audio 백그라운드 모드(app.json).
      try session.setCategory(.playback, mode: .moviePlayback, options: [])
      try session.setActive(true)
      audioSessionActivated = true
    } catch {
      // 실패해도 PiP 시작은 시도한다. 진짜 실패는 delegate 콜백으로 전달된다.
    }
  }

  private func setupPiPIfNeeded() {
    if pipController != nil { return }

    let layer = AVSampleBufferDisplayLayer()
    layer.videoGravity = .resizeAspect
    displayLayer = layer

    // 레이어는 윈도우 계층 안에 있어야 PiP가 동작한다.
    // 앱 화면 맨 뒤에 작은 뷰로 붙여 두어 눈에 띄지 않게 한다.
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
    // 상태가 그대로여도 재생 타임라인이 앞으로 가도록 1초마다 프레임을 넣는다.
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

    // 도착 즉시 표시되게 한다 (상태 문구 변경이 바로 반영되도록).
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
       CFArrayGetCount(attachments) > 0 {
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

    context.setFillColor(
      UIColor(red: 0.07, green: 0.07, blue: 0.10, alpha: 1).cgColor
    )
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
    let lines = statusText.components(separatedBy: "\n")
      .filter { !$0.isEmpty }
    guard !lines.isEmpty else { return }

    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    paragraph.lineBreakMode = .byTruncatingTail

    // 각 줄의 폰트 크기를 정하고 전체 높이를 계산해 세로 중앙에 배치한다.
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

extension DumoniPipController: AVPictureInPictureControllerDelegate {
  func pictureInPictureControllerDidStartPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    onDidStart?()
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    onFailedToStart?(error)
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    stopFrameTimer()
    onDidStop?()
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    // JS가 이 이벤트를 받고 확장 화면 재연결을 시작한다.
    onRestoreUserInterface?()
    completionHandler(true)
  }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension DumoniPipController: AVPictureInPictureSampleBufferPlaybackDelegate {
  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {
    // 상태창은 재생/일시정지 개념이 없다. 요청을 무시하고 계속 프레임을 공급한다.
  }

  func pictureInPictureControllerTimeRangeForPlayback(
    _ controller: AVPictureInPictureController
  ) -> CMTimeRange {
    // 라이브(무한) 타임라인으로 선언해 탐색 UI가 생기지 않게 한다.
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
    // 필수 메서드. 상태창은 건너뛸 구간이 없고 requiresLinearPlayback이라
    // 건너뛰기 UI도 뜨지 않는다. 완료 통지만 한다(안 하면 시스템이 탐색 중 상태로 남는다).
    completionHandler()
  }
}

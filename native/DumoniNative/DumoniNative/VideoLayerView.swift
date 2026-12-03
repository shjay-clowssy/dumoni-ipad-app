import AVFoundation
import SwiftUI
import UIKit

/// 확장 화면 표시 뷰: AVSampleBufferDisplayLayer + 그 위에 그리는
/// 커서 오버레이. 커서 위치 계산은 실제 영상 크기 기준의 레터박스
/// 영역 안에서 이뤄진다 (이전 앱에서 확정된 방식과 동일).
final class VideoHostView: UIView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let cursorView = CursorView(frame: CGRect(x: 0, y: 0, width: 26, height: 26))

    /// 현재 영상의 실제 크기 (info 메시지/커서 메시지의 w,h로 갱신).
    var videoSize: CGSize = .zero {
        didSet { layoutCursor() }
    }

    private var cursorX = 0.0
    private var cursorY = 0.0
    private var cursorVisible = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        layer.addSublayer(displayLayer)
        cursorView.isHidden = true
        cursorView.isUserInteractionEnabled = false
        addSubview(cursorView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        displayLayer.frame = bounds
        layoutCursor()
    }

    func updateCursor(x: Double, y: Double, visible: Bool, width: Int, height: Int) {
        if width > 0, height > 0 {
            videoSize = CGSize(width: width, height: height)
        }
        cursorX = x
        cursorY = y
        cursorVisible = visible
        layoutCursor()
    }

    private func layoutCursor() {
        guard videoSize.width > 0, videoSize.height > 0,
              bounds.width > 0, bounds.height > 0, cursorVisible else {
            cursorView.isHidden = true
            return
        }
        let viewAspect = bounds.width / bounds.height
        let videoAspect = videoSize.width / videoSize.height
        let rect: CGRect
        if videoAspect > viewAspect {
            let height = bounds.width / videoAspect
            rect = CGRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
        } else {
            let width = bounds.height * videoAspect
            rect = CGRect(x: (bounds.width - width) / 2, y: 0, width: width, height: bounds.height)
        }
        let px = rect.minX + CGFloat(cursorX) * rect.width
        let py = rect.minY + CGFloat(cursorY) * rect.height
        // 커서 뷰의 원점이 화살표 끝점과 일치하도록 그려져 있다.
        cursorView.frame = CGRect(x: px, y: py, width: 26, height: 26)
        cursorView.isHidden = false
    }
}

/// 고전적인 화살표 커서 (끝점이 뷰 원점).
final class CursorView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ rect: CGRect) {
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 1, y: 1))
        path.addLine(to: CGPoint(x: 1, y: 18))
        path.addLine(to: CGPoint(x: 5.5, y: 14.2))
        path.addLine(to: CGPoint(x: 8.2, y: 21))
        path.addLine(to: CGPoint(x: 10.8, y: 19.8))
        path.addLine(to: CGPoint(x: 8, y: 13))
        path.addLine(to: CGPoint(x: 12.5, y: 13))
        path.close()
        UIColor.white.setFill()
        path.fill()
        UIColor.black.setStroke()
        path.lineWidth = 1.2
        path.stroke()
    }
}

struct VideoLayerView: UIViewRepresentable {
    let hostView: VideoHostView

    func makeUIView(context: Context) -> VideoHostView {
        hostView
    }

    func updateUIView(_ uiView: VideoHostView, context: Context) {}
}

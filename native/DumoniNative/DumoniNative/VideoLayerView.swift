import AVFoundation
import SwiftUI
import UIKit

/// 확장 화면 표시 뷰: AVSampleBufferDisplayLayer만 보여준다.
/// fix19: 커서 오버레이를 제거했다. PC가 영상 안에 실제 마우스
/// 커서를 합성해서 보내므로, 앱이 type 2 메시지로 그 위에
/// 커서를 덧그릴 필요가 없다. 영상만 그대로 표시한다.
final class VideoHostView: UIView {
    let displayLayer = AVSampleBufferDisplayLayer()

    /// 현재 영상의 실제 크기 (info 메시지로 갱신). 렌더링에는
    /// 쓰지 않지만 onInfo 배선이 그대로라 유지한다.
    var videoSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        layer.addSublayer(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        displayLayer.frame = bounds
    }
}

struct VideoLayerView: UIViewRepresentable {
    let hostView: VideoHostView

    func makeUIView(context: Context) -> VideoHostView {
        hostView
    }

    func updateUIView(_ uiView: VideoHostView, context: Context) {}
}

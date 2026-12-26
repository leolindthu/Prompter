import AVFoundation
import AVKit
import SwiftUI

/// The picture, whole, as it is recorded.
struct PreviewView: UIViewRepresentable {
    let camera: Camera
    let onRecordButton: () -> Void

    func makeUIView(context: Context) -> PreviewLayers {
        let v = PreviewLayers()
        v.camera = camera
        v.preview.session = camera.session
        v.preview.videoGravity = .resizeAspect
        camera.screen.videoGravity = .resizeAspect
        v.layer.addSublayer(camera.screen)
        v.addGestureRecognizer(UIPinchGestureRecognizer(target: v, action: #selector(PreviewLayers.pinched(_:))))
        let flip = UITapGestureRecognizer(target: v, action: #selector(PreviewLayers.doubleTapped))
        flip.numberOfTapsRequired = 2
        let focus = UITapGestureRecognizer(target: v, action: #selector(PreviewLayers.tapped(_:)))
        focus.require(toFail: flip)
        for g in [flip, focus] { v.addGestureRecognizer(g) }
        // Volume button, camera button or a mic with a shutter key starts and stops the take.
        if #available(iOS 17.2, *) {
            v.addInteraction(AVCaptureEventInteraction { event in if event.phase == .ended { onRecordButton() } })
        }
        return v
    }

    func updateUIView(_ v: PreviewLayers, context: Context) {}
}

final class PreviewLayers: UIView {
    weak var camera: Camera?
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        camera?.screen.frame = bounds
        CATransaction.commit()
    }

    @objc func pinched(_ g: UIPinchGestureRecognizer) {
        if g.state == .began || g.state == .changed { camera?.pinch(began: g.state == .began, scale: g.scale) }
    }

    @objc func doubleTapped() { camera?.flip() }

    @objc func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        camera?.focus(at: preview.captureDevicePointConverted(fromLayerPoint: p))
        let ring = UIView(frame: CGRect(x: 0, y: 0, width: 76, height: 76))
        ring.center = p
        ring.layer.borderColor = UIColor.systemYellow.cgColor
        ring.layer.borderWidth = 1.5
        ring.transform = CGAffineTransform(scaleX: 1.4, y: 1.4)
        addSubview(ring)
        UIView.animate(withDuration: 0.25) { ring.transform = .identity }
        UIView.animate(withDuration: 0.3, delay: 0.9) { ring.alpha = 0 } completion: { _ in ring.removeFromSuperview() }
    }
}

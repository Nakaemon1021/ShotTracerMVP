//
//  CameraPreviewView.swift
//  ShotTracerMVP
//
//  Created by 中江 宏仁 on 2026/02/07.
//

import SwiftUI
import AVFoundation

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    var onPreviewLayer: ((AVCaptureVideoPreviewLayer) -> Void)? = nil
    var onLayoutChanged: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    class Coordinator: NSObject {
        var previewLayer: AVCaptureVideoPreviewLayer?
        weak var hostView: PreviewUIView?
        var onLayoutChanged: (() -> Void)?

        override init() {
            super.init()
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(orientationChanged),
                name: UIDevice.orientationDidChangeNotification,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }

        @objc func orientationChanged() {
            guard let layer = previewLayer else { return }
            updateOrientation(for: layer, in: hostView)
            onLayoutChanged?()
        }

        func updateOrientation(for layer: AVCaptureVideoPreviewLayer, in view: UIView? = nil) {
            guard let connection = layer.connection else { return }

            let resolvedAngle: CGFloat? = {
                if let windowScene = view?.window?.windowScene {
                    let interfaceOrientation: UIInterfaceOrientation
                    if #available(iOS 26.0, *) {
                        interfaceOrientation = windowScene.effectiveGeometry.interfaceOrientation
                    } else {
                        interfaceOrientation = windowScene.interfaceOrientation
                    }
                    switch interfaceOrientation {
                    case .portrait: return 90
                    case .portraitUpsideDown: return 270
                    case .landscapeRight: return 0
                    case .landscapeLeft: return 180
                    default: break
                    }
                }
                switch UIDevice.current.orientation {
                case .portrait: return 90
                case .portraitUpsideDown: return 270
                case .landscapeLeft: return 0
                case .landscapeRight: return 180
                default:
                    if layer.bounds.width > 0 && layer.bounds.height > 0 {
                        return layer.bounds.height >= layer.bounds.width ? 90 : 0
                    }
                    return nil
                }
            }()

            guard let angle = resolvedAngle else { return }
            if #available(iOS 17.0, *) {
                if connection.isVideoRotationAngleSupported(angle),
                   connection.videoRotationAngle != angle {
                    connection.videoRotationAngle = angle
                }
            } else if connection.isVideoOrientationSupported {
                switch Int(angle) {
                case 90: connection.videoOrientation = .portrait
                case 270: connection.videoOrientation = .portraitUpsideDown
                case 0: connection.videoOrientation = .landscapeRight
                case 180: connection.videoOrientation = .landscapeLeft
                default: break
                }
            }
        }
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill

        context.coordinator.previewLayer = view.videoPreviewLayer
        context.coordinator.hostView = view
        context.coordinator.onLayoutChanged = onLayoutChanged
        view.onBoundsOrWindowChanged = { [weak coordinator = context.coordinator, weak view] in
            guard let coordinator, let view else { return }
            coordinator.updateOrientation(for: view.videoPreviewLayer, in: view)
            coordinator.onLayoutChanged?()
        }
        context.coordinator.updateOrientation(for: view.videoPreviewLayer, in: view)

        DispatchQueue.main.async {
            onPreviewLayer?(view.videoPreviewLayer)
        }
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        let layer = uiView.videoPreviewLayer
        layer.frame = uiView.bounds
        context.coordinator.onLayoutChanged = onLayoutChanged
        context.coordinator.updateOrientation(for: layer, in: uiView)
    }
}

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    var onBoundsOrWindowChanged: (() -> Void)?
    private var lastReportedBoundsSize: CGSize = .zero

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onBoundsOrWindowChanged?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoPreviewLayer.frame = self.bounds
        CATransaction.commit()
        if lastReportedBoundsSize != bounds.size {
            lastReportedBoundsSize = bounds.size
            onBoundsOrWindowChanged?()
        }
    }
}

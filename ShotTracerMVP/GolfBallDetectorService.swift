import Foundation
import CoreGraphics
import CoreML
import CoreVideo
import ImageIO
import Vision

nonisolated final class GolfBallDetectorService: @unchecked Sendable {
    static let shared = GolfBallDetectorService()

    /// MyObjectDetector 6 の学習クロップ基準（1920x1080 フレーム短辺 1080px に対する 640px 四方）
    static let cropReferencePixels: CGFloat = 640.0
    static let cropReferenceShortSidePixels: CGFloat = 1080.0

    private let lock = NSLock()
    private var cachedVisionModel: VNCoreMLModel?
    private var didAttemptLoad = false
    private(set) var loadedComputeUnits: MLComputeUnits = .cpuAndNeuralEngine

    init() {}

    /// Core ML モデル（MyObjectDetector 6）をプロセス内で1回だけロードして共有する。
    /// Neural Engine + CPU を優先指定して GPU 描画・動画合成との競合と発熱を抑える。
    func sharedVisionModel() -> VNCoreMLModel? {
        lock.lock()
        defer { lock.unlock() }

        if didAttemptLoad {
            return cachedVisionModel
        }
        didAttemptLoad = true

        guard let modelURL = Bundle.main.url(
            forResource: "MyObjectDetector 6",
            withExtension: "mlmodelc"
        ) else {
            AppLogger.error("Core ML model MyObjectDetector 6.mlmodelc was not found.", category: .vision)
            return nil
        }

        let preferredConfig = MLModelConfiguration()
        preferredConfig.computeUnits = .cpuAndNeuralEngine

        do {
            let mlModel = try MLModel(contentsOf: modelURL, configuration: preferredConfig)
            loadedComputeUnits = preferredConfig.computeUnits
            cachedVisionModel = try VNCoreMLModel(for: mlModel)
            AppLogger.info("Loaded shared Core ML model (MyObjectDetector 6) with computeUnits=.cpuAndNeuralEngine", category: .vision)
            return cachedVisionModel
        } catch {
            AppLogger.error("Primary Core ML load (.cpuAndNeuralEngine) failed, retrying with .all: \(error)", category: .vision)
            let fallbackConfig = MLModelConfiguration()
            fallbackConfig.computeUnits = .all
            do {
                let mlModel = try MLModel(contentsOf: modelURL, configuration: fallbackConfig)
                loadedComputeUnits = fallbackConfig.computeUnits
                cachedVisionModel = try VNCoreMLModel(for: mlModel)
                return cachedVisionModel
            } catch {
                AppLogger.error("Core ML model load failed completely: \(error)", category: .vision)
                return nil
            }
        }
    }

    /// 各直列パイプライン（ライブカメラ用・動画インポート用）で再利用する VNCoreMLRequest を生成する。
    func makeReusableRequest() -> VNCoreMLRequest? {
        guard let visionModel = sharedVisionModel() else { return nil }
        let request = VNCoreMLRequest(model: visionModel)
        request.imageCropAndScaleOption = .scaleFill
        return request
    }

    /// ピクセルバッファと表示向きから、Vision 正規化座標系に対応する正立ピクセルサイズを返す。
    static func orientedImageSize(
        for pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation
    ) -> CGSize {
        orientedImageSize(
            pixelBufferWidth: CVPixelBufferGetWidth(pixelBuffer),
            pixelBufferHeight: CVPixelBufferGetHeight(pixelBuffer),
            orientation: orientation
        )
    }

    static func orientedImageSize(
        pixelBufferWidth: Int,
        pixelBufferHeight: Int,
        orientation: CGImagePropertyOrientation
    ) -> CGSize {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored:
            return CGSize(width: CGFloat(pixelBufferHeight), height: CGFloat(pixelBufferWidth))
        case .up, .down, .upMirrored, .downMirrored:
            return CGSize(width: CGFloat(pixelBufferWidth), height: CGFloat(pixelBufferHeight))
        }
    }

    /// 1080p 短辺で 640x640 px 相当（4K 等でも同一画角比）の Vision `regionOfInterest` を算出する。
    /// `targetBox` が 640px 相当より大きい軸はその幅・高さを維持し、`[0, 1]` 範囲内へ厳密にクランプする。
    static func crop640RegionOfInterest(
        around targetBox: CGRect,
        orientedImageSize: CGSize
    ) -> CGRect {
        let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard orientedImageSize.width > 0, orientedImageSize.height > 0 else {
            return fullFrame
        }

        let standardized = targetBox.standardized
        let targetW = min(1.0, max(0.0, standardized.width))
        let targetH = min(1.0, max(0.0, standardized.height))
        let minDim = min(orientedImageSize.width, orientedImageSize.height)
        let cropSpanPx = minDim * (cropReferencePixels / cropReferenceShortSidePixels)

        let roiW = min(1.0, max(cropSpanPx / orientedImageSize.width, targetW))
        let roiH = min(1.0, max(cropSpanPx / orientedImageSize.height, targetH))

        let centerX = min(1.0, max(0.0, standardized.midX))
        let centerY = min(1.0, max(0.0, standardized.midY))

        let x = min(max(0.0, centerX - roiW * 0.5), max(0.0, 1.0 - roiW))
        let y = min(max(0.0, centerY - roiH * 0.5), max(0.0, 1.0 - roiH))

        var finalW = max(1e-4, min(roiW, 1.0 - x))
        var finalH = max(1e-4, min(roiH, 1.0 - y))
        if x + finalW > 1.0 {
            finalW = max(1e-4, (1.0 - x).nextDown)
        }
        if y + finalH > 1.0 {
            finalH = max(1e-4, (1.0 - y).nextDown)
        }

        return CGRect(x: x, y: y, width: finalW, height: finalH)
    }

    /// `VNCoreMLRequest` が `regionOfInterest` 基準（0...1）で返す `boundingBox` を画像全体の Vision 正規化座標へ戻す。
    static func unnormalizeBoundingBox(
        _ roiNormalizedBox: CGRect,
        fromRegionOfInterest roi: CGRect
    ) -> CGRect {
        CGRect(
            x: roi.minX + roiNormalizedBox.minX * roi.width,
            y: roi.minY + roiNormalizedBox.minY * roi.height,
            width: roiNormalizedBox.width * roi.width,
            height: roiNormalizedBox.height * roi.height
        )
    }
}

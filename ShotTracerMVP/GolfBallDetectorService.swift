import Foundation
import CoreML
import Vision

nonisolated final class GolfBallDetectorService: @unchecked Sendable {
    static let shared = GolfBallDetectorService()

    private let lock = NSLock()
    private var cachedVisionModel: VNCoreMLModel?
    private var didAttemptLoad = false
    private(set) var loadedComputeUnits: MLComputeUnits = .cpuAndNeuralEngine

    init() {}

    /// Core ML モデル（MyObjectDetector 5）をプロセス内で1回だけロードして共有する。
    /// Neural Engine + CPU を優先指定して GPU 描画・動画合成との競合と発熱を抑える。
    func sharedVisionModel() -> VNCoreMLModel? {
        lock.lock()
        defer { lock.unlock() }

        if didAttemptLoad {
            return cachedVisionModel
        }
        didAttemptLoad = true

        guard let modelURL = Bundle.main.url(
            forResource: "MyObjectDetector 5",
            withExtension: "mlmodelc"
        ) else {
            AppLogger.error("Core ML model MyObjectDetector 5.mlmodelc was not found.", category: .vision)
            return nil
        }

        let preferredConfig = MLModelConfiguration()
        preferredConfig.computeUnits = .cpuAndNeuralEngine

        do {
            let mlModel = try MLModel(contentsOf: modelURL, configuration: preferredConfig)
            loadedComputeUnits = preferredConfig.computeUnits
            cachedVisionModel = try VNCoreMLModel(for: mlModel)
            AppLogger.info("Loaded shared Core ML model with computeUnits=.cpuAndNeuralEngine", category: .vision)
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
}

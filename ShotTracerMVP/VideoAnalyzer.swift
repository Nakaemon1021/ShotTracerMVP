//
//  VideoAnalyzer.swift
//  ShotTracerMVP
//

import Foundation
import AVFoundation
import Vision
import CoreML
import CoreGraphics
import ImageIO
import QuartzCore

nonisolated struct VideoAnalyzer {

    nonisolated struct TimedPoint: Equatable, Sendable {
        let point: CGPoint
        let presentationTime: CMTime
        var isSynthetic: Bool = false

        var presentationTimeSeconds: Double {
            CMTimeGetSeconds(presentationTime)
        }
    }

    nonisolated struct Input: Sendable {
        let videoURL: URL
        let startPointNormalized: CGPoint
        let club: String
        var interFrameYieldNanoseconds: UInt64 = 0

        init(
            videoURL: URL,
            startPointNormalized: CGPoint,
            club: String,
            interFrameYieldNanoseconds: UInt64 = 0
        ) {
            self.videoURL = videoURL
            self.startPointNormalized = startPointNormalized
            self.club = club
            self.interFrameYieldNanoseconds = interFrameYieldNanoseconds
        }
    }

    nonisolated struct Output: Sendable {
        let trajectory: [TimedPoint]
        let isShotDetected: Bool
        let diagnosticLogs: [String]
        let processingTimeSeconds: Double
        let shotTimeSeconds: Double
        let nominalFPS: Double
        let orientedVideoSize: CGSize
        let detectionRoute: String?
    }

    nonisolated struct ProgressHandlers: Sendable {
        var onMetadataLoaded: (@Sendable (_ nominalFPS: Double, _ orientedSize: CGSize) async -> Void)?
        var shouldContinue: (@Sendable () async -> Bool)?
        var onDebugBoundingBox: (@Sendable (_ normalizedRect: CGRect) async -> Void)?
        var onShotDetected: (@Sendable (_ initialTrajectory: [TimedPoint], _ shotTimeSeconds: Double) async -> Void)?
        var onTrajectoryPointAppended: (@Sendable (_ point: TimedPoint) async -> Void)?

        init(
            onMetadataLoaded: (@Sendable (_ nominalFPS: Double, _ orientedSize: CGSize) async -> Void)? = nil,
            shouldContinue: (@Sendable () async -> Bool)? = nil,
            onDebugBoundingBox: (@Sendable (_ normalizedRect: CGRect) async -> Void)? = nil,
            onShotDetected: (@Sendable (_ initialTrajectory: [TimedPoint], _ shotTimeSeconds: Double) async -> Void)? = nil,
            onTrajectoryPointAppended: (@Sendable (_ point: TimedPoint) async -> Void)? = nil
        ) {
            self.onMetadataLoaded = onMetadataLoaded
            self.shouldContinue = shouldContinue
            self.onDebugBoundingBox = onDebugBoundingBox
            self.onShotDetected = onShotDetected
            self.onTrajectoryPointAppended = onTrajectoryPointAppended
        }
    }

    nonisolated enum AnalysisError: Error, LocalizedError, Equatable {
        case missingVideoTrack
        case readerStartFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingVideoTrack:
                return "動画トラックが見つかりません"
            case .readerStartFailed(let detail):
                return "動画リーダーの開始に失敗しました: \(detail)"
            }
        }
    }

    nonisolated struct ImpactBurstGate: Sendable {
        private(set) var burstUntil: CMTime = .invalid
        private(set) var canTriggerOriginBurst: Bool = true
        private(set) var canTriggerTrackerBurst: Bool = false
        private var originStableFrames: Int = 0
        private var trackerStableFrames: Int = 0

        func isBurstActive(at time: CMTime) -> Bool {
            burstUntil.isValid && CMTimeCompare(time, burstUntil) <= 0
        }

        mutating func resetTrackerStability() {
            canTriggerTrackerBurst = false
            trackerStableFrames = 0
        }

        mutating func evaluate(
            at presentationTime: CMTime,
            duration: CMTime,
            originColorDiff: Float,
            trackerColorDiff: Float,
            hasTrackerColorSample: Bool
        ) -> Bool {
            if isBurstActive(at: presentationTime) {
                // バースト中は両条件を非武装に保ち、バースト中に原点色が変化しても終了直後に再発火させない
                canTriggerOriginBurst = false
                canTriggerTrackerBurst = false
                originStableFrames = 0
                trackerStableFrames = 0
                return false
            }

            if originColorDiff < 0.007 {
                originStableFrames += 1
                if originStableFrames >= 2 {
                    canTriggerOriginBurst = true
                }
            } else {
                originStableFrames = 0
            }

            if hasTrackerColorSample && trackerColorDiff < 0.025 {
                trackerStableFrames += 1
                if trackerStableFrames >= 4 {
                    canTriggerTrackerBurst = true
                }
            } else {
                trackerStableFrames = 0
            }

            let shouldTriggerOrigin = canTriggerOriginBurst && originColorDiff >= 0.010
            let shouldTriggerTracker =
                canTriggerTrackerBurst &&
                hasTrackerColorSample &&
                trackerColorDiff >= 0.08

            guard shouldTriggerOrigin || shouldTriggerTracker else {
                return false
            }

            canTriggerOriginBurst = false
            canTriggerTrackerBurst = false
            originStableFrames = 0
            trackerStableFrames = 0
            burstUntil = CMTimeAdd(presentationTime, duration)
            return true
        }
    }

    nonisolated struct BallCoreGrid: Sendable {
        static let size: Int = 44
        let rgb: [UInt8] // length = size * size * 3

        func pixel(x: Int, y: Int) -> (r: Float, g: Float, b: Float, luma: Float) {
            let idx = (y * Self.size + x) * 3
            let r = Float(rgb[idx])
            let g = Float(rgb[idx + 1])
            let b = Float(rgb[idx + 2])
            let luma = 0.299 * r + 0.587 * g + 0.114 * b
            return (r, g, b, luma)
        }
    }

    nonisolated struct BallCoreEvaluation: Sendable {
        let minCoreDiff: Float
        let trimmedRingDiff: Float
        let coreGoneThreshold: Float
        let isCoreMissingNow: Bool
        let isBackgroundStationary: Bool
        let didJustVanish: Bool
        let consecutiveMissingStationaryFrames: Int
        let isConfirmedDisappearance: Bool
    }

    nonisolated struct BallCoreMonitor: Sendable {
        private(set) var isInitialized: Bool = false
        private(set) var coreCenterX: Int = 22
        private(set) var coreCenterY: Int = 22
        private(set) var initialBallContrast: Float = 0.20
        private var initialGrid: BallCoreGrid?
        private var cleanRingGrid: BallCoreGrid?
        private var baselineCoreDiff: Float = 0.008
        private(set) var stablePresentFrames: Int = 0
        private var wasMissingPrevFrame: Bool = false
        private(set) var consecutiveMissingFrames: Int = 0
        private(set) var consecutiveMissingStationaryFrames: Int = 0
        private var transientRingTransitAllowance: Int = 0
        private(set) var lastIntactPts: CMTime = .invalid

        mutating func evaluate(
            grid: BallCoreGrid,
            at presentationTime: CMTime
        ) -> BallCoreEvaluation {
            let n = BallCoreGrid.size
            if !isInitialized {
                var bestCX = n / 2
                var bestCY = n / 2
                var bestScore: Float = -Float.infinity
                var bestContrast: Float = 0.15

                for cy in 12...(n - 13) {
                    for cx in 12...(n - 13) {
                        let dist = hypot(Float(cx - n / 2), Float(cy - n / 2))
                        guard dist <= 11.0 else { continue }

                        var cR: Float = 0, cG: Float = 0, cB: Float = 0, cL: Float = 0
                        var cCount: Float = 0
                        for dy in -3...3 {
                            for dx in -3...3 {
                                let px = grid.pixel(x: cx + dx, y: cy + dy)
                                cR += px.r; cG += px.g; cB += px.b; cL += px.luma
                                cCount += 1
                            }
                        }
                        cR /= cCount; cG /= cCount; cB /= cCount; cL /= cCount

                        var rR: Float = 0, rG: Float = 0, rB: Float = 0, rL: Float = 0
                        var rCount: Float = 0
                        for dy in -8...8 {
                            for dx in -8...8 {
                                let cheb = max(abs(dx), abs(dy))
                                guard cheb >= 6 && cheb <= 8 else { continue }
                                let px = grid.pixel(x: cx + dx, y: cy + dy)
                                rR += px.r; rG += px.g; rB += px.b; rL += px.luma
                                rCount += 1
                            }
                        }
                        rR /= max(rCount, 1); rG /= max(rCount, 1); rB /= max(rCount, 1); rL /= max(rCount, 1)

                        let colorDiff = (abs(cR - rR) + abs(cG - rG) + abs(cB - rB)) / 3.0
                        let brightDiff = max(0.0, cL - rL)
                        let score = colorDiff + brightDiff * 0.65 - dist * 1.4
                        if score > bestScore {
                            bestScore = score
                            bestCX = cx
                            bestCY = cy
                            bestContrast = max(0.08, (colorDiff + brightDiff * 0.5) / 255.0)
                        }
                    }
                }

                coreCenterX = bestCX
                coreCenterY = bestCY
                initialBallContrast = bestContrast
                initialGrid = grid
                cleanRingGrid = grid
                isInitialized = true
                stablePresentFrames = 1
                lastIntactPts = presentationTime
                return BallCoreEvaluation(
                    minCoreDiff: 0.0,
                    trimmedRingDiff: 0.0,
                    coreGoneThreshold: max(0.042, min(0.095, bestContrast * 0.22)),
                    isCoreMissingNow: false,
                    isBackgroundStationary: true,
                    didJustVanish: false,
                    consecutiveMissingStationaryFrames: 0,
                    isConfirmedDisappearance: false
                )
            }

            guard let initGrid = initialGrid, let ringRef = cleanRingGrid else {
                return BallCoreEvaluation(
                    minCoreDiff: 0.0,
                    trimmedRingDiff: 0.0,
                    coreGoneThreshold: 0.06,
                    isCoreMissingNow: false,
                    isBackgroundStationary: true,
                    didJustVanish: false,
                    consecutiveMissingStationaryFrames: 0,
                    isConfirmedDisappearance: false
                )
            }

            // 1. ±4セル（カメラ微振動許容）での 7x7 ボールコアテンプレート最小SAD
            var minCoreDiff: Float = Float.infinity
            for shiftY in -4...4 {
                let targetCY = coreCenterY + shiftY
                guard targetCY - 3 >= 0 && targetCY + 3 < n else { continue }
                for shiftX in -4...4 {
                    let targetCX = coreCenterX + shiftX
                    guard targetCX - 3 >= 0 && targetCX + 3 < n else { continue }
                    var sadSum: Float = 0.0
                    for uY in -3...3 {
                        for uX in -3...3 {
                            let curPx = grid.pixel(x: targetCX + uX, y: targetCY + uY)
                            let refPx = initGrid.pixel(x: coreCenterX + uX, y: coreCenterY + uY)
                            sadSum += abs(curPx.r - refPx.r) + abs(curPx.g - refPx.g) + abs(curPx.b - refPx.b)
                        }
                    }
                    let sad = sadSum / (49.0 * 765.0)
                    if sad < minCoreDiff {
                        minCoreDiff = sad
                    }
                }
            }

            // 2. 外周リング（ボール中心から距離14セル以上）の下位60%トリム平均差分
            var ringDiffs: [Float] = []
            ringDiffs.reserveCapacity(800)
            for y in stride(from: 0, to: n, by: 2) {
                for x in stride(from: 0, to: n, by: 2) {
                    let cheb = max(abs(x - coreCenterX), abs(y - coreCenterY))
                    guard cheb >= 14 else { continue }
                    let curPx = grid.pixel(x: x, y: y)
                    let r1 = ringRef.pixel(x: x, y: y)
                    let r0 = initGrid.pixel(x: x, y: y)
                    let d1 = (abs(curPx.r - r1.r) + abs(curPx.g - r1.g) + abs(curPx.b - r1.b)) / 765.0
                    let d0 = (abs(curPx.r - r0.r) + abs(curPx.g - r0.g) + abs(curPx.b - r0.b)) / 765.0
                    ringDiffs.append(min(d1, d0))
                }
            }
            ringDiffs.sort()
            let trimCount = max(1, Int(Float(ringDiffs.count) * 0.60))
            var ringSum: Float = 0.0
            for i in 0..<trimCount { ringSum += ringDiffs[i] }
            let trimmedRingDiff = ringSum / Float(trimCount)

            let coreGoneThreshold = max(
                0.042,
                min(0.095, max(baselineCoreDiff * 3.2, initialBallContrast * 0.22))
            )

            let isCoreIntact = minCoreDiff < coreGoneThreshold * 0.78
            if isCoreIntact {
                baselineCoreDiff = min(0.025, max(0.005, baselineCoreDiff * 0.85 + minCoreDiff * 0.15))
                stablePresentFrames += 1
                lastIntactPts = presentationTime
                if trimmedRingDiff < 0.022 && stablePresentFrames.isMultiple(of: 8) {
                    cleanRingGrid = grid
                }
            }

            let isCoreMissingNow = (stablePresentFrames >= 5) && (minCoreDiff >= coreGoneThreshold)
            let isBackgroundStationary =
                trimmedRingDiff < 0.048 &&
                minCoreDiff >= max(trimmedRingDiff * 1.75, coreGoneThreshold)

            let didJustVanish = isCoreMissingNow && !wasMissingPrevFrame
            wasMissingPrevFrame = isCoreMissingNow

            if isCoreMissingNow {
                consecutiveMissingFrames += 1
                if isBackgroundStationary {
                    consecutiveMissingStationaryFrames += 1
                    transientRingTransitAllowance = 1
                } else if consecutiveMissingFrames <= 2 || transientRingTransitAllowance > 0 {
                    transientRingTransitAllowance = max(0, transientRingTransitAllowance - 1)
                } else {
                    consecutiveMissingStationaryFrames = 0
                }
            } else {
                consecutiveMissingFrames = 0
                consecutiveMissingStationaryFrames = 0
                transientRingTransitAllowance = 0
            }

            let isConfirmedDisappearance = consecutiveMissingStationaryFrames >= 6

            return BallCoreEvaluation(
                minCoreDiff: minCoreDiff,
                trimmedRingDiff: trimmedRingDiff,
                coreGoneThreshold: coreGoneThreshold,
                isCoreMissingNow: isCoreMissingNow,
                isBackgroundStationary: isBackgroundStationary,
                didJustVanish: didJustVanish,
                consecutiveMissingStationaryFrames: consecutiveMissingStationaryFrames,
                isConfirmedDisappearance: isConfirmedDisappearance
            )
        }
    }

    private struct LumaFrame {
        let width: Int
        let height: Int
        let values: [UInt8]
    }

    private struct CoreMLFlightDetection {
        let candidate: (box: CGRect, confidence: VNConfidence)?
        let diagnostics: [String]
    }

    private enum InternalLoopPhase: String {
        case armed = "READY"
        case shotTracking = "TRACKING"
    }

    nonisolated static func cgImageOrientation(
        from transform: CGAffineTransform
    ) -> CGImagePropertyOrientation {
        let lenU = hypot(transform.a, transform.b)
        let lenV = hypot(transform.c, transform.d)
        guard lenU > 0, lenV > 0 else { return .up }

        let ux = Int((transform.a / lenU).rounded())
        let uy = Int((transform.b / lenU).rounded())
        let vx = Int((transform.c / lenV).rounded())
        let vy = Int((transform.d / lenV).rounded())

        switch (ux, uy, vx, vy) {
        case (1, 0, 0, 1): return .up
        case (-1, 0, 0, -1): return .down
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, 1): return .upMirrored
        case (1, 0, 0, -1): return .downMirrored
        case (0, 1, 1, 0): return .leftMirrored
        case (0, -1, -1, 0): return .rightMirrored
        default: return .up
        }
    }

    nonisolated static func rawBufferPoint(
        fromVisionPoint visionPoint: CGPoint,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        let dx = visionPoint.x
        let dy = 1.0 - visionPoint.y

        switch orientation {
        case .up: return CGPoint(x: dx, y: dy)
        case .down: return CGPoint(x: 1.0 - dx, y: 1.0 - dy)
        case .right: return CGPoint(x: dy, y: 1.0 - dx)
        case .left: return CGPoint(x: 1.0 - dy, y: dx)
        case .upMirrored: return CGPoint(x: 1.0 - dx, y: dy)
        case .downMirrored: return CGPoint(x: dx, y: 1.0 - dy)
        case .leftMirrored: return CGPoint(x: dy, y: dx)
        case .rightMirrored: return CGPoint(x: 1.0 - dy, y: 1.0 - dx)
        }
    }

    private static func getAverageColor(
        from pixelBuffer: CVPixelBuffer,
        in rectNormalized: CGRect,
        orientation: CGImagePropertyOrientation = .up
    ) -> (r: Float, g: Float, b: Float)? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let heightReal = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let corner1 = rawBufferPoint(
            fromVisionPoint: CGPoint(x: rectNormalized.minX, y: rectNormalized.minY),
            orientation: orientation
        )
        let corner2 = rawBufferPoint(
            fromVisionPoint: CGPoint(x: rectNormalized.maxX, y: rectNormalized.maxY),
            orientation: orientation
        )
        let minRawX = min(corner1.x, corner2.x)
        let maxRawX = max(corner1.x, corner2.x)
        let minRawY = min(corner1.y, corner2.y)
        let maxRawY = max(corner1.y, corner2.y)

        let startX = max(0, Int(minRawX * CGFloat(width)))
        let startY = max(0, Int(minRawY * CGFloat(heightReal)))
        let endX = min(width - 1, Int(maxRawX * CGFloat(width)))
        let endY = min(heightReal - 1, Int(maxRawY * CGFloat(heightReal)))

        guard startX < endX && startY < endY else { return nil }
        var sumR: Int = 0, sumG: Int = 0, sumB: Int = 0, count: Int = 0

        for y in startY...endY {
            let rowData = baseAddress.advanced(by: y * bytesPerRow)
            for x in startX...endX {
                let offset = x * 4
                sumB += Int(rowData.load(fromByteOffset: offset, as: UInt8.self))
                sumG += Int(rowData.load(fromByteOffset: offset + 1, as: UInt8.self))
                sumR += Int(rowData.load(fromByteOffset: offset + 2, as: UInt8.self))
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return (Float(sumR) / Float(count), Float(sumG) / Float(count), Float(sumB) / Float(count))
    }

    private static func calculateColorDifference(
        color1: (r: Float, g: Float, b: Float),
        color2: (r: Float, g: Float, b: Float)
    ) -> Float {
        let diffR = abs(color1.r - color2.r)
        let diffG = abs(color1.g - color2.g)
        let diffB = abs(color1.b - color2.b)
        return (diffR + diffG + diffB) / (255.0 * 3.0)
    }

    private static func makeBallCoreGrid(
        from pixelBuffer: CVPixelBuffer,
        in visionRect: CGRect,
        orientation: CGImagePropertyOrientation = .up
    ) -> BallCoreGrid? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let imageWidth = CVPixelBufferGetWidth(pixelBuffer)
        let imageHeight = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let clampedRect = visionRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard clampedRect.width > 0.005, clampedRect.height > 0.005 else { return nil }

        let n = BallCoreGrid.size
        var rgb = [UInt8](repeating: 0, count: n * n * 3)

        for y in 0..<n {
            let visionY = clampedRect.maxY - (CGFloat(y) + 0.5) / CGFloat(n) * clampedRect.height
            for x in 0..<n {
                let visionX = clampedRect.minX + (CGFloat(x) + 0.5) / CGFloat(n) * clampedRect.width
                let rawPt = rawBufferPoint(
                    fromVisionPoint: CGPoint(x: visionX, y: visionY),
                    orientation: orientation
                )
                let sx = min(imageWidth - 1, max(0, Int(rawPt.x * CGFloat(imageWidth))))
                let sy = min(imageHeight - 1, max(0, Int(rawPt.y * CGFloat(imageHeight))))
                let row = baseAddress.advanced(by: sy * bytesPerRow)
                let offset = sx * 4
                let dst = (y * n + x) * 3
                rgb[dst] = row.load(fromByteOffset: offset + 2, as: UInt8.self)     // R
                rgb[dst + 1] = row.load(fromByteOffset: offset + 1, as: UInt8.self) // G
                rgb[dst + 2] = row.load(fromByteOffset: offset, as: UInt8.self)     // B
            }
        }
        return BallCoreGrid(rgb: rgb)
    }

    private static func detectFlightBall(
        in pixelBuffer: CVPixelBuffer,
        request: VNCoreMLRequest?,
        orientation: CGImagePropertyOrientation = .up,
        searchBox: CGRect
    ) -> CoreMLFlightDetection {
        guard let request else {
            return CoreMLFlightDetection(
                candidate: nil,
                diagnostics: ["🤖 CORE ML REJECTED reason:model-unavailable"]
            )
        }

        do {
            try VNImageRequestHandler(
                cvPixelBuffer: pixelBuffer,
                orientation: orientation
            ).perform([request])
        } catch {
            AppLogger.error("❌ Core ML request failed: \(error)", category: .vision)
            return CoreMLFlightDetection(
                candidate: nil,
                diagnostics: ["🤖 CORE ML REJECTED reason:request-failed"]
            )
        }

        let acceptedSearchBox = searchBox
            .insetBy(dx: -0.02, dy: -0.02)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        let observations = request.results as? [VNRecognizedObjectObservation] ?? []
        var diagnostics: [String] = []
        var candidates: [(box: CGRect, confidence: VNConfidence)] = []

        if observations.isEmpty {
            diagnostics.append("🤖 CORE ML RAW no-object-observations")
        }

        for observation in observations {
            let labels = observation.labels.map {
                "\($0.identifier):\(String(format: "%.3f", $0.confidence))"
            }.joined(separator: ",")
            let box = observation.boundingBox
            let normalizedLabel = observation.labels.first?.identifier
                .lowercased()
                .replacingOccurrences(of: " ", with: "_")
                .replacingOccurrences(of: "-", with: "_")
            let golfBallLabel = observation.labels.first(where: {
                $0.identifier.lowercased()
                    .replacingOccurrences(of: " ", with: "_")
                    .replacingOccurrences(of: "-", with: "_") == "golf_ball"
            })

            guard let golfBallLabel else {
                diagnostics.append(
                    "🤖 CORE ML REJECTED reason:label-mismatch labels:[\(labels)] primary:\(normalizedLabel ?? "none")"
                )
                continue
            }

            guard golfBallLabel.confidence >= 0.25 else {
                diagnostics.append(
                    "🤖 CORE ML REJECTED reason:low-confidence label:\(golfBallLabel.identifier) confidence:\(golfBallLabel.confidence)"
                )
                continue
            }

            guard acceptedSearchBox.contains(CGPoint(x: box.midX, y: box.midY)) else {
                diagnostics.append(
                    "🤖 CORE ML REJECTED reason:outside-search-box label:\(golfBallLabel.identifier) confidence:\(golfBallLabel.confidence) x:\(box.midX) y:\(box.midY)"
                )
                continue
            }

            diagnostics.append(
                "🤖 CORE ML RAW label:\(golfBallLabel.identifier) confidence:\(golfBallLabel.confidence) x:\(box.midX) y:\(box.midY) w:\(box.width) h:\(box.height)"
            )
            candidates.append((box, golfBallLabel.confidence))
        }

        return CoreMLFlightDetection(
            candidate: candidates.max { $0.confidence < $1.confidence },
            diagnostics: diagnostics
        )
    }

    private static func makeLumaFrame(
        from pixelBuffer: CVPixelBuffer,
        in rectNormalized: CGRect,
        orientation: CGImagePropertyOrientation = .up,
        width: Int = 96,
        height: Int = 128
    ) -> LumaFrame? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let imageWidth = CVPixelBufferGetWidth(pixelBuffer)
        let imageHeight = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let searchRect = rectNormalized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard searchRect.width > 0, searchRect.height > 0 else {
            return nil
        }

        var values = [UInt8](repeating: 0, count: width * height)

        for y in 0..<height {
            let visionY = searchRect.maxY - (CGFloat(y) + 0.5) / CGFloat(height) * searchRect.height
            for x in 0..<width {
                let visionX = searchRect.minX + (CGFloat(x) + 0.5) / CGFloat(width) * searchRect.width
                let rawPoint = rawBufferPoint(
                    fromVisionPoint: CGPoint(x: visionX, y: visionY),
                    orientation: orientation
                )
                let sourceX = min(imageWidth - 1, max(0, Int(rawPoint.x * CGFloat(imageWidth))))
                let sourceY = min(imageHeight - 1, max(0, Int(rawPoint.y * CGFloat(imageHeight))))
                let row = baseAddress.advanced(by: sourceY * bytesPerRow)
                let offset = sourceX * 4
                let blue = Int(row.load(fromByteOffset: offset, as: UInt8.self))
                let green = Int(row.load(fromByteOffset: offset + 1, as: UInt8.self))
                let red = Int(row.load(fromByteOffset: offset + 2, as: UInt8.self))
                values[y * width + x] = UInt8((77 * red + 150 * green + 29 * blue) >> 8)
            }
        }

        return LumaFrame(width: width, height: height, values: values)
    }

    private static func movingBlob(
        comparedTo reference: LumaFrame,
        current: LumaFrame,
        in searchRect: CGRect,
        originVisionPoint: CGPoint? = nil
    ) -> CGRect? {
        guard reference.width == current.width,
              reference.height == current.height else {
            return nil
        }

        let width = current.width
        let height = current.height
        let minimumComponentPixels = 3
        let maximumComponentPixels = 140

        // 順光〜暗背景での明色ボール／ブラー軌跡に加え、逆光（明るい空背景 ref >= 175）での黒シルエット飛球も極性別に検出する
        func signalPolarityAndDelta(ref: UInt8, cur: UInt8) -> (polarity: Int8, delta: Int) {
            let r = Int(ref)
            let c = Int(cur)
            let posThreshold = r < 95 ? 16 : 22
            if c - r >= posThreshold {
                return (1, c - r)
            }
            if r >= 175 && r - c >= 22 {
                return (-1, r - c)
            }
            return (0, 0)
        }

        var visited = [Bool](repeating: false, count: current.values.count)
        var bestComponent: (score: Float, rect: CGRect)?

        for index in current.values.indices {
            guard !visited[index] else { continue }
            let seed = signalPolarityAndDelta(
                ref: reference.values[index],
                cur: current.values[index]
            )
            guard seed.polarity != 0 else { continue }

            var queue = [index]
            visited[index] = true
            var queueIndex = 0
            var count = 0
            var peakDelta = 0
            var minX = width
            var maxX = 0
            var minY = height
            var maxY = 0

            while queueIndex < queue.count {
                let currentIndex = queue[queueIndex]
                queueIndex += 1
                let x = currentIndex % width
                let y = currentIndex / width
                let px = signalPolarityAndDelta(
                    ref: reference.values[currentIndex],
                    cur: current.values[currentIndex]
                )
                if px.delta > peakDelta { peakDelta = px.delta }
                count += 1
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)

                for neighbor in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                where neighbor.0 >= 0 && neighbor.0 < width && neighbor.1 >= 0 && neighbor.1 < height {
                    let neighborIndex = neighbor.1 * width + neighbor.0
                    if !visited[neighborIndex] {
                        let nb = signalPolarityAndDelta(
                            ref: reference.values[neighborIndex],
                            cur: current.values[neighborIndex]
                        )
                        if nb.polarity == seed.polarity {
                            visited[neighborIndex] = true
                            queue.append(neighborIndex)
                        }
                    }
                }
            }

            let compCols = maxX - minX + 1
            let compRows = maxY - minY + 1
            let maxPixelsForPolarity = seed.polarity > 0 ? maximumComponentPixels : 56
            let maxColsForPolarity = seed.polarity > 0 ? max(6, width / 4) : 8
            let maxRowsForPolarity = seed.polarity > 0 ? max(10, height / 3) : 14
            guard count >= minimumComponentPixels,
                  count <= maxPixelsForPolarity,
                  compCols <= maxColsForPolarity,
                  compRows <= maxRowsForPolarity else {
                continue
            }

            let paddingX = searchRect.width * 0.02
            let paddingY = searchRect.height * 0.02
            let candidateRect = CGRect(
                x: searchRect.minX + CGFloat(minX) / CGFloat(width) * searchRect.width - paddingX,
                y: searchRect.maxY - CGFloat(maxY + 1) / CGFloat(height) * searchRect.height - paddingY,
                width: CGFloat(compCols) / CGFloat(width) * searchRect.width + paddingX * 2,
                height: CGFloat(compRows) / CGFloat(height) * searchRect.height + paddingY * 2
            ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

            if let origin = originVisionPoint {
                let dyUp = candidateRect.midY - origin.y
                let dxAbs = abs(candidateRect.midX - origin.x)
                guard dyUp >= 0.055,
                      dyUp <= 0.46,
                      dxAbs <= max(0.032, dyUp * 0.28) else {
                    continue
                }
            }

            let score = Float(peakDelta) * 1.5 + Float(min(count, 32))
            if bestComponent == nil || score > bestComponent!.score {
                bestComponent = (score, candidateRect)
            }
        }

        return bestComponent?.rect
    }

    private static func buildInitialShotSamples(
        startPt: CGPoint,
        filterRate: CGFloat,
        recentSamples: [TimedPoint],
        terminalPoint: CGPoint,
        terminalPts: CMTime,
        lastStationaryPts: CMTime,
        lastOriginIntactPts: CMTime,
        estimatedStep: CMTime,
        firstTimestamp: Double?
    ) -> (samples: [TimedPoint], shotTime: Double) {
        var acceptedFlightSamples: [TimedPoint] = []
        var firstAcceptedOriginalIndex: Int? = nil
        var lastRawPt = startPt

        for (idx, sample) in recentSamples.enumerated() {
            let pt = sample.point
            let dy = lastRawPt.y - pt.y
            let dx = abs(pt.x - lastRawPt.x)
            if dy > 0.002 && pt.y >= terminalPoint.y && dx < dy * 5.0 {
                if firstAcceptedOriginalIndex == nil {
                    firstAcceptedOriginalIndex = idx
                }
                let filtered = CGPoint(
                    x: startPt.x + (pt.x - startPt.x) * filterRate,
                    y: pt.y
                )
                acceptedFlightSamples.append(
                    TimedPoint(point: filtered, presentationTime: sample.presentationTime)
                )
                lastRawPt = pt
            }
        }

        if terminalPts.isValid {
            let finalDy = lastRawPt.y - terminalPoint.y
            let finalDx = abs(terminalPoint.x - lastRawPt.x)
            if finalDy > 0.002 && finalDx < finalDy * 5.0 {
                let filtered = CGPoint(
                    x: startPt.x + (terminalPoint.x - startPt.x) * filterRate,
                    y: terminalPoint.y
                )
                acceptedFlightSamples.append(
                    TimedPoint(point: filtered, presentationTime: terminalPts)
                )
            }
        }

        let firstFlightPts =
            acceptedFlightSamples.first?.presentationTime ??
            (terminalPts.isValid ? terminalPts : .zero)

        var startSamplePts: CMTime? = nil
        if let firstIdx = firstAcceptedOriginalIndex, firstIdx > 0 {
            let prevPts = recentSamples[firstIdx - 1].presentationTime
            let dt = CMTimeGetSeconds(CMTimeSubtract(firstFlightPts, prevPts))
            if dt >= 0.001 && dt <= 0.12 {
                startSamplePts = prevPts
            }
        }
        if startSamplePts == nil, lastStationaryPts.isValid {
            let dt = CMTimeGetSeconds(CMTimeSubtract(firstFlightPts, lastStationaryPts))
            if dt >= 0.001 && dt <= 0.12 {
                startSamplePts = lastStationaryPts
            }
        }
        if startSamplePts == nil, lastOriginIntactPts.isValid {
            let dt = CMTimeGetSeconds(CMTimeSubtract(firstFlightPts, lastOriginIntactPts))
            if dt >= 0.001 && dt <= 0.20 {
                startSamplePts = lastOriginIntactPts
            }
        }
        let resolvedStartPts = startSamplePts ?? CMTimeSubtract(firstFlightPts, estimatedStep)

        var allSamples: [TimedPoint] = [
            TimedPoint(point: startPt, presentationTime: resolvedStartPts)
        ]
        allSamples.append(contentsOf: acceptedFlightSamples)

        let startSecs = CMTimeGetSeconds(resolvedStartPts)
        let baseSecs = firstTimestamp ?? startSecs
        let resolvedShotTime = max(0.0, startSecs - baseSecs)
        return (allSamples, resolvedShotTime)
    }

    func analyze(
        _ input: Input,
        handlers: ProgressHandlers = .init()
    ) async throws -> Output {
        let startWallTime = CACurrentMediaTime()
        var diagnosticLogs: [String] = []
        diagnosticLogs.reserveCapacity(128)

        func emitLog(_ message: String) {
            diagnosticLogs.append(message)
            AppLogger.debug(message, category: .vision)
        }

        let initialPoint = CGPoint(
            x: min(max(input.startPointNormalized.x, 0.0), 1.0),
            y: min(max(input.startPointNormalized.y, 0.0), 1.0)
        )

        let asset = AVURLAsset(url: input.videoURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw AnalysisError.missingVideoTrack
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let rawNominalFPS = Double(try await videoTrack.load(.nominalFrameRate))
        let effectiveNominalFPS = rawNominalFPS > 1.0 ? rawNominalFPS : 30.0
        let estimatedFrameStep = CMTime(
            seconds: 1.0 / effectiveNominalFPS,
            preferredTimescale: 600
        )
        let videoOrientation = Self.cgImageOrientation(from: preferredTransform)
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let orientedSize = CGSize(
            width: abs(transformedRect.width),
            height: abs(transformedRect.height)
        )

        if let onMetadataLoaded = handlers.onMetadataLoaded {
            await onMetadataLoaded(effectiveNominalFPS, orientedSize)
        }

        let boxWidth: CGFloat = orientedSize.height > orientedSize.width ? 0.06 : 0.05
        let boxHeight: CGFloat = orientedSize.height > orientedSize.width
            ? boxWidth * (orientedSize.width / max(orientedSize.height, 1.0))
            : 0.05
        let rawVisionBBox = CGRect(
            x: initialPoint.x - boxWidth / 2,
            y: (1.0 - initialPoint.y) - boxHeight / 2,
            width: boxWidth,
            height: boxHeight
        )
        let visionBBox = rawVisionBBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        var currentObservation: VNDetectedObjectObservation? = VNDetectedObjectObservation(boundingBox: visionBBox)
        var sequenceHandler = VNSequenceRequestHandler()
        let maximumBallBoxWidth = visionBBox.width * 2.5
        let maximumBallBoxHeight = max(visionBBox.height * 2.5, 0.125)
        let originVisionPt = CGPoint(x: initialPoint.x, y: 1.0 - initialPoint.y)
        let orientedAspect = orientedSize.width / max(orientedSize.height, 1.0)
        let coreSpanX: CGFloat = orientedSize.width >= orientedSize.height
            ? 0.042
            : (0.042 / max(orientedAspect, 0.25))
        let coreSpanY: CGFloat = orientedSize.width >= orientedSize.height
            ? (0.042 * orientedAspect)
            : 0.042
        let ballCoreMonitorRect = CGRect(
            x: originVisionPt.x - coreSpanX / 2,
            y: originVisionPt.y - coreSpanY / 2,
            width: coreSpanX,
            height: coreSpanY
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        let flightSearchBox = CGRect(
            x: visionBBox.midX - 0.12,
            y: visionBBox.maxY + 0.04,
            width: 0.24,
            height: 0.56
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
        reader.add(trackOutput)
        guard reader.startReading() else {
            throw AnalysisError.readerStartFailed(String(describing: reader.error))
        }

        let flightCoreMLRequest = GolfBallDetectorService.shared.makeReusableRequest()

        emitLog(
            "================== 動画解析開始 (club: \(input.club), orientation: \(videoOrientation.rawValue), fps: \(String(format: "%.1f", effectiveNominalFPS))) =================="
        )

        var loopPhase: InternalLoopPhase = .armed
        var trajectory: [TimedPoint] = []
        var resolvedShotTime: Double = 0.0
        var detectionRoute: String? = nil

        var trackingFrameCount = 0
        var debugFrameCount = 0
        var firstTimestamp: Double? = nil
        var invalidTrackingFrames = 0
        var postImpactValidPointCount = 0
        var shouldFinishPostImpactTracking = false

        let maxInvalidTrackingFrames = 3
        let maxPostImpactTrackingFrames = 6
        let requiredPostImpactValidPoints = 3

        var lastCenter = initialPoint
        var lastCenterPts = CMTime.invalid
        var lastStationaryAtStartPts = CMTime.invalid
        var lastOriginIntactPts = CMTime.invalid
        var recentSamples: [TimedPoint] = []

        var initialVisionBBox: CGRect? = nil
        var initialBallColor: (r: Float, g: Float, b: Float)? = nil
        var previousTrackerColor: (r: Float, g: Float, b: Float)? = nil
        var recentOriginColorDiffs: [Float] = []

        var consecutiveOriginChangedFrames = 0
        var consecutiveUpwardMoveFrames = 0
        var consecutiveFrozenAwayFrames = 0
        var consecutiveImpactDisappearFrames = 0

        var originChangeStartedAt: Double?
        var frozenAwayStartedAt: Double?
        var launchCandidateStartedAt: Double?

        let requiredOriginChangedFrames = 3
        let requiredUpwardMoveFrames = 3
        let analysisFrameInterval = CMTime(value: 1, timescale: 30)
        let requiredOriginChangeDuration = 0.06
        let maximumLaunchCandidateAge = 0.25
        let requiredFrozenAwayDuration = 0.10
        let impactBurstDuration = CMTime(value: 3, timescale: 10)

        var lastVisionTimestamp = CMTime.invalid
        var burstGate = ImpactBurstGate()
        var ballCoreMonitor = BallCoreMonitor()
        var baselineVisionConfidence: VNConfidence = 0.78
        var isFlightSearchActive = false
        var flightReferenceFrame: LumaFrame?
        var rollingPreImpactFrames: [LumaFrame] = []
        var flightRefUpdateCounter = 0
        var postVanishFlightSamples: [TimedPoint] = []
        var flightCandidateBox: CGRect?
        var pendingFlightCandidate: (box: CGRect, timestamp: CMTime)?
        var lastCoreMLDiagnosticTimestamp = CMTime.invalid

        while reader.status == .reading {
            guard !Task.isCancelled else {
                reader.cancelReading()
                break
            }

            var observationResult: VNDetectedObjectObservation? = nil
            var currentPts: CMTime? = nil
            var isBufferValid = false
            var shouldProcessFrame = false
            var originColorDiff: Float = 0.0
            var trackerColorDiff: Float = 0.0
            var hasTrackerColorSample = false
            var latestBallCoreEval: BallCoreEvaluation? = nil
            var confirmedFlightPair: (first: TimedPoint, second: TimedPoint, source: String)? = nil
            var frameLogs: [String] = []

            autoreleasepool {
                if let sampleBuffer = trackOutput.copyNextSampleBuffer() {
                    isBufferValid = true
                    currentPts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    let isCoreVanishBurst =
                        ballCoreMonitor.consecutiveMissingFrames > 0 &&
                        ballCoreMonitor.consecutiveMissingFrames <= 12
                    let activeThermalState = ProcessInfo.processInfo.thermalState
                    let effectiveAnalysisInterval: CMTime = {
                        switch activeThermalState {
                        case .serious: return CMTime(value: 1, timescale: 15)
                        case .critical: return CMTime(value: 1, timescale: 10)
                        default: return analysisFrameInterval
                        }
                    }()
                    if let presentationTime = currentPts,
                       isCoreVanishBurst ||
                       burstGate.isBurstActive(at: presentationTime) ||
                       lastVisionTimestamp == .invalid ||
                       CMTimeCompare(
                           CMTimeSubtract(presentationTime, lastVisionTimestamp),
                           effectiveAnalysisInterval
                       ) >= 0 {
                        shouldProcessFrame = true
                        lastVisionTimestamp = presentationTime
                    }

                    if shouldProcessFrame,
                       let presentationTime = currentPts,
                       let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                        if let coreGrid = Self.makeBallCoreGrid(
                            from: pixelBuffer,
                            in: ballCoreMonitorRect,
                            orientation: videoOrientation
                        ) {
                            let eval = ballCoreMonitor.evaluate(grid: coreGrid, at: presentationTime)
                            latestBallCoreEval = eval

                            if eval.didJustVanish {
                                isFlightSearchActive = true
                                flightCandidateBox = nil
                                pendingFlightCandidate = nil
                                postVanishFlightSamples.removeAll()
                                let relSec = CMTimeGetSeconds(presentationTime) -
                                    (firstTimestamp ?? CMTimeGetSeconds(presentationTime))
                                frameLogs.append(
                                    "💥 BALL CORE VANISHED time:\(relSec) coreDiff:\(eval.minCoreDiff) ringDiff:\(eval.trimmedRingDiff) threshold:\(eval.coreGoneThreshold)"
                                )
                            } else if !eval.isCoreMissingNow {
                                postVanishFlightSamples.removeAll()
                            }
                        }

                        if !(latestBallCoreEval?.isCoreMissingNow ?? false) {
                            flightRefUpdateCounter += 1
                            if flightReferenceFrame == nil || flightRefUpdateCounter.isMultiple(of: 3) {
                                if let freshLuma = Self.makeLumaFrame(
                                    from: pixelBuffer,
                                    in: flightSearchBox,
                                    orientation: videoOrientation,
                                    width: 112,
                                    height: 192
                                ) {
                                    rollingPreImpactFrames.append(freshLuma)
                                    if rollingPreImpactFrames.count > 3 {
                                        rollingPreImpactFrames.removeFirst()
                                    }
                                    flightReferenceFrame = rollingPreImpactFrames.first
                                }
                            }
                        }

                        if let obs = currentObservation {
                            let request = VNTrackObjectRequest(detectedObjectObservation: obs)
                            request.trackingLevel = .accurate
                            do {
                                try sequenceHandler.perform(
                                    [request],
                                    on: pixelBuffer,
                                    orientation: videoOrientation
                                )
                                observationResult = request.results?.first as? VNDetectedObjectObservation
                            } catch {
                                frameLogs.append("❌ Vision tracking error: \(error)")
                                observationResult = nil
                            }
                        }

                        if initialVisionBBox == nil {
                            initialVisionBBox = visionBBox
                            initialBallColor = Self.getAverageColor(
                                from: pixelBuffer,
                                in: visionBBox,
                                orientation: videoOrientation
                            )
                        }
                        if let initBox = initialVisionBBox, let refColor = initialBallColor {
                            if let currOriginColor = Self.getAverageColor(
                                from: pixelBuffer,
                                in: initBox,
                                orientation: videoOrientation
                            ) {
                                originColorDiff = Self.calculateColorDifference(
                                    color1: currOriginColor,
                                    color2: refColor
                                )
                                if originColorDiff < 0.010 && !(latestBallCoreEval?.isCoreMissingNow ?? false) {
                                    lastOriginIntactPts = presentationTime
                                }
                            }
                        }
                        if let result = observationResult {
                            if !(latestBallCoreEval?.isCoreMissingNow ?? false),
                               result.confidence >= 0.45 {
                                baselineVisionConfidence =
                                    baselineVisionConfidence * 0.88 + result.confidence * 0.12
                            }
                            if let currTrackerColor = Self.getAverageColor(
                                from: pixelBuffer,
                                in: result.boundingBox,
                                orientation: videoOrientation
                            ) {
                                if let prevColor = previousTrackerColor {
                                    trackerColorDiff = Self.calculateColorDifference(
                                        color1: currTrackerColor,
                                        color2: prevColor
                                    )
                                    hasTrackerColorSample = true
                                }
                                previousTrackerColor = currTrackerColor
                            }
                        }

                        let effectiveOriginDiffForBurst = max(
                            originColorDiff,
                            (latestBallCoreEval?.isCoreMissingNow ?? false) ? 0.025 : 0.0
                        )
                        if burstGate.evaluate(
                            at: presentationTime,
                            duration: impactBurstDuration,
                            originColorDiff: effectiveOriginDiffForBurst,
                            trackerColorDiff: trackerColorDiff,
                            hasTrackerColorSample: hasTrackerColorSample
                        ) {
                            isFlightSearchActive = true
                            flightCandidateBox = nil
                            pendingFlightCandidate = nil
                        }

                        let isCoreSearchWindowActive =
                            (latestBallCoreEval?.isCoreMissingNow ?? false) &&
                            ballCoreMonitor.consecutiveMissingFrames <= 10
                        let isImpactBurstActive =
                            burstGate.isBurstActive(at: presentationTime) ||
                            isCoreSearchWindowActive

                        var proposedFlightCandidate: (
                            box: CGRect,
                            source: String,
                            confidence: VNConfidence?
                        )?

                        if isImpactBurstActive,
                           (isFlightSearchActive || isCoreSearchWindowActive),
                           flightCandidateBox == nil {
                            let coreMLDetection = Self.detectFlightBall(
                                in: pixelBuffer,
                                request: flightCoreMLRequest,
                                orientation: videoOrientation,
                                searchBox: flightSearchBox
                            )

                            if lastCoreMLDiagnosticTimestamp == .invalid ||
                                CMTimeCompare(
                                    CMTimeSubtract(presentationTime, lastCoreMLDiagnosticTimestamp),
                                    CMTime(value: 1, timescale: 10)
                                ) >= 0 {
                                frameLogs.append(contentsOf: coreMLDetection.diagnostics)
                                lastCoreMLDiagnosticTimestamp = presentationTime
                            }

                            if let coreMLCandidate = coreMLDetection.candidate {
                                proposedFlightCandidate = (
                                    coreMLCandidate.box,
                                    "CORE ML",
                                    coreMLCandidate.confidence
                                )
                            } else if let reference = flightReferenceFrame,
                                      let current = Self.makeLumaFrame(
                                          from: pixelBuffer,
                                          in: flightSearchBox,
                                          orientation: videoOrientation,
                                          width: 112,
                                          height: 192
                                      ),
                                      let motionCandidate = Self.movingBlob(
                                          comparedTo: reference,
                                          current: current,
                                          in: flightSearchBox,
                                          originVisionPoint: originVisionPt
                                      ) {
                                proposedFlightCandidate = (motionCandidate, "DIFF", nil)
                            }
                        }

                        if let candidate = proposedFlightCandidate {
                            if latestBallCoreEval?.isCoreMissingNow ?? false {
                                let candScreenPt = CGPoint(
                                    x: candidate.box.midX,
                                    y: 1.0 - candidate.box.midY
                                )
                                let dyUpFromOrigin = initialPoint.y - candScreenPt.y
                                let dxAbsFromOrigin = abs(candScreenPt.x - initialPoint.x)
                                let isWithinLaunchCorridor =
                                    dyUpFromOrigin >= 0.055 &&
                                    dyUpFromOrigin <= 0.46 &&
                                    dxAbsFromOrigin <= max(0.035, dyUpFromOrigin * 0.28)

                                if isWithinLaunchCorridor {
                                    if let lastFlight = postVanishFlightSamples.last {
                                        if lastFlight.point.y - candScreenPt.y >= 0.012 &&
                                           abs(candScreenPt.x - lastFlight.point.x) <= 0.06 {
                                            postVanishFlightSamples.append(
                                                TimedPoint(point: candScreenPt, presentationTime: presentationTime)
                                            )
                                        }
                                    } else {
                                        postVanishFlightSamples.append(
                                            TimedPoint(point: candScreenPt, presentationTime: presentationTime)
                                        )
                                    }
                                }
                            }

                            let hasValidatedUpwardMotion: Bool
                            if let pending = pendingFlightCandidate {
                                let verticalProgress = candidate.box.midY - pending.box.midY
                                let horizontalMovement = abs(candidate.box.midX - pending.box.midX)
                                let elapsedTime = CMTimeGetSeconds(
                                    CMTimeSubtract(presentationTime, pending.timestamp)
                                )
                                hasValidatedUpwardMotion =
                                    verticalProgress >= 0.008 &&
                                    verticalProgress <= 0.30 &&
                                    horizontalMovement <= max(0.04, verticalProgress * 0.52) &&
                                    elapsedTime <= 0.15
                            } else {
                                hasValidatedUpwardMotion = false
                            }

                            if hasValidatedUpwardMotion, let pending = pendingFlightCandidate {
                                flightCandidateBox = candidate.box
                                currentObservation = VNDetectedObjectObservation(boundingBox: candidate.box)
                                sequenceHandler = VNSequenceRequestHandler()
                                previousTrackerColor = nil
                                burstGate.resetTrackerStability()
                                observationResult = nil
                                pendingFlightCandidate = nil

                                if latestBallCoreEval?.isCoreMissingNow ?? false {
                                    let filterRate: CGFloat = 0.35
                                    let rawP1 = CGPoint(x: pending.box.midX, y: 1.0 - pending.box.midY)
                                    let rawP2 = CGPoint(x: candidate.box.midX, y: 1.0 - candidate.box.midY)
                                    let p1 = CGPoint(
                                        x: initialPoint.x + (rawP1.x - initialPoint.x) * filterRate,
                                        y: rawP1.y
                                    )
                                    let p2 = CGPoint(
                                        x: initialPoint.x + (rawP2.x - initialPoint.x) * filterRate,
                                        y: rawP2.y
                                    )
                                    confirmedFlightPair = (
                                        first: TimedPoint(point: p1, presentationTime: pending.timestamp),
                                        second: TimedPoint(point: p2, presentationTime: presentationTime),
                                        source: candidate.source
                                    )
                                }

                                frameLogs.append(
                                    "🔎 FLIGHT \(candidate.source) CONFIRMED x:\(candidate.box.midX) y:\(candidate.box.midY) w:\(candidate.box.width) h:\(candidate.box.height) confidence:\(candidate.confidence ?? 0)"
                                )
                            } else {
                                pendingFlightCandidate = (box: candidate.box, timestamp: presentationTime)
                                frameLogs.append(
                                    "🔎 FLIGHT \(candidate.source) PENDING x:\(candidate.box.midX) y:\(candidate.box.midY) confidence:\(candidate.confidence ?? 0)"
                                )
                            }
                        } else if !isImpactBurstActive {
                            pendingFlightCandidate = nil
                        }

                        if let result = observationResult,
                           (result.boundingBox.width > maximumBallBoxWidth ||
                            result.boundingBox.height > maximumBallBoxHeight) {
                            observationResult = nil
                            currentObservation = VNDetectedObjectObservation(
                                boundingBox: isImpactBurstActive ? flightSearchBox : visionBBox
                            )
                            sequenceHandler = VNSequenceRequestHandler()
                            previousTrackerColor = nil
                            burstGate.resetTrackerStability()
                            isFlightSearchActive = isImpactBurstActive
                            flightCandidateBox = nil

                            if !isImpactBurstActive {
                                pendingFlightCandidate = nil
                                consecutiveOriginChangedFrames = 0
                                consecutiveUpwardMoveFrames = 0
                                consecutiveFrozenAwayFrames = 0
                                consecutiveImpactDisappearFrames = 0
                                originChangeStartedAt = nil
                                frozenAwayStartedAt = nil
                                launchCandidateStartedAt = nil
                            }
                        } else if let result = observationResult {
                            let visionMovedClearlyUp = (result.boundingBox.midY - visionBBox.midY) > 0.04
                            if !isCoreSearchWindowActive || visionMovedClearlyUp {
                                isFlightSearchActive = false
                                flightCandidateBox = nil
                                pendingFlightCandidate = nil
                            }
                        }
                    }
                }
            }

            for logLine in frameLogs {
                emitLog(logLine)
            }

            if !isBufferValid { break }
            guard shouldProcessFrame else { continue }
            guard let pts = currentPts else { continue }

            debugFrameCount += 1
            let currentSecs = CMTimeGetSeconds(pts)
            if firstTimestamp == nil { firstTimestamp = currentSecs }
            let relativeTime = currentSecs - (firstTimestamp ?? currentSecs)

            if debugFrameCount % 30 == 0 {
                emitLog(
                    "🎞 FRAME CHECK frame:\(debugFrameCount) time:\(currentSecs) readerStatus:\(reader.status.rawValue) hasObs:\(currentObservation != nil) hasRes:\(observationResult != nil)"
                )
            }

            if let shouldContinue = handlers.shouldContinue {
                let allowed = await shouldContinue()
                if !allowed {
                    emitLog("🛑 VIDEO LOOP STOPPED BY HANDLER frame:\(debugFrameCount) time:\(relativeTime)")
                    reader.cancelReading()
                    break
                }
            }

            if debugFrameCount % 10 == 0 {
                if let result = observationResult {
                    let center = CGPoint(x: result.boundingBox.midX, y: 1.0 - result.boundingBox.midY)
                    emitLog(
                        "🔎 VISION RESULT frame:\(debugFrameCount) time:\(relativeTime) conf:\(result.confidence) cx:\(center.x) cy:\(center.y) originDiff:\(originColorDiff) coreDiff:\(latestBallCoreEval?.minCoreDiff ?? 0) ringDiff:\(latestBallCoreEval?.trimmedRingDiff ?? 0)"
                    )
                } else {
                    emitLog(
                        "⚠️ VISION RESULT NIL frame:\(debugFrameCount) time:\(relativeTime) originDiff:\(originColorDiff) coreDiff:\(latestBallCoreEval?.minCoreDiff ?? 0) ringDiff:\(latestBallCoreEval?.trimmedRingDiff ?? 0)"
                    )
                }
            }

            if loopPhase == .armed, let flightPair = confirmedFlightPair {
                let rawImpactPts = ballCoreMonitor.lastIntactPts.isValid
                    ? ballCoreMonitor.lastIntactPts
                    : CMTimeSubtract(flightPair.first.presentationTime, estimatedFrameStep)
                let gapToFirstFlight = CMTimeGetSeconds(
                    CMTimeSubtract(flightPair.first.presentationTime, rawImpactPts)
                )
                let impactPts = (gapToFirstFlight > 0.003 && gapToFirstFlight <= 0.14)
                    ? rawImpactPts
                    : CMTimeSubtract(flightPair.first.presentationTime, estimatedFrameStep)
                let baseSecs = firstTimestamp ?? CMTimeGetSeconds(pts)
                let shotTime = max(0.0, CMTimeGetSeconds(impactPts) - baseSecs)

                emitLog(
                    "🚨 SHOT ROUTE: imported-flight-confirmed (\(flightPair.source)) time:\(relativeTime) shotTime:\(shotTime) p1:(\(flightPair.first.point.x),\(flightPair.first.point.y)) p2:(\(flightPair.second.point.x),\(flightPair.second.point.y))"
                )

                let initialSamples = [
                    TimedPoint(point: initialPoint, presentationTime: impactPts),
                    flightPair.first,
                    flightPair.second
                ]
                loopPhase = .shotTracking
                trajectory = initialSamples
                resolvedShotTime = shotTime
                detectionRoute = "imported-flight-confirmed(\(flightPair.source))"

                if let onShotDetected = handlers.onShotDetected {
                    await onShotDetected(initialSamples, shotTime)
                }

                trackingFrameCount = 2
                postImpactValidPointCount = 2
                invalidTrackingFrames = 0
                shouldFinishPostImpactTracking = false
                lastCenter = flightPair.second.point
                lastCenterPts = flightPair.second.presentationTime
                continue
            }

            if loopPhase == .armed,
               let coreEval = latestBallCoreEval,
               coreEval.isConfirmedDisappearance {
                let visionCorroboratesDisappearance: Bool
                if let result = observationResult {
                    let vCenter = CGPoint(x: result.boundingBox.midX, y: 1.0 - result.boundingBox.midY)
                    let vMove = hypot(vCenter.x - lastCenter.x, vCenter.y - lastCenter.y)
                    let vDist = hypot(vCenter.x - initialPoint.x, vCenter.y - initialPoint.y)
                    let confDropped = result.confidence < max(0.68, baselineVisionConfidence * 0.86)
                    let frozenNearTee = vDist <= 0.045 && vMove < 0.0025
                    visionCorroboratesDisappearance = confDropped || frozenNearTee
                } else {
                    visionCorroboratesDisappearance = true
                }

                if visionCorroboratesDisappearance {
                    let impactPts = ballCoreMonitor.lastIntactPts.isValid
                        ? ballCoreMonitor.lastIntactPts
                        : CMTimeSubtract(pts, CMTimeMultiply(estimatedFrameStep, multiplier: 6))
                    let baseSecs = firstTimestamp ?? CMTimeGetSeconds(pts)
                    let shotTime = max(0.0, CMTimeGetSeconds(impactPts) - baseSecs)
                    let filterRate: CGFloat = 0.35
                    let usableRising: [TimedPoint] = postVanishFlightSamples.compactMap { sample in
                        let dyUp = initialPoint.y - sample.point.y
                        let dx = sample.point.x - initialPoint.x
                        guard dyUp >= 0.05,
                              dyUp <= 0.46,
                              abs(dx) <= max(0.035, dyUp * 0.32) else {
                            return nil
                        }
                        return TimedPoint(
                            point: CGPoint(x: initialPoint.x + dx * filterRate, y: sample.point.y),
                            presentationTime: sample.presentationTime
                        )
                    }

                    let resolvedSamples: [TimedPoint]
                    if !usableRising.isEmpty {
                        let firstAirbornePts = usableRising[0].presentationTime
                        let gapSecs = CMTimeGetSeconds(CMTimeSubtract(firstAirbornePts, impactPts))
                        let calibratedImpactPts = (gapSecs > 0.003 && gapSecs <= 0.14)
                            ? impactPts
                            : CMTimeSubtract(firstAirbornePts, estimatedFrameStep)
                        resolvedSamples =
                            [TimedPoint(point: initialPoint, presentationTime: calibratedImpactPts)] +
                            Array(usableRising.prefix(3))
                    } else {
                        let syntheticPt = CGPoint(
                            x: initialPoint.x,
                            y: max(0.05, initialPoint.y - 0.055)
                        )
                        let nextPts = CMTimeAdd(impactPts, estimatedFrameStep)
                        resolvedSamples = [
                            TimedPoint(point: initialPoint, presentationTime: impactPts),
                            TimedPoint(point: syntheticPt, presentationTime: nextPts, isSynthetic: true)
                        ]
                    }

                    emitLog(
                        "🚨 SHOT ROUTE: imported-ball-disappear time:\(relativeTime) shotTime:\(shotTime) coreDiff:\(coreEval.minCoreDiff) ringDiff:\(coreEval.trimmedRingDiff) capturedFlightPoints:\(postVanishFlightSamples.count)"
                    )

                    loopPhase = .shotTracking
                    trajectory = resolvedSamples
                    resolvedShotTime = shotTime
                    detectionRoute = "imported-ball-disappear"

                    if let onShotDetected = handlers.onShotDetected {
                        await onShotDetected(resolvedSamples, shotTime)
                    }

                    shouldFinishPostImpactTracking = true
                    currentObservation = nil
                    break
                }
            }

            if let result = observationResult, result.confidence > 0.15 {
                let center = CGPoint(x: result.boundingBox.midX, y: 1.0 - result.boundingBox.midY)
                var shouldResetTracker = false

                if debugFrameCount.isMultiple(of: 2),
                   let onDebugBoundingBox = handlers.onDebugBoundingBox {
                    let debugRect = CGRect(
                        x: center.x - result.boundingBox.width / 2,
                        y: center.y - result.boundingBox.height / 2,
                        width: result.boundingBox.width,
                        height: result.boundingBox.height
                    )
                    await onDebugBoundingBox(debugRect)
                }

                if loopPhase == .armed {
                    let startPt = initialPoint
                    let dyFromStart = startPt.y - center.y
                    let dyFromLast = center.y - lastCenter.y
                    let dyUpwardFromLast = lastCenter.y - center.y
                    let dxFromStart = center.x - startPt.x

                    if originColorDiff >= 0.010 {
                        if originChangeStartedAt == nil { originChangeStartedAt = relativeTime }
                    } else {
                        originChangeStartedAt = nil
                    }

                    let isVerticalLaunchCandidate =
                        dyFromStart >= 0.024 && abs(dxFromStart) < max(dyFromStart * 2.5, 0.03)

                    if isVerticalLaunchCandidate {
                        if launchCandidateStartedAt == nil { launchCandidateStartedAt = relativeTime }
                    } else if let startedAt = launchCandidateStartedAt,
                              relativeTime - startedAt > maximumLaunchCandidateAge {
                        launchCandidateStartedAt = nil
                    }

                    let hasPendingLaunchCandidate: Bool = {
                        guard let launchCandidateStartedAt else { return false }
                        return relativeTime - launchCandidateStartedAt <= maximumLaunchCandidateAge
                    }()

                    let movementFromLast = hypot(center.x - lastCenter.x, center.y - lastCenter.y)
                    let distanceFromStart = hypot(center.x - startPt.x, center.y - startPt.y)
                    if distanceFromStart < 0.008 {
                        lastStationaryAtStartPts = pts
                    }

                    if distanceFromStart > 0.025 && movementFromLast < 0.001 {
                        consecutiveFrozenAwayFrames += 1
                        if frozenAwayStartedAt == nil { frozenAwayStartedAt = relativeTime }
                    } else {
                        consecutiveFrozenAwayFrames = 0
                        frozenAwayStartedAt = nil
                    }

                    let isTrackerFrozenAwayFromStart =
                        !hasPendingLaunchCandidate &&
                        (frozenAwayStartedAt.map { relativeTime - $0 >= requiredFrozenAwayDuration } ?? false)

                    if isTrackerFrozenAwayFromStart {
                        emitLog(
                            "♻️ TRACKER RESET: frozen away from start time:\(relativeTime) frozenFrames:\(consecutiveFrozenAwayFrames) dist:\(distanceFromStart)"
                        )
                        shouldResetTracker = true
                    }

                    let isTrackerFrozenNearStart = distanceFromStart <= 0.025 && movementFromLast < 0.001
                    let hasStrongOriginChange = originColorDiff >= 0.015
                    if isTrackerFrozenNearStart && hasStrongOriginChange {
                        consecutiveImpactDisappearFrames += 1
                    } else {
                        consecutiveImpactDisappearFrames = 0
                    }

                    if hasStrongOriginChange || consecutiveImpactDisappearFrames > 0 {
                        emitLog(
                            "💥 IMPACT DISAPPEAR CANDIDATE time:\(relativeTime) originDiff:\(originColorDiff) impactFrames:\(consecutiveImpactDisappearFrames)"
                        )
                    }

                    if originColorDiff >= 0.010 {
                        consecutiveOriginChangedFrames += 1
                    } else {
                        consecutiveOriginChangedFrames = 0
                    }

                    if dyUpwardFromLast >= 0.003 {
                        consecutiveUpwardMoveFrames += 1
                    } else {
                        consecutiveUpwardMoveFrames = 0
                    }

                    recentOriginColorDiffs.append(originColorDiff)
                    if recentOriginColorDiffs.count > 5 { recentOriginColorDiffs.removeFirst() }

                    let isAnomalyMove = dyFromStart < -0.015 || abs(center.x - startPt.x) > 0.15 || dyFromLast > 0.02
                    let isColorChanged = trackerColorDiff > 0.08

                    if isAnomalyMove || isColorChanged {
                        let dyFromStartAtLast = startPt.y - lastCenter.y
                        var stationaryFramesAtLastCenter = 0
                        for sample in recentSamples.reversed() {
                            let pt = sample.point
                            if hypot(pt.x - lastCenter.x, pt.y - lastCenter.y) < 0.005 {
                                stationaryFramesAtLastCenter += 1
                            } else {
                                break
                            }
                        }
                        let distFromStartAtLast = hypot(lastCenter.x - startPt.x, startPt.y - lastCenter.y)
                        let isSuspiciousStationary = (distFromStartAtLast > 0.005) && (stationaryFramesAtLastCenter >= 5)
                        let hasEnoughUpwardDisplacement = dyFromStartAtLast >= 0.010
                        let horizontalMovementIsReasonable = abs(lastCenter.x - startPt.x) < 0.06
                        let originChangedContinuously = consecutiveOriginChangedFrames >= requiredOriginChangedFrames
                        let movedUpContinuously = consecutiveUpwardMoveFrames >= requiredUpwardMoveFrames
                        let hasUsableUpwardPoint = recentSamples.contains { sample in
                            let pt = sample.point
                            let upDist = startPt.y - pt.y
                            let hDist = abs(pt.x - startPt.x)
                            return upDist >= 0.008 && hDist < max(upDist * 3.0, 0.03)
                        }

                        emitLog(
                            "🧪 ANOMALY CANDIDATE time:\(relativeTime) anomaly:\(isAnomalyMove) color:\(isColorChanged) upDisp:\(hasEnoughUpwardDisplacement) originCont:\(originChangedContinuously) upCont:\(movedUpContinuously)"
                        )

                        if hasEnoughUpwardDisplacement &&
                           horizontalMovementIsReasonable &&
                           originChangedContinuously &&
                           movedUpContinuously &&
                           hasUsableUpwardPoint &&
                           !isSuspiciousStationary &&
                           !isTrackerFrozenAwayFromStart {
                            emitLog(
                                "🚨 SHOT ROUTE: imported-anomaly time:\(relativeTime) dyFromStartAtLast:\(dyFromStartAtLast) originDiff:\(originColorDiff)"
                            )

                            let initialShot = Self.buildInitialShotSamples(
                                startPt: startPt,
                                filterRate: 0.3,
                                recentSamples: recentSamples,
                                terminalPoint: lastCenter,
                                terminalPts: lastCenterPts,
                                lastStationaryPts: lastStationaryAtStartPts,
                                lastOriginIntactPts: lastOriginIntactPts,
                                estimatedStep: estimatedFrameStep,
                                firstTimestamp: firstTimestamp
                            )
                            loopPhase = .shotTracking
                            trajectory = initialShot.samples
                            resolvedShotTime = initialShot.shotTime
                            detectionRoute = "imported-anomaly"

                            if let onShotDetected = handlers.onShotDetected {
                                await onShotDetected(initialShot.samples, initialShot.shotTime)
                            }

                            trackingFrameCount = 0
                            invalidTrackingFrames = 0
                            postImpactValidPointCount = 0
                            shouldFinishPostImpactTracking = false
                            shouldResetTracker = false
                        } else {
                            let clearlyInvalidMovement = dyFromStart < -0.015 || abs(dxFromStart) > 0.15
                            shouldResetTracker = shouldResetTracker || clearlyInvalidMovement
                        }
                    } else {
                        recentSamples.append(TimedPoint(point: center, presentationTime: pts))
                        if recentSamples.count > 15 { recentSamples.removeFirst() }

                        if dyFromStart > 0.024 {
                            let isCurrentlyMovingUp = dyUpwardFromLast > 0.005
                            let isVerticalDominant = abs(dxFromStart) < dyFromStart * 2.5
                            var framesSinceMoved = 0
                            for sample in recentSamples.reversed() {
                                if (startPt.y - sample.point.y) > 0.01 {
                                    framesSinceMoved += 1
                                } else {
                                    break
                                }
                            }

                            let isBallMissing = originChangeStartedAt.map {
                                relativeTime - $0 >= requiredOriginChangeDuration
                            } ?? false
                            let hasRecentLaunchCandidate = hasPendingLaunchCandidate
                            let hasEnoughUpwardDisplacement = dyFromStart >= 0.024
                            let hasConsecutiveUpwardMovement =
                                consecutiveUpwardMoveFrames >= requiredUpwardMoveFrames

                            emitLog(
                                "🧪 NORMAL CANDIDATE time:\(relativeTime) missing:\(isBallMissing) launchCand:\(hasRecentLaunchCandidate) upDisp:\(hasEnoughUpwardDisplacement) upCont:\(hasConsecutiveUpwardMovement) moveUp:\(isCurrentlyMovingUp) framesSinceMoved:\(framesSinceMoved)"
                            )

                            if isBallMissing &&
                               hasRecentLaunchCandidate &&
                               hasEnoughUpwardDisplacement &&
                               hasConsecutiveUpwardMovement &&
                               isVerticalDominant &&
                               !isTrackerFrozenAwayFromStart {
                                emitLog(
                                    "🚨 SHOT ROUTE: imported-normal originFrames:\(consecutiveOriginChangedFrames) upwardFrames:\(consecutiveUpwardMoveFrames) dyFromStart:\(dyFromStart)"
                                )
                                let initialShot = Self.buildInitialShotSamples(
                                    startPt: startPt,
                                    filterRate: 0.3,
                                    recentSamples: recentSamples,
                                    terminalPoint: center,
                                    terminalPts: pts,
                                    lastStationaryPts: lastStationaryAtStartPts,
                                    lastOriginIntactPts: lastOriginIntactPts,
                                    estimatedStep: estimatedFrameStep,
                                    firstTimestamp: firstTimestamp
                                )
                                loopPhase = .shotTracking
                                trajectory = initialShot.samples
                                resolvedShotTime = initialShot.shotTime
                                detectionRoute = "imported-normal"

                                if let onShotDetected = handlers.onShotDetected {
                                    await onShotDetected(initialShot.samples, initialShot.shotTime)
                                }

                                trackingFrameCount = 0
                                invalidTrackingFrames = 0
                                postImpactValidPointCount = 0
                                shouldFinishPostImpactTracking = false
                                shouldResetTracker = false
                            } else {
                                let clearlyInvalidMovement = dyFromStart < -0.015 || abs(dxFromStart) > 0.15
                                shouldResetTracker = shouldResetTracker || clearlyInvalidMovement
                            }
                        }
                    }
                } else if loopPhase == .shotTracking {
                    trackingFrameCount += 1

                    let dxFromStart = center.x - initialPoint.x
                    let filteredCenter = CGPoint(
                        x: initialPoint.x + dxFromStart * 0.3,
                        y: center.y
                    )

                    var isValidTrackingPoint = true
                    if result.confidence < 0.20 { isValidTrackingPoint = false }
                    if trackerColorDiff > 0.16 { isValidTrackingPoint = false }

                    if let lastPt = trajectory.last?.point {
                        let deltaX = filteredCenter.x - lastPt.x
                        let deltaY = filteredCenter.y - lastPt.y
                        let horizontalMove = abs(deltaX)
                        let verticalMove = abs(deltaY)
                        let totalMove = hypot(deltaX, deltaY)

                        let directionIsAcceptable = (trackingFrameCount <= 3) ? (deltaY < 0.002) : true
                        let moveIsLargeEnough = totalMove > 0.0015
                        let moveIsNotExcessive = totalMove < 0.10
                        let horizontalMoveIsReasonable =
                            horizontalMove < 0.05 || horizontalMove < max(verticalMove * 6.0, 0.015)

                        if !directionIsAcceptable || !moveIsLargeEnough || !moveIsNotExcessive || !horizontalMoveIsReasonable {
                            isValidTrackingPoint = false
                        }
                    }

                    var didAppendPostImpactPoint = false
                    if isValidTrackingPoint {
                        if let lastPt = trajectory.last?.point {
                            let distance = hypot(filteredCenter.x - lastPt.x, filteredCenter.y - lastPt.y)
                            if distance > 0.0015 {
                                let newTimed = TimedPoint(point: filteredCenter, presentationTime: pts)
                                trajectory.append(newTimed)
                                postImpactValidPointCount += 1
                                didAppendPostImpactPoint = true
                                emitLog(
                                    "✅ インパクト後の有効点 \(postImpactValidPointCount)/\(requiredPostImpactValidPoints) distance:\(distance)"
                                )
                                if let onAppend = handlers.onTrajectoryPointAppended {
                                    await onAppend(newTimed)
                                }
                            }
                        } else {
                            let newTimed = TimedPoint(point: filteredCenter, presentationTime: pts)
                            trajectory.append(newTimed)
                            postImpactValidPointCount += 1
                            didAppendPostImpactPoint = true
                            emitLog("✅ インパクト後の最初の有効点 \(postImpactValidPointCount)/\(requiredPostImpactValidPoints)")
                            if let onAppend = handlers.onTrajectoryPointAppended {
                                await onAppend(newTimed)
                            }
                        }
                    }

                    if didAppendPostImpactPoint {
                        invalidTrackingFrames = 0
                    } else {
                        invalidTrackingFrames += 1
                        emitLog(
                            "⚠️ インパクト後の無効点 \(invalidTrackingFrames)/\(maxInvalidTrackingFrames) confidence:\(result.confidence) colorDiff:\(trackerColorDiff)"
                        )
                    }

                    if trackingFrameCount >= maxPostImpactTrackingFrames ||
                       invalidTrackingFrames >= maxInvalidTrackingFrames ||
                       postImpactValidPointCount >= requiredPostImpactValidPoints {
                        emitLog(
                            "🏁 実測追跡を終了 frames:\(trackingFrameCount) validPoints:\(postImpactValidPointCount) invalid:\(invalidTrackingFrames)"
                        )
                        shouldFinishPostImpactTracking = true
                    }
                }

                if shouldResetTracker {
                    currentObservation = VNDetectedObjectObservation(boundingBox: visionBBox)
                    lastCenter = initialPoint
                    lastCenterPts = .invalid
                    lastStationaryAtStartPts = .invalid
                    recentSamples.removeAll()
                    sequenceHandler = VNSequenceRequestHandler()
                    previousTrackerColor = nil
                    burstGate.resetTrackerStability()
                    recentOriginColorDiffs.removeAll()
                    consecutiveOriginChangedFrames = 0
                    consecutiveUpwardMoveFrames = 0
                    consecutiveFrozenAwayFrames = 0
                    consecutiveImpactDisappearFrames = 0
                    originChangeStartedAt = nil
                    frozenAwayStartedAt = nil
                    launchCandidateStartedAt = nil
                } else {
                    if loopPhase == .shotTracking && shouldFinishPostImpactTracking {
                        currentObservation = nil
                    } else if loopPhase == .shotTracking, let shotObservation = observationResult {
                        let originalBox = shotObservation.boundingBox
                        let expandedWidth = min(originalBox.width + 0.04, 0.14)
                        let expandedHeight = min(originalBox.height + 0.04, 0.14)
                        let expandedBox = CGRect(
                            x: originalBox.midX - expandedWidth / 2,
                            y: originalBox.midY - expandedHeight / 2,
                            width: expandedWidth,
                            height: expandedHeight
                        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                        currentObservation = (expandedBox.width > 0 && expandedBox.height > 0)
                            ? VNDetectedObjectObservation(boundingBox: expandedBox)
                            : nil
                    } else if loopPhase == .armed {
                        if burstGate.isBurstActive(at: pts) {
                            let expandedBox = result.boundingBox
                                .insetBy(dx: -0.05, dy: -0.08)
                                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                            currentObservation = (expandedBox.width > 0 && expandedBox.height > 0)
                                ? VNDetectedObjectObservation(boundingBox: expandedBox)
                                : result
                        } else {
                            currentObservation = result
                        }
                    }
                    lastCenter = center
                    lastCenterPts = pts
                }
            } else {
                var isSavedByRescue = false
                if loopPhase == .armed {
                    let startPt = initialPoint
                    let dyFromStart = startPt.y - lastCenter.y

                    recentOriginColorDiffs.append(originColorDiff)
                    if recentOriginColorDiffs.count > 5 { recentOriginColorDiffs.removeFirst() }

                    if originColorDiff >= 0.010 {
                        consecutiveOriginChangedFrames += 1
                    } else {
                        consecutiveOriginChangedFrames = 0
                    }

                    var stationaryFramesAtLastCenter = 0
                    for sample in recentSamples.reversed() {
                        let pt = sample.point
                        if hypot(pt.x - lastCenter.x, pt.y - lastCenter.y) < 0.005 {
                            stationaryFramesAtLastCenter += 1
                        } else {
                            break
                        }
                    }
                    let distFromStart = hypot(lastCenter.x - startPt.x, startPt.y - lastCenter.y)
                    let isSuspiciousStationary = (distFromStart > 0.005) && (stationaryFramesAtLastCenter >= 5)
                    let hasClearlyMovedUp = dyFromStart >= 0.008
                    let horizontalMoveIsSmall = abs(lastCenter.x - startPt.x) < 0.06
                    let originChangedContinuously = consecutiveOriginChangedFrames >= requiredOriginChangedFrames
                    let movedUpContinuously = consecutiveUpwardMoveFrames >= requiredUpwardMoveFrames
                    let hasUsableFlightPoint = recentSamples.contains { sample in
                        let pt = sample.point
                        let upDist = startPt.y - pt.y
                        let hDist = abs(pt.x - startPt.x)
                        return upDist >= 0.008 && hDist < max(upDist * 3.0, 0.03)
                    }

                    if hasClearlyMovedUp &&
                       horizontalMoveIsSmall &&
                       originChangedContinuously &&
                       movedUpContinuously &&
                       hasUsableFlightPoint &&
                       !isSuspiciousStationary {
                        isSavedByRescue = true
                        emitLog(
                            "🚨 SHOT ROUTE: imported-rescue time:\(relativeTime) dyFromStart:\(dyFromStart) originDiff:\(originColorDiff)"
                        )

                        let initialShot = Self.buildInitialShotSamples(
                            startPt: startPt,
                            filterRate: 0.3,
                            recentSamples: recentSamples,
                            terminalPoint: lastCenter,
                            terminalPts: lastCenterPts,
                            lastStationaryPts: lastStationaryAtStartPts,
                            lastOriginIntactPts: lastOriginIntactPts,
                            estimatedStep: estimatedFrameStep,
                            firstTimestamp: firstTimestamp
                        )
                        loopPhase = .shotTracking
                        trajectory = initialShot.samples
                        resolvedShotTime = initialShot.shotTime
                        detectionRoute = "imported-rescue"

                        if let onShotDetected = handlers.onShotDetected {
                            await onShotDetected(initialShot.samples, initialShot.shotTime)
                        }
                    }
                }

                if isSavedByRescue {
                    trackingFrameCount = 0
                    invalidTrackingFrames = 0
                    postImpactValidPointCount = 0
                    shouldFinishPostImpactTracking = true
                    currentObservation = nil
                } else if loopPhase == .armed {
                    if isFlightSearchActive && burstGate.isBurstActive(at: pts) {
                        currentObservation = VNDetectedObjectObservation(
                            boundingBox: flightCandidateBox ?? flightSearchBox
                        )
                    } else {
                        currentObservation = VNDetectedObjectObservation(boundingBox: visionBBox)
                        lastCenter = initialPoint
                        lastCenterPts = .invalid
                        lastStationaryAtStartPts = .invalid
                        recentSamples.removeAll()
                        sequenceHandler = VNSequenceRequestHandler()
                        previousTrackerColor = nil
                        burstGate.resetTrackerStability()
                        recentOriginColorDiffs.removeAll()
                        consecutiveOriginChangedFrames = 0
                        consecutiveUpwardMoveFrames = 0
                        consecutiveFrozenAwayFrames = 0
                        consecutiveImpactDisappearFrames = 0
                    }
                } else if loopPhase == .shotTracking {
                    invalidTrackingFrames += 1
                    emitLog("⚠️ ショット後にVision結果なし \(invalidTrackingFrames)/\(maxInvalidTrackingFrames)")
                    if invalidTrackingFrames >= maxInvalidTrackingFrames {
                        shouldFinishPostImpactTracking = true
                        currentObservation = nil
                    } else if currentObservation == nil {
                        currentObservation = VNDetectedObjectObservation(boundingBox: visionBBox)
                    }
                }
            }

            if currentObservation == nil && loopPhase == .shotTracking {
                break
            }

            if input.interFrameYieldNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: input.interFrameYieldNanoseconds)
            }
        }

        let processingTimeSeconds = max(0.0, CACurrentMediaTime() - startWallTime)
        emitLog(
            "🏁 VIDEO LOOP ENDED readerStatus:\(reader.status.rawValue) processedFrames:\(debugFrameCount) detected:\(loopPhase == .shotTracking) duration:\(String(format: "%.3f", processingTimeSeconds))s"
        )

        return Output(
            trajectory: trajectory,
            isShotDetected: loopPhase == .shotTracking,
            diagnosticLogs: diagnosticLogs,
            processingTimeSeconds: processingTimeSeconds,
            shotTimeSeconds: resolvedShotTime,
            nominalFPS: effectiveNominalFPS,
            orientedVideoSize: orientedSize,
            detectionRoute: detectionRoute
        )
    }
}

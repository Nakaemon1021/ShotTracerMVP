//
//  VideoAnalyzer+BallCore.swift
//  ShotTracerMVP
//
//  ティー上のボールコア領域と周辺背景リングを監視し、素振り・パンと実インパクト消失を識別する。
//

import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO

nonisolated extension VideoAnalyzer {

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
        let config: AnalyzerConfig.BallCore
        private(set) var isInitialized: Bool = false
        private(set) var coreCenterX: Int = 22
        private(set) var coreCenterY: Int = 22
        private(set) var initialBallContrast: Float
        private var initialGrid: BallCoreGrid?
        private var cleanRingGrid: BallCoreGrid?
        private var baselineCoreDiff: Float
        private(set) var stablePresentFrames: Int = 0
        private var wasMissingPrevFrame: Bool = false
        private(set) var consecutiveMissingFrames: Int = 0
        private(set) var consecutiveMissingStationaryFrames: Int = 0
        private var transientRingTransitAllowance: Int = 0
        private(set) var lastIntactPts: CMTime = .invalid

        init(config: AnalyzerConfig.BallCore = .default) {
            self.config = config
            self.initialBallContrast = config.initialBallContrast
            self.baselineCoreDiff = config.initialBaselineCoreDiff
        }

        mutating func evaluate(
            grid: BallCoreGrid,
            at presentationTime: CMTime
        ) -> BallCoreEvaluation {
            let n = BallCoreGrid.size
            if !isInitialized {
                var bestCX = n / 2
                var bestCY = n / 2
                var bestScore: Float = -Float.infinity
                var bestContrast: Float = config.fallbackInitialContrast
                let margin = config.centerSearchMargin
                let ringOuter = config.ringOuterCheb
                let ringInner = config.ringInnerCheb

                for cy in margin...(n - margin - 1) {
                    for cx in margin...(n - margin - 1) {
                        let dist = hypot(Float(cx - n / 2), Float(cy - n / 2))
                        guard dist <= config.centerSearchMaxDistance else { continue }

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
                        for dy in -ringOuter...ringOuter {
                            for dx in -ringOuter...ringOuter {
                                let cheb = max(abs(dx), abs(dy))
                                guard cheb >= ringInner && cheb <= ringOuter else { continue }
                                let px = grid.pixel(x: cx + dx, y: cy + dy)
                                rR += px.r; rG += px.g; rB += px.b; rL += px.luma
                                rCount += 1
                            }
                        }
                        rR /= max(rCount, 1); rG /= max(rCount, 1); rB /= max(rCount, 1); rL /= max(rCount, 1)

                        let colorDiff = (abs(cR - rR) + abs(cG - rG) + abs(cB - rB)) / 3.0
                        let brightDiff = max(0.0, cL - rL)
                        let score = colorDiff + brightDiff * config.scoreBrightWeight - dist * config.scoreDistancePenalty
                        if score > bestScore {
                            bestScore = score
                            bestCX = cx
                            bestCY = cy
                            bestContrast = max(
                                config.minDetectedContrast,
                                (colorDiff + brightDiff * config.contrastBrightWeight) / 255.0
                            )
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
                    coreGoneThreshold: max(
                        config.coreGoneMin,
                        min(config.coreGoneMax, bestContrast * config.coreGoneContrastRatio)
                    ),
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
                    coreGoneThreshold: config.fallbackCoreGoneThreshold,
                    isCoreMissingNow: false,
                    isBackgroundStationary: true,
                    didJustVanish: false,
                    consecutiveMissingStationaryFrames: 0,
                    isConfirmedDisappearance: false
                )
            }

            // 1. ±templateShiftRangeセル（カメラ微振動許容）での 7x7 ボールコアテンプレート最小SAD
            let shiftRange = config.templateShiftRange
            var minCoreDiff: Float = Float.infinity
            for shiftY in -shiftRange...shiftRange {
                let targetCY = coreCenterY + shiftY
                guard targetCY - 3 >= 0 && targetCY + 3 < n else { continue }
                for shiftX in -shiftRange...shiftRange {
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

            // 2. 外周リング（ボール中心から距離 ringMinCheb セル以上）の下位トリム平均差分
            var ringDiffs: [Float] = []
            ringDiffs.reserveCapacity(800)
            for y in stride(from: 0, to: n, by: 2) {
                for x in stride(from: 0, to: n, by: 2) {
                    let cheb = max(abs(x - coreCenterX), abs(y - coreCenterY))
                    guard cheb >= config.ringMinCheb else { continue }
                    let curPx = grid.pixel(x: x, y: y)
                    let r1 = ringRef.pixel(x: x, y: y)
                    let r0 = initGrid.pixel(x: x, y: y)
                    let d1 = (abs(curPx.r - r1.r) + abs(curPx.g - r1.g) + abs(curPx.b - r1.b)) / 765.0
                    let d0 = (abs(curPx.r - r0.r) + abs(curPx.g - r0.g) + abs(curPx.b - r0.b)) / 765.0
                    ringDiffs.append(min(d1, d0))
                }
            }
            ringDiffs.sort()
            let trimCount = max(1, Int(Float(ringDiffs.count) * config.ringTrimRatio))
            var ringSum: Float = 0.0
            for i in 0..<trimCount { ringSum += ringDiffs[i] }
            let trimmedRingDiff = ringSum / Float(trimCount)

            let coreGoneThreshold = max(
                config.coreGoneMin,
                min(
                    config.coreGoneMax,
                    max(
                        baselineCoreDiff * config.coreGoneBaselineMultiplier,
                        initialBallContrast * config.coreGoneContrastRatio
                    )
                )
            )

            let isCoreIntact = minCoreDiff < coreGoneThreshold * config.coreIntactRatio
            if isCoreIntact {
                baselineCoreDiff = min(
                    config.baselineMax,
                    max(
                        config.baselineMin,
                        baselineCoreDiff * config.baselineKeep + minCoreDiff * config.baselineUpdate
                    )
                )
                stablePresentFrames += 1
                lastIntactPts = presentationTime
                if trimmedRingDiff < config.cleanRingMaxDiff &&
                    stablePresentFrames.isMultiple(of: config.cleanRingRefreshInterval) {
                    cleanRingGrid = grid
                }
            }

            let isCoreMissingNow =
                (stablePresentFrames >= config.minStablePresentFrames) &&
                (minCoreDiff >= coreGoneThreshold)
            let isBackgroundStationary =
                trimmedRingDiff < config.backgroundStationaryRingDiff &&
                minCoreDiff >= max(trimmedRingDiff * config.backgroundStationaryCoreRatio, coreGoneThreshold)

            let didJustVanish = isCoreMissingNow && !wasMissingPrevFrame
            wasMissingPrevFrame = isCoreMissingNow

            if isCoreMissingNow {
                consecutiveMissingFrames += 1
                if isBackgroundStationary {
                    consecutiveMissingStationaryFrames += 1
                    transientRingTransitAllowance = config.transientAllowanceFrames
                } else if consecutiveMissingFrames <= config.transientMissingFramesAllowed ||
                            transientRingTransitAllowance > 0 {
                    transientRingTransitAllowance = max(0, transientRingTransitAllowance - 1)
                } else {
                    consecutiveMissingStationaryFrames = 0
                }
            } else {
                consecutiveMissingFrames = 0
                consecutiveMissingStationaryFrames = 0
                transientRingTransitAllowance = 0
            }

            let isConfirmedDisappearance = consecutiveMissingStationaryFrames >= config.confirmedDisappearanceFrames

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

    static func makeBallCoreGrid(
        from pixelBuffer: CVPixelBuffer,
        in visionRect: CGRect,
        orientation: CGImagePropertyOrientation = .up,
        config: AnalyzerConfig.BallCore = .default
    ) -> BallCoreGrid? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let imageWidth = CVPixelBufferGetWidth(pixelBuffer)
        let imageHeight = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let clampedRect = visionRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard clampedRect.width > CGFloat(config.minGridRectSpan),
              clampedRect.height > CGFloat(config.minGridRectSpan) else { return nil }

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
}

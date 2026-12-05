//
//  VideoAnalyzer+Detection.swift
//  ShotTracerMVP
//
//  座標・向き変換、色差算出、Core ML 飛球検出、輝度差分ブロブ検出、初期ショットサンプル構築。
//

import Foundation
import Vision
import CoreML
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO

nonisolated extension VideoAnalyzer {

    struct LumaFrame {
        let width: Int
        let height: Int
        let values: [UInt8]
    }

    struct CoreMLFlightDetection {
        let candidate: (box: CGRect, confidence: VNConfidence)?
        let diagnostics: [String]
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

    static func getAverageColor(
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

    static func calculateColorDifference(
        color1: (r: Float, g: Float, b: Float),
        color2: (r: Float, g: Float, b: Float)
    ) -> Float {
        let diffR = abs(color1.r - color2.r)
        let diffG = abs(color1.g - color2.g)
        let diffB = abs(color1.b - color2.b)
        return (diffR + diffG + diffB) / (255.0 * 3.0)
    }

    static func detectFlightBall(
        in pixelBuffer: CVPixelBuffer,
        request: VNCoreMLRequest?,
        orientation: CGImagePropertyOrientation = .up,
        searchBox: CGRect,
        config: AnalyzerConfig.Flight = .default
    ) -> CoreMLFlightDetection {
        guard let request else {
            return CoreMLFlightDetection(
                candidate: nil,
                diagnostics: ["🤖 CORE ML REJECTED reason:model-unavailable"]
            )
        }

        let searchInset = CGFloat(config.searchBoxInset)
        let acceptedSearchBox = searchBox
            .insetBy(dx: -searchInset, dy: -searchInset)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        let fullFrameROI = CGRect(x: 0, y: 0, width: 1, height: 1)
        let activeROI: CGRect
        if config.useCrop640ROI {
            let orientedSize = GolfBallDetectorService.orientedImageSize(
                for: pixelBuffer,
                orientation: orientation
            )
            activeROI = GolfBallDetectorService.crop640RegionOfInterest(
                around: acceptedSearchBox,
                orientedImageSize: orientedSize
            )
        } else {
            activeROI = fullFrameROI
        }
        request.regionOfInterest = activeROI
        defer { request.regionOfInterest = fullFrameROI }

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
            let box = GolfBallDetectorService.unnormalizeBoundingBox(
                observation.boundingBox,
                fromRegionOfInterest: activeROI
            )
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

            guard golfBallLabel.confidence >= config.coreMLMinConfidence else {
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

    static func makeLumaFrame(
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

    static func movingBlob(
        comparedTo reference: LumaFrame,
        current: LumaFrame,
        in searchRect: CGRect,
        originVisionPoint: CGPoint? = nil,
        config: AnalyzerConfig.Flight = .default
    ) -> CGRect? {
        guard reference.width == current.width,
              reference.height == current.height else {
            return nil
        }

        let width = current.width
        let height = current.height
        let minimumComponentPixels = config.blobMinPixels
        let maximumComponentPixels = config.blobMaxPixelsBright

        // 順光〜暗背景での明色ボール／ブラー軌跡に加え、逆光（明るい空背景 ref >= blobSilhouetteReferenceMin）での黒シルエット飛球も極性別に検出する
        func signalPolarityAndDelta(ref: UInt8, cur: UInt8) -> (polarity: Int8, delta: Int) {
            let r = Int(ref)
            let c = Int(cur)
            let posThreshold = r < config.blobDarkReferenceLimit
                ? config.blobPositiveThresholdDark
                : config.blobPositiveThresholdBright
            if c - r >= posThreshold {
                return (1, c - r)
            }
            if r >= config.blobSilhouetteReferenceMin && r - c >= config.blobSilhouetteDropThreshold {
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
            let maxPixelsForPolarity = seed.polarity > 0 ? maximumComponentPixels : config.blobMaxPixelsSilhouette
            let maxColsForPolarity = seed.polarity > 0
                ? max(config.blobBrightMaxColsMin, width / config.blobBrightMaxColsDivisor)
                : config.blobSilhouetteMaxCols
            let maxRowsForPolarity = seed.polarity > 0
                ? max(config.blobBrightMaxRowsMin, height / config.blobBrightMaxRowsDivisor)
                : config.blobSilhouetteMaxRows
            guard count >= minimumComponentPixels,
                  count <= maxPixelsForPolarity,
                  compCols <= maxColsForPolarity,
                  compRows <= maxRowsForPolarity else {
                continue
            }

            let paddingX = searchRect.width * CGFloat(config.blobPaddingRatio)
            let paddingY = searchRect.height * CGFloat(config.blobPaddingRatio)
            let candidateRect = CGRect(
                x: searchRect.minX + CGFloat(minX) / CGFloat(width) * searchRect.width - paddingX,
                y: searchRect.maxY - CGFloat(maxY + 1) / CGFloat(height) * searchRect.height - paddingY,
                width: CGFloat(compCols) / CGFloat(width) * searchRect.width + paddingX * 2,
                height: CGFloat(compRows) / CGFloat(height) * searchRect.height + paddingY * 2
            ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

            if let origin = originVisionPoint {
                let dyUp = candidateRect.midY - origin.y
                let dxAbs = abs(candidateRect.midX - origin.x)
                guard dyUp >= CGFloat(config.blobCorridorMinDy),
                      dyUp <= CGFloat(config.blobCorridorMaxDy),
                      dxAbs <= max(CGFloat(config.blobCorridorDxMin), dyUp * CGFloat(config.blobCorridorDxFactor)) else {
                    continue
                }
            }

            let score = Float(peakDelta) * config.blobScorePeakWeight + Float(min(count, config.blobScoreCountCap))
            if bestComponent == nil || score > bestComponent!.score {
                bestComponent = (score, candidateRect)
            }
        }

        return bestComponent?.rect
    }

    static func buildInitialShotSamples(
        startPt: CGPoint,
        filterRate: CGFloat,
        recentSamples: [TimedPoint],
        terminalPoint: CGPoint,
        terminalPts: CMTime,
        lastStationaryPts: CMTime,
        lastOriginIntactPts: CMTime,
        estimatedStep: CMTime,
        firstTimestamp: Double?,
        config: AnalyzerConfig.ShotSamples = .default
    ) -> (samples: [TimedPoint], shotTime: Double) {
        var acceptedFlightSamples: [TimedPoint] = []
        var firstAcceptedOriginalIndex: Int? = nil
        var lastRawPt = startPt

        for (idx, sample) in recentSamples.enumerated() {
            let pt = sample.point
            let dy = lastRawPt.y - pt.y
            let dx = abs(pt.x - lastRawPt.x)
            if dy > CGFloat(config.minDy) && pt.y >= terminalPoint.y && dx < dy * CGFloat(config.dxRatio) {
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
            if finalDy > CGFloat(config.minDy) && finalDx < finalDy * CGFloat(config.dxRatio) {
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
            if dt >= config.startGapMin && dt <= config.startGapMax {
                startSamplePts = prevPts
            }
        }
        if startSamplePts == nil, lastStationaryPts.isValid {
            let dt = CMTimeGetSeconds(CMTimeSubtract(firstFlightPts, lastStationaryPts))
            if dt >= config.startGapMin && dt <= config.startGapMax {
                startSamplePts = lastStationaryPts
            }
        }
        if startSamplePts == nil, lastOriginIntactPts.isValid {
            let dt = CMTimeGetSeconds(CMTimeSubtract(firstFlightPts, lastOriginIntactPts))
            if dt >= config.startGapMin && dt <= config.originIntactGapMax {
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
}

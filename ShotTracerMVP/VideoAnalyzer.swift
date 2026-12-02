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
        var config: AnalyzerConfig = .default

        init(
            videoURL: URL,
            startPointNormalized: CGPoint,
            club: String,
            interFrameYieldNanoseconds: UInt64 = 0,
            config: AnalyzerConfig = .default
        ) {
            self.videoURL = videoURL
            self.startPointNormalized = startPointNormalized
            self.club = club
            self.interFrameYieldNanoseconds = interFrameYieldNanoseconds
            self.config = config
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

    private enum InternalLoopPhase: String {
        case armed = "READY"
        case shotTracking = "TRACKING"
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

        let config = input.config
        let samplingConfig = config.sampling
        let geometryConfig = config.geometry
        let burstConfig = config.burst
        let ballCoreConfig = config.ballCore
        let launchConfig = config.launch
        let flightConfig = config.flight
        let trackingConfig = config.tracking
        let shotSamplesConfig = config.shotSamples

        let boxWidth: CGFloat = orientedSize.height > orientedSize.width
            ? CGFloat(geometryConfig.portraitBoxWidth)
            : CGFloat(geometryConfig.landscapeBoxWidth)
        let boxHeight: CGFloat = orientedSize.height > orientedSize.width
            ? boxWidth * (orientedSize.width / max(orientedSize.height, 1.0))
            : CGFloat(geometryConfig.landscapeBoxHeight)
        let rawVisionBBox = CGRect(
            x: initialPoint.x - boxWidth / 2,
            y: (1.0 - initialPoint.y) - boxHeight / 2,
            width: boxWidth,
            height: boxHeight
        )
        let visionBBox = rawVisionBBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        var currentObservation: VNDetectedObjectObservation? = VNDetectedObjectObservation(boundingBox: visionBBox)
        var sequenceHandler = VNSequenceRequestHandler()
        let maximumBallBoxWidth = visionBBox.width * CGFloat(geometryConfig.maxBallBoxScale)
        let maximumBallBoxHeight = max(
            visionBBox.height * CGFloat(geometryConfig.maxBallBoxScale),
            CGFloat(geometryConfig.maxBallBoxHeightFloor)
        )
        let originVisionPt = CGPoint(x: initialPoint.x, y: 1.0 - initialPoint.y)
        let orientedAspect = orientedSize.width / max(orientedSize.height, 1.0)
        let coreSpan = CGFloat(geometryConfig.coreSpan)
        let coreSpanX: CGFloat = orientedSize.width >= orientedSize.height
            ? coreSpan
            : (coreSpan / max(orientedAspect, CGFloat(geometryConfig.coreSpanMinAspect)))
        let coreSpanY: CGFloat = orientedSize.width >= orientedSize.height
            ? (coreSpan * orientedAspect)
            : coreSpan
        let ballCoreMonitorRect = CGRect(
            x: originVisionPt.x - coreSpanX / 2,
            y: originVisionPt.y - coreSpanY / 2,
            width: coreSpanX,
            height: coreSpanY
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        let flightSearchBox = CGRect(
            x: visionBBox.midX - CGFloat(geometryConfig.flightSearchHalfWidth),
            y: visionBBox.maxY + CGFloat(geometryConfig.flightSearchTopOffset),
            width: CGFloat(geometryConfig.flightSearchWidth),
            height: CGFloat(geometryConfig.flightSearchHeight)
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

        let maxInvalidTrackingFrames = trackingConfig.maxInvalidTrackingFrames
        let maxPostImpactTrackingFrames = trackingConfig.maxPostImpactTrackingFrames
        let requiredPostImpactValidPoints = trackingConfig.requiredPostImpactValidPoints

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

        let requiredOriginChangedFrames = launchConfig.requiredOriginChangedFrames
        let requiredUpwardMoveFrames = launchConfig.requiredUpwardMoveFrames
        let analysisFrameInterval = samplingConfig.analysisFrameInterval
        let requiredOriginChangeDuration = launchConfig.requiredOriginChangeDuration
        let maximumLaunchCandidateAge = launchConfig.maximumLaunchCandidateAge
        let requiredFrozenAwayDuration = launchConfig.requiredFrozenAwayDuration
        let impactBurstDuration = burstConfig.impactBurstDuration

        var lastVisionTimestamp = CMTime.invalid
        var burstGate = ImpactBurstGate(config: burstConfig)
        var ballCoreMonitor = BallCoreMonitor(config: ballCoreConfig)
        var baselineVisionConfidence: VNConfidence = trackingConfig.initialBaselineConfidence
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
                        ballCoreMonitor.consecutiveMissingFrames <= samplingConfig.coreVanishBurstMaxMissingFrames
                    let activeThermalState = ProcessInfo.processInfo.thermalState
                    let effectiveAnalysisInterval: CMTime = {
                        switch activeThermalState {
                        case .serious: return samplingConfig.seriousThermalInterval
                        case .critical: return samplingConfig.criticalThermalInterval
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
                            orientation: videoOrientation,
                            config: ballCoreConfig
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
                            if flightReferenceFrame == nil ||
                                flightRefUpdateCounter.isMultiple(of: samplingConfig.referenceRefreshInterval) {
                                if let freshLuma = Self.makeLumaFrame(
                                    from: pixelBuffer,
                                    in: flightSearchBox,
                                    orientation: videoOrientation,
                                    width: samplingConfig.flightLumaWidth,
                                    height: samplingConfig.flightLumaHeight
                                ) {
                                    rollingPreImpactFrames.append(freshLuma)
                                    if rollingPreImpactFrames.count > samplingConfig.rollingReferenceFrameCount {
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
                                if originColorDiff < launchConfig.originChangedColorDiff &&
                                    !(latestBallCoreEval?.isCoreMissingNow ?? false) {
                                    lastOriginIntactPts = presentationTime
                                }
                            }
                        }
                        if let result = observationResult {
                            if !(latestBallCoreEval?.isCoreMissingNow ?? false),
                               result.confidence >= trackingConfig.baselineUpdateMinConfidence {
                                baselineVisionConfidence =
                                    baselineVisionConfidence * trackingConfig.baselineEMAKeep +
                                    result.confidence * trackingConfig.baselineEMANew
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
                            (latestBallCoreEval?.isCoreMissingNow ?? false) ? launchConfig.coreMissingOriginDiff : 0.0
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
                            ballCoreMonitor.consecutiveMissingFrames <= samplingConfig.coreSearchWindowMaxMissingFrames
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
                                searchBox: flightSearchBox,
                                config: flightConfig
                            )

                            if lastCoreMLDiagnosticTimestamp == .invalid ||
                                CMTimeCompare(
                                    CMTimeSubtract(presentationTime, lastCoreMLDiagnosticTimestamp),
                                    samplingConfig.coreMLDiagnosticInterval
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
                                          width: samplingConfig.flightLumaWidth,
                                          height: samplingConfig.flightLumaHeight
                                      ),
                                      let motionCandidate = Self.movingBlob(
                                          comparedTo: reference,
                                          current: current,
                                          in: flightSearchBox,
                                          originVisionPoint: originVisionPt,
                                          config: flightConfig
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
                                    dyUpFromOrigin >= CGFloat(flightConfig.corridorMinDy) &&
                                    dyUpFromOrigin <= CGFloat(flightConfig.corridorMaxDy) &&
                                    dxAbsFromOrigin <= max(
                                        CGFloat(flightConfig.corridorDxMin),
                                        dyUpFromOrigin * CGFloat(flightConfig.corridorDxFactor)
                                    )

                                if isWithinLaunchCorridor {
                                    if let lastFlight = postVanishFlightSamples.last {
                                        if lastFlight.point.y - candScreenPt.y >= CGFloat(flightConfig.postVanishMinProgress) &&
                                           abs(candScreenPt.x - lastFlight.point.x) <= CGFloat(flightConfig.postVanishMaxDx) {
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
                                    verticalProgress >= CGFloat(flightConfig.pendingMinProgress) &&
                                    verticalProgress <= CGFloat(flightConfig.pendingMaxProgress) &&
                                    horizontalMovement <= max(
                                        CGFloat(flightConfig.pendingDxMin),
                                        verticalProgress * CGFloat(flightConfig.pendingDxFactor)
                                    ) &&
                                    elapsedTime <= flightConfig.pendingMaxElapsed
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
                                    let filterRate = CGFloat(flightConfig.confirmedFilterRate)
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
                            let visionMovedClearlyUp =
                                (result.boundingBox.midY - visionBBox.midY) > CGFloat(flightConfig.visionMovedClearlyUpDy)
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
                let impactPts = (gapToFirstFlight > flightConfig.impactGapMin && gapToFirstFlight <= flightConfig.impactGapMax)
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
                    let confDropped = result.confidence < max(
                        flightConfig.corroborationMinConfidence,
                        baselineVisionConfidence * flightConfig.corroborationConfidenceRatio
                    )
                    let frozenNearTee =
                        vDist <= CGFloat(flightConfig.frozenNearTeeDistance) &&
                        vMove < CGFloat(flightConfig.frozenNearTeeMovement)
                    visionCorroboratesDisappearance = confDropped || frozenNearTee
                } else {
                    visionCorroboratesDisappearance = true
                }

                if visionCorroboratesDisappearance {
                    let impactPts = ballCoreMonitor.lastIntactPts.isValid
                        ? ballCoreMonitor.lastIntactPts
                        : CMTimeSubtract(
                            pts,
                            CMTimeMultiply(estimatedFrameStep, multiplier: flightConfig.disappearBackoffFrames)
                        )
                    let baseSecs = firstTimestamp ?? CMTimeGetSeconds(pts)
                    let shotTime = max(0.0, CMTimeGetSeconds(impactPts) - baseSecs)
                    let filterRate = CGFloat(flightConfig.confirmedFilterRate)
                    let usableRising: [TimedPoint] = postVanishFlightSamples.compactMap { sample in
                        let dyUp = initialPoint.y - sample.point.y
                        let dx = sample.point.x - initialPoint.x
                        guard dyUp >= CGFloat(flightConfig.risingMinDy),
                              dyUp <= CGFloat(flightConfig.risingMaxDy),
                              abs(dx) <= max(
                                  CGFloat(flightConfig.risingDxMin),
                                  dyUp * CGFloat(flightConfig.risingDxFactor)
                              ) else {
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
                        let calibratedImpactPts =
                            (gapSecs > flightConfig.impactGapMin && gapSecs <= flightConfig.impactGapMax)
                            ? impactPts
                            : CMTimeSubtract(firstAirbornePts, estimatedFrameStep)
                        resolvedSamples =
                            [TimedPoint(point: initialPoint, presentationTime: calibratedImpactPts)] +
                            Array(usableRising.prefix(flightConfig.usableRisingPrefix))
                    } else {
                        let syntheticPt = CGPoint(
                            x: initialPoint.x,
                            y: max(CGFloat(flightConfig.syntheticMinY), initialPoint.y - CGFloat(flightConfig.syntheticRiseDy))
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

            if let result = observationResult, result.confidence > launchConfig.minTrackerConfidence {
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

                    if originColorDiff >= launchConfig.originChangedColorDiff {
                        if originChangeStartedAt == nil { originChangeStartedAt = relativeTime }
                    } else {
                        originChangeStartedAt = nil
                    }

                    let isVerticalLaunchCandidate =
                        dyFromStart >= CGFloat(launchConfig.minUpwardDisplacement) &&
                        abs(dxFromStart) < max(
                            dyFromStart * CGFloat(launchConfig.verticalDominanceRatio),
                            CGFloat(launchConfig.minHorizontalAllowance)
                        )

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
                    if distanceFromStart < CGFloat(launchConfig.stationaryAtStartDistance) {
                        lastStationaryAtStartPts = pts
                    }

                    if distanceFromStart > CGFloat(launchConfig.frozenAwayMinDistance) &&
                        movementFromLast < CGFloat(launchConfig.frozenMovementEpsilon) {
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

                    let isTrackerFrozenNearStart =
                        distanceFromStart <= CGFloat(launchConfig.frozenAwayMinDistance) &&
                        movementFromLast < CGFloat(launchConfig.frozenMovementEpsilon)
                    let hasStrongOriginChange = originColorDiff >= launchConfig.strongOriginChangeColorDiff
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

                    if originColorDiff >= launchConfig.originChangedColorDiff {
                        consecutiveOriginChangedFrames += 1
                    } else {
                        consecutiveOriginChangedFrames = 0
                    }

                    if dyUpwardFromLast >= CGFloat(launchConfig.upwardMoveFromLast) {
                        consecutiveUpwardMoveFrames += 1
                    } else {
                        consecutiveUpwardMoveFrames = 0
                    }

                    recentOriginColorDiffs.append(originColorDiff)
                    if recentOriginColorDiffs.count > launchConfig.recentOriginDiffsLimit {
                        recentOriginColorDiffs.removeFirst()
                    }

                    let isAnomalyMove =
                        dyFromStart < -CGFloat(launchConfig.anomalyDownwardDy) ||
                        abs(center.x - startPt.x) > CGFloat(launchConfig.anomalyHorizontalDx) ||
                        dyFromLast > CGFloat(launchConfig.anomalyJumpDy)
                    let isColorChanged = trackerColorDiff > launchConfig.anomalyTrackerColorDiff

                    if isAnomalyMove || isColorChanged {
                        let dyFromStartAtLast = startPt.y - lastCenter.y
                        var stationaryFramesAtLastCenter = 0
                        for sample in recentSamples.reversed() {
                            let pt = sample.point
                            if hypot(pt.x - lastCenter.x, pt.y - lastCenter.y) < CGFloat(launchConfig.stationaryRadius) {
                                stationaryFramesAtLastCenter += 1
                            } else {
                                break
                            }
                        }
                        let distFromStartAtLast = hypot(lastCenter.x - startPt.x, startPt.y - lastCenter.y)
                        let isSuspiciousStationary =
                            (distFromStartAtLast > CGFloat(launchConfig.suspiciousMinDistance)) &&
                            (stationaryFramesAtLastCenter >= launchConfig.suspiciousStationaryFrames)
                        let hasEnoughUpwardDisplacement =
                            dyFromStartAtLast >= CGFloat(launchConfig.anomalyMinUpwardDisplacement)
                        let horizontalMovementIsReasonable =
                            abs(lastCenter.x - startPt.x) < CGFloat(launchConfig.horizontalReasonableMax)
                        let originChangedContinuously = consecutiveOriginChangedFrames >= requiredOriginChangedFrames
                        let movedUpContinuously = consecutiveUpwardMoveFrames >= requiredUpwardMoveFrames
                        let hasUsableUpwardPoint = recentSamples.contains { sample in
                            let pt = sample.point
                            let upDist = startPt.y - pt.y
                            let hDist = abs(pt.x - startPt.x)
                            return upDist >= CGFloat(launchConfig.usableUpwardMinDy) &&
                                hDist < max(
                                    upDist * CGFloat(launchConfig.usableUpwardHorizontalRatio),
                                    CGFloat(launchConfig.usableUpwardHorizontalMin)
                                )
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
                                filterRate: CGFloat(launchConfig.filterRate),
                                recentSamples: recentSamples,
                                terminalPoint: lastCenter,
                                terminalPts: lastCenterPts,
                                lastStationaryPts: lastStationaryAtStartPts,
                                lastOriginIntactPts: lastOriginIntactPts,
                                estimatedStep: estimatedFrameStep,
                                firstTimestamp: firstTimestamp,
                                config: shotSamplesConfig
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
                            let clearlyInvalidMovement =
                                dyFromStart < -CGFloat(launchConfig.anomalyDownwardDy) ||
                                abs(dxFromStart) > CGFloat(launchConfig.anomalyHorizontalDx)
                            shouldResetTracker = shouldResetTracker || clearlyInvalidMovement
                        }
                    } else {
                        recentSamples.append(TimedPoint(point: center, presentationTime: pts))
                        if recentSamples.count > launchConfig.recentSamplesLimit { recentSamples.removeFirst() }

                        if dyFromStart > CGFloat(launchConfig.minUpwardDisplacement) {
                            let isCurrentlyMovingUp = dyUpwardFromLast > CGFloat(launchConfig.movingUpFromLast)
                            let isVerticalDominant =
                                abs(dxFromStart) < dyFromStart * CGFloat(launchConfig.verticalDominanceRatio)
                            var framesSinceMoved = 0
                            for sample in recentSamples.reversed() {
                                if (startPt.y - sample.point.y) > CGFloat(launchConfig.recentUpwardMarkDy) {
                                    framesSinceMoved += 1
                                } else {
                                    break
                                }
                            }

                            let isBallMissing = originChangeStartedAt.map {
                                relativeTime - $0 >= requiredOriginChangeDuration
                            } ?? false
                            let hasRecentLaunchCandidate = hasPendingLaunchCandidate
                            let hasEnoughUpwardDisplacement =
                                dyFromStart >= CGFloat(launchConfig.minUpwardDisplacement)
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
                                    filterRate: CGFloat(launchConfig.filterRate),
                                    recentSamples: recentSamples,
                                    terminalPoint: center,
                                    terminalPts: pts,
                                    lastStationaryPts: lastStationaryAtStartPts,
                                    lastOriginIntactPts: lastOriginIntactPts,
                                    estimatedStep: estimatedFrameStep,
                                    firstTimestamp: firstTimestamp,
                                    config: shotSamplesConfig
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
                                let clearlyInvalidMovement =
                                    dyFromStart < -CGFloat(launchConfig.anomalyDownwardDy) ||
                                    abs(dxFromStart) > CGFloat(launchConfig.anomalyHorizontalDx)
                                shouldResetTracker = shouldResetTracker || clearlyInvalidMovement
                            }
                        }
                    }
                } else if loopPhase == .shotTracking {
                    trackingFrameCount += 1

                    let evaluation = Self.evaluatePostImpactTrackingPoint(
                        center: center,
                        presentationTime: pts,
                        initialPoint: initialPoint,
                        lastTrajectoryPoint: trajectory.last?.point,
                        confidence: result.confidence,
                        trackerColorDiff: trackerColorDiff,
                        trackingFrameCount: trackingFrameCount,
                        config: trackingConfig
                    )

                    var didAppendPostImpactPoint = false
                    if let newTimed = evaluation.acceptedPoint {
                        trajectory.append(newTimed)
                        postImpactValidPointCount += 1
                        didAppendPostImpactPoint = true
                        if let distance = evaluation.distanceFromLast {
                            emitLog(
                                "✅ インパクト後の有効点 \(postImpactValidPointCount)/\(requiredPostImpactValidPoints) distance:\(distance)"
                            )
                        } else {
                            emitLog("✅ インパクト後の最初の有効点 \(postImpactValidPointCount)/\(requiredPostImpactValidPoints)")
                        }
                        if let onAppend = handlers.onTrajectoryPointAppended {
                            await onAppend(newTimed)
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
                        currentObservation = Self.makeExpandedPostImpactObservation(
                            from: shotObservation,
                            config: trackingConfig
                        )
                    } else if loopPhase == .armed {
                        if burstGate.isBurstActive(at: pts) {
                            currentObservation = Self.makeExpandedBurstObservation(
                                from: result,
                                config: trackingConfig
                            )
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
                    if recentOriginColorDiffs.count > launchConfig.recentOriginDiffsLimit {
                        recentOriginColorDiffs.removeFirst()
                    }

                    if originColorDiff >= launchConfig.originChangedColorDiff {
                        consecutiveOriginChangedFrames += 1
                    } else {
                        consecutiveOriginChangedFrames = 0
                    }

                    var stationaryFramesAtLastCenter = 0
                    for sample in recentSamples.reversed() {
                        let pt = sample.point
                        if hypot(pt.x - lastCenter.x, pt.y - lastCenter.y) < CGFloat(launchConfig.stationaryRadius) {
                            stationaryFramesAtLastCenter += 1
                        } else {
                            break
                        }
                    }
                    let distFromStart = hypot(lastCenter.x - startPt.x, startPt.y - lastCenter.y)
                    let isSuspiciousStationary =
                        (distFromStart > CGFloat(launchConfig.suspiciousMinDistance)) &&
                        (stationaryFramesAtLastCenter >= launchConfig.suspiciousStationaryFrames)
                    let hasClearlyMovedUp = dyFromStart >= CGFloat(launchConfig.rescueMinUpwardDisplacement)
                    let horizontalMoveIsSmall =
                        abs(lastCenter.x - startPt.x) < CGFloat(launchConfig.horizontalReasonableMax)
                    let originChangedContinuously = consecutiveOriginChangedFrames >= requiredOriginChangedFrames
                    let movedUpContinuously = consecutiveUpwardMoveFrames >= requiredUpwardMoveFrames
                    let hasUsableFlightPoint = recentSamples.contains { sample in
                        let pt = sample.point
                        let upDist = startPt.y - pt.y
                        let hDist = abs(pt.x - startPt.x)
                        return upDist >= CGFloat(launchConfig.usableUpwardMinDy) &&
                            hDist < max(
                                upDist * CGFloat(launchConfig.usableUpwardHorizontalRatio),
                                CGFloat(launchConfig.usableUpwardHorizontalMin)
                            )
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
                            filterRate: CGFloat(launchConfig.filterRate),
                            recentSamples: recentSamples,
                            terminalPoint: lastCenter,
                            terminalPts: lastCenterPts,
                            lastStationaryPts: lastStationaryAtStartPts,
                            lastOriginIntactPts: lastOriginIntactPts,
                            estimatedStep: estimatedFrameStep,
                            firstTimestamp: firstTimestamp,
                            config: shotSamplesConfig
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

//
//  AnalyzerConfigTests.swift
//  ShotTracerMVPTests
//
//  AnalyzerConfig.default が従来の直書き閾値と完全一致すること、
//  および JSON 部分上書き・VideoAnalyzer 各コンポーネントへの注入を検証する単体テスト。
//

import Foundation
import Testing
import CoreGraphics
import CoreMedia
@testable import ShotTracerMVP

struct AnalyzerConfigTests {

    @Test func defaultSamplingMatchesLegacyValues() {
        let s = AnalyzerConfig.default.sampling
        #expect(s.analysisFrameInterval == CMTime(value: 1, timescale: 30))
        #expect(s.seriousThermalInterval == CMTime(value: 1, timescale: 15))
        #expect(s.criticalThermalInterval == CMTime(value: 1, timescale: 10))
        #expect(s.flightLumaWidth == 112)
        #expect(s.flightLumaHeight == 192)
        #expect(s.rollingReferenceFrameCount == 3)
        #expect(s.referenceRefreshInterval == 3)
        #expect(s.coreMLDiagnosticInterval == CMTime(value: 1, timescale: 10))
        #expect(s.coreVanishBurstMaxMissingFrames == 12)
        #expect(s.coreSearchWindowMaxMissingFrames == 10)
    }

    @Test func defaultGeometryMatchesLegacyValues() {
        let g = AnalyzerConfig.default.geometry
        #expect(g.portraitBoxWidth == 0.06)
        #expect(g.landscapeBoxWidth == 0.05)
        #expect(g.landscapeBoxHeight == 0.05)
        #expect(g.maxBallBoxScale == 2.5)
        #expect(g.maxBallBoxHeightFloor == 0.125)
        #expect(g.coreSpan == 0.042)
        #expect(g.coreSpanMinAspect == 0.25)
        #expect(g.flightSearchHalfWidth == 0.12)
        #expect(g.flightSearchTopOffset == 0.04)
        #expect(g.flightSearchWidth == 0.24)
        #expect(g.flightSearchHeight == 0.56)
    }

    @Test func defaultBurstMatchesLegacyValues() {
        let b = AnalyzerConfig.default.burst
        #expect(b.originStableColorDiff == 0.007)
        #expect(b.originStableFramesRequired == 2)
        #expect(b.trackerStableColorDiff == 0.025)
        #expect(b.trackerStableFramesRequired == 4)
        #expect(b.originTriggerColorDiff == 0.010)
        #expect(b.trackerTriggerColorDiff == 0.08)
        #expect(b.impactBurstDuration == CMTime(value: 3, timescale: 10))
    }

    @Test func defaultBallCoreMatchesLegacyValues() {
        let c = AnalyzerConfig.default.ballCore
        #expect(c.initialBallContrast == 0.20)
        #expect(c.initialBaselineCoreDiff == 0.008)
        #expect(c.fallbackInitialContrast == 0.15)
        #expect(c.minDetectedContrast == 0.08)
        #expect(c.centerSearchMargin == 12)
        #expect(c.centerSearchMaxDistance == 11.0)
        #expect(c.ringInnerCheb == 6)
        #expect(c.ringOuterCheb == 8)
        #expect(c.scoreBrightWeight == 0.65)
        #expect(c.scoreDistancePenalty == 1.4)
        #expect(c.contrastBrightWeight == 0.5)
        #expect(c.coreGoneMin == 0.042)
        #expect(c.coreGoneMax == 0.095)
        #expect(c.coreGoneContrastRatio == 0.22)
        #expect(c.coreGoneBaselineMultiplier == 3.2)
        #expect(c.fallbackCoreGoneThreshold == 0.06)
        #expect(c.templateShiftRange == 4)
        #expect(c.ringMinCheb == 14)
        #expect(c.ringTrimRatio == 0.60)
        #expect(c.coreIntactRatio == 0.78)
        #expect(c.baselineKeep == 0.85)
        #expect(c.baselineUpdate == 0.15)
        #expect(c.baselineMin == 0.005)
        #expect(c.baselineMax == 0.025)
        #expect(c.cleanRingMaxDiff == 0.022)
        #expect(c.cleanRingRefreshInterval == 8)
        #expect(c.minStablePresentFrames == 5)
        #expect(c.backgroundStationaryRingDiff == 0.048)
        #expect(c.backgroundStationaryCoreRatio == 1.75)
        #expect(c.transientAllowanceFrames == 1)
        #expect(c.transientMissingFramesAllowed == 2)
        #expect(c.confirmedDisappearanceFrames == 6)
        #expect(c.minGridRectSpan == 0.005)
    }

    @Test func defaultLaunchMatchesLegacyValues() {
        let l = AnalyzerConfig.default.launch
        #expect(l.requiredOriginChangedFrames == 3)
        #expect(l.requiredUpwardMoveFrames == 3)
        #expect(l.requiredOriginChangeDuration == 0.06)
        #expect(l.maximumLaunchCandidateAge == 0.25)
        #expect(l.requiredFrozenAwayDuration == 0.10)
        #expect(l.originChangedColorDiff == 0.010)
        #expect(l.strongOriginChangeColorDiff == 0.015)
        #expect(l.coreMissingOriginDiff == 0.025)
        #expect(l.minTrackerConfidence == 0.15)
        #expect(l.minUpwardDisplacement == 0.024)
        #expect(l.verticalDominanceRatio == 2.5)
        #expect(l.minHorizontalAllowance == 0.03)
        #expect(l.stationaryAtStartDistance == 0.008)
        #expect(l.frozenAwayMinDistance == 0.025)
        #expect(l.frozenMovementEpsilon == 0.001)
        #expect(l.upwardMoveFromLast == 0.003)
        #expect(l.movingUpFromLast == 0.005)
        #expect(l.recentUpwardMarkDy == 0.01)
        #expect(l.recentOriginDiffsLimit == 5)
        #expect(l.recentSamplesLimit == 15)
        #expect(l.anomalyDownwardDy == 0.015)
        #expect(l.anomalyHorizontalDx == 0.15)
        #expect(l.anomalyJumpDy == 0.02)
        #expect(l.anomalyTrackerColorDiff == 0.08)
        #expect(l.stationaryRadius == 0.005)
        #expect(l.suspiciousStationaryFrames == 5)
        #expect(l.suspiciousMinDistance == 0.005)
        #expect(l.anomalyMinUpwardDisplacement == 0.010)
        #expect(l.rescueMinUpwardDisplacement == 0.008)
        #expect(l.horizontalReasonableMax == 0.06)
        #expect(l.usableUpwardMinDy == 0.008)
        #expect(l.usableUpwardHorizontalRatio == 3.0)
        #expect(l.usableUpwardHorizontalMin == 0.03)
        #expect(l.filterRate == 0.3)
    }

    @Test func defaultFlightMatchesLegacyValues() {
        let f = AnalyzerConfig.default.flight
        #expect(f.coreMLMinConfidence == 0.25)
        #expect(f.searchBoxInset == 0.02)
        #expect(f.useCrop640ROI == true)
        #expect(f.corridorMinDy == 0.055)
        #expect(f.corridorMaxDy == 0.46)
        #expect(f.corridorDxFactor == 0.28)
        #expect(f.corridorDxMin == 0.035)
        #expect(f.postVanishMinProgress == 0.012)
        #expect(f.postVanishMaxDx == 0.06)
        #expect(f.pendingMinProgress == 0.008)
        #expect(f.pendingMaxProgress == 0.30)
        #expect(f.pendingDxMin == 0.04)
        #expect(f.pendingDxFactor == 0.52)
        #expect(f.pendingMaxElapsed == 0.15)
        #expect(f.confirmedFilterRate == 0.35)
        #expect(f.impactGapMin == 0.003)
        #expect(f.impactGapMax == 0.14)
        #expect(f.disappearBackoffFrames == 6)
        #expect(f.risingMinDy == 0.05)
        #expect(f.risingMaxDy == 0.46)
        #expect(f.risingDxFactor == 0.32)
        #expect(f.risingDxMin == 0.035)
        #expect(f.usableRisingPrefix == 3)
        #expect(f.syntheticRiseDy == 0.055)
        #expect(f.syntheticMinY == 0.05)
        #expect(f.visionMovedClearlyUpDy == 0.04)
        #expect(f.corroborationMinConfidence == 0.68)
        #expect(f.corroborationConfidenceRatio == 0.86)
        #expect(f.frozenNearTeeDistance == 0.045)
        #expect(f.frozenNearTeeMovement == 0.0025)
        #expect(f.blobMinPixels == 3)
        #expect(f.blobMaxPixelsBright == 140)
        #expect(f.blobMaxPixelsSilhouette == 56)
        #expect(f.blobDarkReferenceLimit == 95)
        #expect(f.blobPositiveThresholdDark == 16)
        #expect(f.blobPositiveThresholdBright == 22)
        #expect(f.blobSilhouetteReferenceMin == 175)
        #expect(f.blobSilhouetteDropThreshold == 22)
        #expect(f.blobBrightMaxColsMin == 6)
        #expect(f.blobBrightMaxColsDivisor == 4)
        #expect(f.blobBrightMaxRowsMin == 10)
        #expect(f.blobBrightMaxRowsDivisor == 3)
        #expect(f.blobSilhouetteMaxCols == 8)
        #expect(f.blobSilhouetteMaxRows == 14)
        #expect(f.blobPaddingRatio == 0.02)
        #expect(f.blobCorridorMinDy == 0.055)
        #expect(f.blobCorridorMaxDy == 0.46)
        #expect(f.blobCorridorDxFactor == 0.28)
        #expect(f.blobCorridorDxMin == 0.032)
        #expect(f.blobScorePeakWeight == 1.5)
        #expect(f.blobScoreCountCap == 32)
    }

    @Test func defaultTrackingAndShotSamplesMatchLegacyValues() {
        let t = AnalyzerConfig.default.tracking
        #expect(t.maxInvalidTrackingFrames == 3)
        #expect(t.maxPostImpactTrackingFrames == 6)
        #expect(t.requiredPostImpactValidPoints == 3)
        #expect(t.minConfidence == 0.20)
        #expect(t.maxTrackerColorDiff == 0.16)
        #expect(t.earlyFrameCount == 3)
        #expect(t.earlyMaxDeltaY == 0.002)
        #expect(t.minMove == 0.0015)
        #expect(t.maxMove == 0.10)
        #expect(t.horizontalFree == 0.05)
        #expect(t.horizontalVerticalRatio == 6.0)
        #expect(t.horizontalMin == 0.015)
        #expect(t.filterRate == 0.3)
        #expect(t.initialBaselineConfidence == 0.78)
        #expect(t.baselineUpdateMinConfidence == 0.45)
        #expect(t.baselineEMAKeep == 0.88)
        #expect(t.baselineEMANew == 0.12)
        #expect(t.observationExpandMargin == 0.04)
        #expect(t.observationExpandMax == 0.14)
        #expect(t.burstInsetDx == 0.05)
        #expect(t.burstInsetDy == 0.08)

        let ss = AnalyzerConfig.default.shotSamples
        #expect(ss.minDy == 0.002)
        #expect(ss.dxRatio == 5.0)
        #expect(ss.startGapMin == 0.001)
        #expect(ss.startGapMax == 0.12)
        #expect(ss.originIntactGapMax == 0.20)
    }

    @Test func inputDefaultsToDefaultConfigAndSupportsOverride() {
        let url = URL(fileURLWithPath: "/tmp/dummy.mov")
        let defaultInput = VideoAnalyzer.Input(
            videoURL: url,
            startPointNormalized: CGPoint(x: 0.5, y: 0.7),
            club: "7I"
        )
        #expect(defaultInput.config == .default)

        var custom = AnalyzerConfig.default
        custom.flight.coreMLMinConfidence = 0.42
        let overriddenInput = VideoAnalyzer.Input(
            videoURL: url,
            startPointNormalized: CGPoint(x: 0.5, y: 0.7),
            club: "7I",
            config: custom
        )
        #expect(overriddenInput.config == custom)
        #expect(overriddenInput.config.flight.coreMLMinConfidence == 0.42)
    }

    @Test func jsonRoundTripAndPartialOverrideWorkAsExpected() throws {
        let encoded = try JSONEncoder().encode(AnalyzerConfig.default)
        let roundTripped = try AnalyzerConfig.decodeJSON(from: encoded)
        #expect(roundTripped == .default)

        // 部分上書き（未指定項目は .default を維持、CMTime は秒数 Double でも指定可能）
        let partialJSON = """
        {
          "flight": { "coreMLMinConfidence": 0.35, "useCrop640ROI": false },
          "sampling": { "analysisFrameInterval": 0.05 },
          "burst": { "impactBurstDuration": { "value": 4, "timescale": 10 } },
          "clubBand": { "driverMidSpeedBoundaryMS": 55.0, "speedHysteresisMS": 1.0 }
        }
        """
        let partial = try AnalyzerConfig.decodeJSON(from: Data(partialJSON.utf8))
        #expect(partial.flight.coreMLMinConfidence == 0.35)
        #expect(partial.flight.useCrop640ROI == false)
        #expect(partial.flight.searchBoxInset == AnalyzerConfig.default.flight.searchBoxInset)
        #expect(abs(CMTimeGetSeconds(partial.sampling.analysisFrameInterval) - 0.05) < 1e-6)
        #expect(partial.sampling.flightLumaWidth == 112)
        #expect(partial.burst.impactBurstDuration == CMTime(value: 4, timescale: 10))
        #expect(partial.launch == AnalyzerConfig.default.launch)
        #expect(partial.clubBand.driverMidSpeedBoundaryMS == 55.0)
        #expect(partial.clubBand.speedHysteresisMS == 1.0)
        #expect(partial.clubBand.midShortSpeedBoundaryMS == AnalyzerConfig.default.clubBand.midShortSpeedBoundaryMS)
    }

    @Test func regressionTestConfigResolutionSupportsEnvInlinePathAndDirectOverride() throws {
        // 未設定 → .default
        #expect(try VideoRegressionTests.resolveAnalyzerConfig(environment: [:]) == .default)

        // インライン JSON
        let inlineConfig = try VideoRegressionTests.resolveAnalyzerConfig(
            environment: ["ANALYZER_CONFIG_JSON": #"{"tracking":{"maxPostImpactTrackingFrames":9}}"#]
        )
        #expect(inlineConfig.tracking.maxPostImpactTrackingFrames == 9)
        #expect(inlineConfig.tracking.maxInvalidTrackingFrames == 3)

        // ファイルパス指定
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnalyzerConfigTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let jsonFile = tempDir.appendingPathComponent("override.json")
        try #"{"ballCore":{"confirmedDisappearanceFrames":8}}"#.write(to: jsonFile, atomically: true, encoding: .utf8)

        let fileConfig = try VideoRegressionTests.resolveAnalyzerConfig(
            environment: ["TEST_RUNNER_ANALYZER_CONFIG_JSON": jsonFile.path]
        )
        #expect(fileConfig.ballCore.confirmedDisappearanceFrames == 8)
        #expect(fileConfig.ballCore.minStablePresentFrames == 5)

        // 明示 override が環境変数より優先
        var direct = AnalyzerConfig.default
        direct.launch.requiredUpwardMoveFrames = 5
        let resolvedDirect = try VideoRegressionTests.resolveAnalyzerConfig(
            environment: ["ANALYZER_CONFIG_JSON": #"{"launch":{"requiredUpwardMoveFrames":2}}"#],
            override: direct
        )
        #expect(resolvedDirect.launch.requiredUpwardMoveFrames == 5)

        // 不正 JSON はエラー
        #expect(throws: Error.self) {
            _ = try VideoRegressionTests.resolveAnalyzerConfig(
                environment: ["ANALYZER_CONFIG_JSON": "{ invalid json"]
            )
        }
    }

    @Test func customBurstConfigChangesImpactBurstGateBehavior() {
        var customBurst = AnalyzerConfig.Burst.default
        customBurst.originTriggerColorDiff = 0.050

        var defaultGate = VideoAnalyzer.ImpactBurstGate()
        var strictGate = VideoAnalyzer.ImpactBurstGate(config: customBurst)
        let t0 = CMTime(seconds: 0.1, preferredTimescale: 600)
        let dur = customBurst.impactBurstDuration

        // originColorDiff = 0.020: default (0.010) は発火、strict (0.050) は発火しない
        #expect(defaultGate.evaluate(at: t0, duration: dur, originColorDiff: 0.020, trackerColorDiff: 0, hasTrackerColorSample: false) == true)
        #expect(strictGate.evaluate(at: t0, duration: dur, originColorDiff: 0.020, trackerColorDiff: 0, hasTrackerColorSample: false) == false)
    }

    @Test func customBallCoreConfigChangesMonitorInitializationAndDisappearanceCount() {
        var customCore = AnalyzerConfig.BallCore.default
        customCore.initialBallContrast = 0.33
        customCore.confirmedDisappearanceFrames = 2

        let monitor = VideoAnalyzer.BallCoreMonitor(config: customCore)
        #expect(monitor.initialBallContrast == 0.33)
        #expect(monitor.config.confirmedDisappearanceFrames == 2)
    }
}

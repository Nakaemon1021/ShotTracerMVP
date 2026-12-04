//
//  ClubBandTests.swift
//  ShotTracerMVPTests
//
//  クラブ指定「Auto」時のクラブ帯（ClubBand）代表パラメータ導出、
//  境界値・ヒステリシス・フォールバック判定、手動選択時の従来完全一致、
//  および評価動画未配置時の合成データによる自動 vs 手動差分・baseline.json 記録の検証テスト。
//

import Foundation
import Testing
import CoreGraphics
import CoreMedia
@testable import ShotTracerMVP

struct ClubBandTests {

    // MARK: - 1. ClubBand 代表値と境界値が既存 ClubCalibration のみから導出されていること

    @Test func clubBandSpecsAreStrictlyDerivedFromExistingClubCalibration() {
        let driver = ClubCalibration.spec(for: "Driver")
        let threeWood = ClubCalibration.spec(for: "3W")
        let fiveWood = ClubCalibration.spec(for: "5W")
        let sevenIron = ClubCalibration.spec(for: "7I")
        let nineIron = ClubCalibration.spec(for: "9I")
        let pw = ClubCalibration.spec(for: "PW")
        let sw = ClubCalibration.spec(for: "SW")

        let driverBand = ClubCalibration.spec(for: .driver)
        #expect(abs(driverBand.baseSpeed - (driver.baseSpeed + threeWood.baseSpeed) / 2.0) < 1e-12)
        #expect(driverBand.minSpeed == min(driver.minSpeed, threeWood.minSpeed))
        #expect(driverBand.maxSpeed == max(driver.maxSpeed, threeWood.maxSpeed))
        #expect(abs(driverBand.baseLaunchDeg - (driver.baseLaunchDeg + threeWood.baseLaunchDeg) / 2.0) < 1e-12)
        #expect(driverBand.minLaunchDeg == min(driver.minLaunchDeg, threeWood.minLaunchDeg))
        #expect(driverBand.maxLaunchDeg == max(driver.maxLaunchDeg, threeWood.maxLaunchDeg))
        #expect(abs(driverBand.spinRPM - (driver.spinRPM + threeWood.spinRPM) / 2.0) < 1e-12)
        #expect(abs(driverBand.baseCd - (driver.baseCd + threeWood.baseCd) / 2.0) < 1e-12)

        let midBand = ClubCalibration.spec(for: .mid)
        #expect(abs(midBand.baseSpeed - (fiveWood.baseSpeed + sevenIron.baseSpeed) / 2.0) < 1e-12)
        #expect(midBand.minSpeed == min(fiveWood.minSpeed, sevenIron.minSpeed))
        #expect(midBand.maxSpeed == max(fiveWood.maxSpeed, sevenIron.maxSpeed))
        #expect(abs(midBand.baseLaunchDeg - (fiveWood.baseLaunchDeg + sevenIron.baseLaunchDeg) / 2.0) < 1e-12)
        #expect(abs(midBand.spinRPM - (fiveWood.spinRPM + sevenIron.spinRPM) / 2.0) < 1e-12)

        let shortBand = ClubCalibration.spec(for: .short)
        #expect(abs(shortBand.baseSpeed - (nineIron.baseSpeed + pw.baseSpeed + sw.baseSpeed) / 3.0) < 1e-12)
        #expect(shortBand.minSpeed == sw.minSpeed)
        #expect(shortBand.maxSpeed == nineIron.maxSpeed)
        #expect(shortBand.minLaunchDeg == nineIron.minLaunchDeg)
        #expect(shortBand.maxLaunchDeg == sw.maxLaunchDeg)

        let wide = ClubCalibration.wideSpec
        #expect(wide.minSpeed == sw.minSpeed)
        #expect(wide.maxSpeed == driver.maxSpeed)
        #expect(wide.minLaunchDeg == driver.minLaunchDeg)
        #expect(wide.maxLaunchDeg == sw.maxLaunchDeg)

        // AnalyzerConfig.default.clubBand の境界値が隣接番手の中間値と一致すること
        let cfg = AnalyzerConfig.default.clubBand
        #expect(abs(cfg.driverMidSpeedBoundaryMS - (threeWood.baseSpeed + fiveWood.baseSpeed) / 2.0) < 1e-9)
        #expect(abs(cfg.midShortSpeedBoundaryMS - (sevenIron.baseSpeed + nineIron.baseSpeed) / 2.0) < 1e-9)
        #expect(abs(cfg.driverMidLaunchBoundaryDeg - (threeWood.baseLaunchDeg + fiveWood.baseLaunchDeg) / 2.0) < 1e-9)
        #expect(abs(cfg.midShortLaunchBoundaryDeg - (sevenIron.baseLaunchDeg + nineIron.baseLaunchDeg) / 2.0) < 1e-9)
    }

    // MARK: - 2. クラブ帯判定（基準番手・境界値・ヒステリシス・フォールバック）

    @Test func classifierResolvesExpectedBandForAllSevenStandardClubs() {
        for club in ClubCalibration.allManualClubs {
            let spec = ClubCalibration.spec(for: club)
            let expectedBand = ClubBand.expectedBand(forClub: club)
            let res = ClubBandClassifier.classify(
                provisionalSpeedMS: spec.baseSpeed,
                provisionalLaunchDeg: spec.baseLaunchDeg,
                observationFrameCount: 4,
                previousBand: nil
            )
            #expect(res.resolvedBand == expectedBand, "\(club) が期待帯 \(String(describing: expectedBand)) に分類されること")
            #expect(!res.usedWideFallback)
            #expect(res.fallbackReason == nil)
            #expect(res.confidence >= AnalyzerConfig.default.clubBand.minConfidenceForBandLock)
        }
    }

    @Test func classifierFallsBackWhenObservationsInsufficientOrBoundaryAmbiguous() {
        let cfg = AnalyzerConfig.default.clubBand

        // 1. 観測フレーム不足（0フレーム / 1フレーム）→ wide フォールバック
        let zeroObs = ClubBandClassifier.classify(
            provisionalSpeedMS: 60.5,
            provisionalLaunchDeg: 13.0,
            observationFrameCount: 0
        )
        #expect(zeroObs.resolvedBand == nil)
        #expect(zeroObs.usedWideFallback)
        #expect(zeroObs.fallbackReason == .insufficientObservations)
        #expect(zeroObs.confidence == 0.0)

        let oneObs = ClubBandClassifier.classify(
            provisionalSpeedMS: 45.2,
            provisionalLaunchDeg: 18.8,
            observationFrameCount: 1
        )
        #expect(oneObs.resolvedBand == nil)
        #expect(oneObs.usedWideFallback)
        #expect(oneObs.fallbackReason == .insufficientObservations)

        // 2. driver/mid 境界直上（前回帯なし）→ 曖昧として wide フォールバック
        let dmBoundary = ClubBandClassifier.classify(
            provisionalSpeedMS: cfg.driverMidSpeedBoundaryMS,
            provisionalLaunchDeg: cfg.driverMidLaunchBoundaryDeg,
            observationFrameCount: 4,
            previousBand: nil
        )
        #expect(dmBoundary.resolvedBand == nil)
        #expect(dmBoundary.usedWideFallback)
        #expect(dmBoundary.fallbackReason == .ambiguousBoundary)

        // 3. mid/short 境界直上（前回帯なし）→ 曖昧として wide フォールバック
        let msBoundary = ClubBandClassifier.classify(
            provisionalSpeedMS: cfg.midShortSpeedBoundaryMS,
            provisionalLaunchDeg: cfg.midShortLaunchBoundaryDeg,
            observationFrameCount: 4,
            previousBand: nil
        )
        #expect(msBoundary.resolvedBand == nil)
        #expect(msBoundary.usedWideFallback)
        #expect(msBoundary.fallbackReason == .ambiguousBoundary)

        // 4. 初速（Driver相当 60 m/s）と打ち出し角（PW相当 25°）が大きく逆向きに矛盾 → wide フォールバック
        let contradictory = ClubBandClassifier.classify(
            provisionalSpeedMS: 60.0,
            provisionalLaunchDeg: 25.0,
            observationFrameCount: 4,
            previousBand: nil
        )
        #expect(contradictory.resolvedBand == nil)
        #expect(contradictory.usedWideFallback)
        #expect(contradictory.fallbackReason == .ambiguousBoundary)
    }

    @Test func classifierAppliesHysteresisAtBandBoundariesAndAllowsTrueClubSwitch() {
        let cfg = AnalyzerConfig.default.clubBand

        // driver/mid 境界直上: 前回が driver なら driver 維持、mid なら mid 維持
        let stayDriver = ClubBandClassifier.classify(
            provisionalSpeedMS: cfg.driverMidSpeedBoundaryMS,
            provisionalLaunchDeg: cfg.driverMidLaunchBoundaryDeg,
            observationFrameCount: 4,
            previousBand: .driver
        )
        #expect(stayDriver.resolvedBand == .driver)
        #expect(!stayDriver.usedWideFallback)

        let stayMidFromDM = ClubBandClassifier.classify(
            provisionalSpeedMS: cfg.driverMidSpeedBoundaryMS,
            provisionalLaunchDeg: cfg.driverMidLaunchBoundaryDeg,
            observationFrameCount: 4,
            previousBand: .mid
        )
        #expect(stayMidFromDM.resolvedBand == .mid)
        #expect(!stayMidFromDM.usedWideFallback)

        // mid/short 境界直上: 前回が mid なら mid 維持、short なら short 維持
        let stayMidFromMS = ClubBandClassifier.classify(
            provisionalSpeedMS: cfg.midShortSpeedBoundaryMS,
            provisionalLaunchDeg: cfg.midShortLaunchBoundaryDeg,
            observationFrameCount: 4,
            previousBand: .mid
        )
        #expect(stayMidFromMS.resolvedBand == .mid)

        let stayShort = ClubBandClassifier.classify(
            provisionalSpeedMS: cfg.midShortSpeedBoundaryMS,
            provisionalLaunchDeg: cfg.midShortLaunchBoundaryDeg,
            observationFrameCount: 4,
            previousBand: .short
        )
        #expect(stayShort.resolvedBand == .short)

        // 前回が driver でも実際に 5W 相当の打球が来れば mid へ遷移すること
        let fiveWoodSpec = ClubCalibration.spec(for: "5W")
        let switchedToMid = ClubBandClassifier.classify(
            provisionalSpeedMS: fiveWoodSpec.baseSpeed,
            provisionalLaunchDeg: fiveWoodSpec.baseLaunchDeg,
            observationFrameCount: 4,
            previousBand: .driver
        )
        #expect(switchedToMid.resolvedBand == .mid)

        // ViewModel で手動クラブへ切り替えた場合はヒステリシス履歴がクリアされること
        let vm = MeasurementViewModel()
        let driverSamples = Self.forwardProjectSyntheticTrajectory(forClub: "Driver")
        vm.simulatePostImpactTrackingForTesting(
            startPoint: driverSamples[0].point,
            samples: driverSamples,
            isVideoMode: true,
            club: MeasurementViewModel.autoClubOption
        )
        defer { vm.finishTracerRevealImmediately() }
        #expect(vm.lastResolvedClubBand == .driver)
        #expect(vm.metrics.resolvedClubBand == .driver)
        #expect(vm.metrics.clubBandConfidence != nil)

        vm.selectedClub = "7I"
        #expect(vm.lastResolvedClubBand == nil)
    }

    // MARK: - 3. 手動選択時の出力が変更前と完全一致すること

    @Test func manualClubSelectionProducesExactLegacyOutputAcrossAllClubs() {
        let measuredSamples: [CGPoint] = [
            CGPoint(x: 0.6438, y: 0.8600),
            CGPoint(x: 0.6422, y: 0.6750),
            CGPoint(x: 0.6410, y: 0.5600),
            CGPoint(x: 0.6400, y: 0.4700)
        ]
        let sampleTimes: [Double] = [0.0, 0.033, 0.067, 0.100]

        for club in MeasurementViewModel.supportedClubs {
            // ケースA: 実測座標列（横画面・ズーム1.2x）
            let inputMeasured = MeasurementViewModel.BallisticSimulationInput(
                measuredPoints: measuredSamples,
                measuredDurationSeconds: 0.100,
                club: club,
                horizontalFOVDegrees: 68.0,
                zoomScale: 1.2,
                isPortraitSpace: false,
                sampleTimesSeconds: sampleTimes,
                isSyntheticFallback: false
            )
            let actual = MeasurementViewModel.simulate3DLaserTrajectory(inputMeasured)
            let legacy = Self.legacyReferenceManualSimulation(inputMeasured)

            #expect(actual.metrics.carryYards == legacy.carryYards)
            #expect(actual.metrics.ballSpeedMS == legacy.ballSpeedMS)
            #expect(actual.metrics.launchDeg == legacy.launchDeg)
            #expect(actual.metrics.directionDeg == legacy.directionDeg)
            #expect(actual.metrics.apexFeet == legacy.apexFeet)
            #expect(actual.hangTimeSeconds == legacy.hangTimeSeconds)
            #expect(actual.trajectoryPoints == legacy.trajectoryPoints)
            #expect(actual.metrics.resolvedClubBand == nil)
            #expect(actual.metrics.clubBandConfidence == nil)
            #expect(actual.clubBandResolution == nil)

            // ケースB: 合成フォールバック（縦画面）
            let inputFallback = MeasurementViewModel.BallisticSimulationInput(
                measuredPoints: [CGPoint(x: 0.50, y: 0.85), CGPoint(x: 0.50, y: 0.795)],
                measuredDurationSeconds: 1.0 / 60.0,
                club: club,
                horizontalFOVDegrees: 68.0,
                zoomScale: 1.0,
                isPortraitSpace: true,
                isSyntheticFallback: true
            )
            let actualFallback = MeasurementViewModel.simulate3DLaserTrajectory(inputFallback)
            let legacyFallback = Self.legacyReferenceManualSimulation(inputFallback)

            #expect(actualFallback.metrics.carryYards == legacyFallback.carryYards)
            #expect(actualFallback.metrics.ballSpeedMS == legacyFallback.ballSpeedMS)
            #expect(actualFallback.metrics.launchDeg == legacyFallback.launchDeg)
            #expect(actualFallback.trajectoryPoints == legacyFallback.trajectoryPoints)
            #expect(actualFallback.clubBandResolution == nil)
        }
    }

    // MARK: - 4. 自動 vs 手動の比較と baseline.json 記録（実動画未配置のため合成データで代替）

    @Test func syntheticAutoVsManualComparisonAndBaselineRecording() throws {
        // 現状 TestVideos/ には評価動画が未配置であることを明示確認し、
        // 全7番手の物理順投影による合成トラジェクトリで Auto vs Manual 比較および baseline.json 記録を検証する。
        let hasRealVideos = VideoRegressionTests.hasConfiguredTestVideos()
        if !hasRealVideos {
            print("ℹ️ [ClubBandTests] TestVideos/ に評価動画が未配置のため、合成弾道データ（全7番手）で Auto vs Manual 比較および baseline.json 記録を代替検証します。")
        }

        var syntheticSamples: [VideoRegressionTests.AutoVsManualShotSample] = []
        for club in ClubCalibration.allManualClubs {
            let projected = Self.forwardProjectSyntheticTrajectory(forClub: club)
            let timedPoints = projected.map {
                VideoAnalyzer.TimedPoint(
                    point: $0.point,
                    presentationTime: CMTime(seconds: $0.timeSeconds, preferredTimescale: 600),
                    isSynthetic: false
                )
            }
            syntheticSamples.append(
                .init(
                    club: club,
                    trajectory: timedPoints,
                    nominalFPS: 60.0,
                    isPortraitSpace: false
                )
            )
        }

        let comparison = try #require(
            VideoRegressionTests.evaluateAutoVsManualClubComparison(
                samples: syntheticSamples,
                clubBandConfig: .default,
                isSyntheticSubstitute: !hasRealVideos
            )
        )

        #expect(comparison.comparedShotCount == 7)
        #expect(comparison.isSyntheticSubstitute == !hasRealVideos)
        #expect((comparison.clubBandMatchRate ?? 0.0) >= 6.0 / 7.0)
        #expect((comparison.fallbackRate ?? 1.0) == 0.0)
        #expect((comparison.meanClubBandConfidence ?? 0.0) >= AnalyzerConfig.default.clubBand.minConfidenceForBandLock)
        #expect((comparison.meanAbsCarryDiffYards ?? 999.0) < 18.0)
        #expect((comparison.meanAbsBallSpeedDiffMS ?? 999.0) < 3.5)
        #expect((comparison.meanAbsLaunchDiffDeg ?? 999.0) < 2.5)

        // UPDATE_BASELINE=1 相当で baseline.json に記録し、再読み込みで完全一致することを確認
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClubBandBaseline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let evalSummary = VideoRegressionTests.AggregateMetrics(
            label: "EVAL_SYNTHETIC",
            totalVideos: 7,
            positiveVideos: 7,
            negativeVideos: 0,
            shotDetectionSuccessRate: 1.0,
            falsePositiveRate: nil,
            meanTrajectoryErrorPx: 0.0,
            meanTrackedFrameCount: 4.0,
            meanProcessingTimeSeconds: 0.01,
            totalProcessingTimeSeconds: 0.07
        )

        try VideoRegressionTests.processBaseline(
            evalSummary: evalSummary,
            videoDirectoryURL: tempDir,
            autoVsManualClubComparison: comparison,
            environment: ["UPDATE_BASELINE": "1"]
        )

        let loaded = try #require(try VideoRegressionTests.loadBaseline(videoDirectoryURL: tempDir))
        #expect(loaded.baseline.autoVsManualClubComparison == comparison)
    }

    // MARK: - Helpers（物理順投影による合成観測生成 ＆ 変更前の手動推定リファレンス実装）

    /// 指定番手の基準パラメータ（baseSpeed, baseLaunchDeg, spinRPM, baseCd）からカメラ画面上の正規化2D観測列を順投影で生成する。
    private static func forwardProjectSyntheticTrajectory(
        forClub club: String,
        origin: CGPoint = CGPoint(x: 0.50, y: 0.86),
        horizontalFOVDegrees: Double = 68.0,
        isPortraitSpace: Bool = false
    ) -> [(point: CGPoint, timeSeconds: Double)] {
        let spec = ClubCalibration.spec(for: club)
        let cal = MeasurementViewModel.CameraCalibrationConfig.standard
        let tanHalfLong = tan((horizontalFOVDegrees * .pi / 180.0) / 2.0)
        let tanHalfY = isPortraitSpace ? tanHalfLong : (tanHalfLong * 9.0 / 16.0)

        let g = 9.80665
        let rho = 1.204
        let mass = 0.04593
        let radius = 0.021335
        let aeroConst = 0.5 * rho * (.pi * radius * radius) / mass
        let omegaSpin0 = spec.spinRPM * 2.0 * .pi / 60.0

        let v0 = spec.baseSpeed
        let thRad = spec.baseLaunchDeg * .pi / 180.0
        let vy0 = v0 * sin(thRad)
        let vz0 = v0 * cos(thRad)
        let s0 = (radius * omegaSpin0) / max(v0, 1.0)
        let cl0 = min(0.355, (0.55 * s0) / (0.18 + s0))
        let cd0 = spec.baseCd + 0.21 * s0 + 0.06 * s0 * s0
        let ay0 = aeroConst * v0 * (cl0 * vz0 - cd0 * vy0) - g
        let az0 = -aeroConst * v0 * (cd0 * vz0 + cl0 * vy0)

        var result: [(point: CGPoint, timeSeconds: Double)] = [(origin, 0.0)]
        let frameTimes: [Double] = [1.0 / 60.0, 2.0 / 60.0, 3.0 / 60.0, 4.0 / 60.0]
        for tk in frameTimes {
            let yPred = max(0.0, vy0 * tk + 0.5 * ay0 * tk * tk)
            let zPred = max(0.05, vz0 * tk + 0.5 * az0 * tk * tk)
            let dEta = (yPred + cal.horizonTangent * zPred) / (cal.standbackMeters + zPred)
            let py = origin.y - CGFloat(dEta / (2.0 * tanHalfY))
            result.append((CGPoint(x: origin.x, y: py), tk))
        }
        return result
    }

    /// 変更前の手動クラブ選択アルゴリズムと完全同一のリファレンス計算（回帰一致検証用）。
    private static func legacyReferenceManualSimulation(
        _ input: MeasurementViewModel.BallisticSimulationInput
    ) -> (
        trajectoryPoints: [CGPoint],
        carryYards: Double,
        ballSpeedMS: Double,
        launchDeg: Double,
        directionDeg: Double,
        apexFeet: Double,
        hangTimeSeconds: Double
    ) {
        let firstPt = input.measuredPoints.first!
        let lastPt = input.measuredPoints.last!
        let dtMeasured = max(1.0 / 240.0, min(0.50, input.measuredDurationSeconds))

        let fovDeg = min(110.0, max(35.0, input.horizontalFOVDegrees))
        let zoom = max(1.0, Double(input.zoomScale))
        let tanHalfLong = tan((fovDeg * .pi / 180.0) / 2.0) / zoom
        let tanHalfX = input.isPortraitSpace ? (tanHalfLong * 9.0 / 16.0) : tanHalfLong
        let tanHalfY = input.isPortraitSpace ? tanHalfLong : (tanHalfLong * 9.0 / 16.0)

        let g = 9.80665
        let rho = 1.204
        let mass = 0.04593
        let radius = 0.021335
        let area = Double.pi * radius * radius
        let aeroConst = 0.5 * rho * area / mass

        let spec = ClubCalibration.spec(for: input.club)
        let omegaSpin0 = spec.spinRPM * 2.0 * .pi / 60.0

        let sampleCount = input.measuredPoints.count
        var postImpactTimes: [Double] = []
        if let rawTimes = input.sampleTimesSeconds,
           rawTimes.count == sampleCount,
           let t0 = rawTimes.first {
            var validMonotonic = true
            var prev = 0.0
            var parsed: [Double] = []
            for idx in 1..<sampleCount {
                let rel = rawTimes[idx] - t0
                if rel <= prev + 0.001 || rel > 0.60 {
                    validMonotonic = false
                    break
                }
                prev = rel
                parsed.append(rel)
            }
            if validMonotonic {
                postImpactTimes = parsed
            }
        }
        if postImpactTimes.isEmpty {
            let denom = Double(max(1, sampleCount - 1))
            for idx in 1..<sampleCount {
                postImpactTimes.append(dtMeasured * Double(idx) / denom)
            }
        }

        let ballSpeedMS: Double
        let launchDeg: Double
        let azimuthRad: Double

        if input.isSyntheticFallback {
            ballSpeedMS = spec.baseSpeed
            launchDeg = spec.baseLaunchDeg
            azimuthRad = 0.0
        } else {
            let cameraCalibration = MeasurementViewModel.CameraCalibrationConfig.standard
            var obsTimes: [Double] = []
            var obsDXi: [Double] = []
            var obsDEta: [Double] = []
            for idx in 1..<sampleCount {
                let pt = input.measuredPoints[idx]
                let tk = max(1.0 / 240.0, min(0.50, postImpactTimes[idx - 1]))
                let dXi = Double(pt.x - firstPt.x) * 2.0 * tanHalfX
                let dEta = max(0.002, Double(firstPt.y - pt.y) * 2.0 * tanHalfY)
                obsTimes.append(tk)
                obsDXi.append(dXi)
                obsDEta.append(dEta)
            }

            let sigmaV = max(3.5, (spec.maxSpeed - spec.minSpeed) * 0.28)
            let sigmaTheta = max(1.8, (spec.maxLaunchDeg - spec.minLaunchDeg) * 0.30)
            let obsWeight = obsTimes.count >= 2 ? 1.65 : 1.05
            let huberDelta = 2.2

            func evaluateMAPCost(vCand: Double, thetaCandDeg: Double) -> Double {
                let thRad = thetaCandDeg * .pi / 180.0
                let vy0 = vCand * sin(thRad)
                let vz0 = vCand * cos(thRad)
                let s0 = (radius * omegaSpin0) / max(vCand, 1.0)
                let cl0 = min(0.355, (0.55 * s0) / (0.18 + s0))
                let cd0 = spec.baseCd + 0.21 * s0 + 0.06 * s0 * s0
                let ay0 = aeroConst * vCand * (cl0 * vz0 - cd0 * vy0) - g
                let az0 = -aeroConst * vCand * (cd0 * vz0 + cl0 * vy0)

                var obsLossSum = 0.0
                for k in 0..<obsTimes.count {
                    let tk = obsTimes[k]
                    let yPred = max(0.0, vy0 * tk + 0.5 * ay0 * tk * tk)
                    let zPred = max(0.05, vz0 * tk + 0.5 * az0 * tk * tk)
                    let dEtaPred = (yPred + cameraCalibration.horizonTangent * zPred) /
                        (cameraCalibration.standbackMeters + zPred)
                    let sigmaEta = 0.024 + 0.14 * tk
                    let u = abs(dEtaPred - obsDEta[k]) / sigmaEta
                    let huber = u <= huberDelta
                        ? (0.5 * u * u)
                        : (huberDelta * (u - 0.5 * huberDelta))
                    obsLossSum += huber
                }
                let meanObsLoss = obsLossSum / Double(max(1, obsTimes.count))
                let dv = (vCand - spec.baseSpeed) / sigmaV
                let dth = (thetaCandDeg - spec.baseLaunchDeg) / sigmaTheta
                let priorLoss = 0.5 * (dv * dv + dth * dth)
                return obsWeight * meanObsLoss + priorLoss
            }

            let coarseStepsV = 14
            let coarseStepsTheta = 12
            let stepV = (spec.maxSpeed - spec.minSpeed) / Double(coarseStepsV)
            let stepTheta = (spec.maxLaunchDeg - spec.minLaunchDeg) / Double(coarseStepsTheta)

            var bestV = spec.baseSpeed
            var bestTheta = spec.baseLaunchDeg
            var bestCost = evaluateMAPCost(vCand: bestV, thetaCandDeg: bestTheta)

            for iv in 0...coarseStepsV {
                let vCand = spec.minSpeed + Double(iv) * stepV
                for it in 0...coarseStepsTheta {
                    let thCand = spec.minLaunchDeg + Double(it) * stepTheta
                    let c = evaluateMAPCost(vCand: vCand, thetaCandDeg: thCand)
                    if c < bestCost {
                        bestCost = c
                        bestV = vCand
                        bestTheta = thCand
                    }
                }
            }

            let fineMinV = max(spec.minSpeed, bestV - stepV)
            let fineMaxV = min(spec.maxSpeed, bestV + stepV)
            let fineMinTheta = max(spec.minLaunchDeg, bestTheta - stepTheta)
            let fineMaxTheta = min(spec.maxLaunchDeg, bestTheta + stepTheta)
            let fineSteps = 8
            for iv in 0...fineSteps {
                let vCand = fineMinV + (fineMaxV - fineMinV) * Double(iv) / Double(fineSteps)
                for it in 0...fineSteps {
                    let thCand = fineMinTheta + (fineMaxTheta - fineMinTheta) * Double(it) / Double(fineSteps)
                    let c = evaluateMAPCost(vCand: vCand, thetaCandDeg: thCand)
                    if c < bestCost {
                        bestCost = c
                        bestV = vCand
                        bestTheta = thCand
                    }
                }
            }

            ballSpeedMS = min(spec.maxSpeed, max(spec.minSpeed, bestV))
            launchDeg = min(spec.maxLaunchDeg, max(spec.minLaunchDeg, bestTheta))

            let thFit = launchDeg * .pi / 180.0
            let vyFit = ballSpeedMS * sin(thFit)
            let vzFit = ballSpeedMS * cos(thFit)
            let sFit = (radius * omegaSpin0) / max(ballSpeedMS, 1.0)
            let clFit = min(0.355, (0.55 * sFit) / (0.18 + sFit))
            let cdFit = spec.baseCd + 0.21 * sFit + 0.06 * sFit * sFit
            let azFit = -aeroConst * ballSpeedMS * (cdFit * vzFit + clFit * vyFit)

            var azNum = 0.0
            var azDen = 6.5
            for k in 0..<obsTimes.count {
                let tk = obsTimes[k]
                let zPred = max(0.05, vzFit * tk + 0.5 * azFit * tk * tk)
                let zFrac = zPred / (cameraCalibration.standbackMeters + zPred)
                let sigmaXi = 0.020 + 0.10 * tk
                let w = 1.0 / (sigmaXi * sigmaXi)
                azNum += w * zFrac * obsDXi[k]
                azDen += w * zFrac * zFrac
            }
            let maxAzimuth = 14.0 * .pi / 180.0
            azimuthRad = min(maxAzimuth, max(-maxAzimuth, atan(azNum / max(azDen, 1e-4))))
        }

        // 後半の3Dシミュレーション・2D投影は MeasurementViewModel.simulate3DLaserTrajectory と同一だが、
        // 独自に積分して完全一致を照合する
        struct State3D {
            let t: Double; let x: Double; let y: Double; let z: Double
            let vx: Double; let vy: Double; let vz: Double
        }
        let launchRad = launchDeg * .pi / 180.0
        let directionDeg = azimuthRad * 180.0 / .pi
        let spinTilt = min(12.0 * .pi / 180.0, max(-12.0 * .pi / 180.0, azimuthRad * 0.45))

        let dt = 1.0 / 120.0
        var t = 0.0, x = 0.0, y = 0.0, z = 0.0
        var vx = ballSpeedMS * cos(launchRad) * sin(azimuthRad)
        var vy = ballSpeedMS * sin(launchRad)
        var vz = ballSpeedMS * cos(launchRad) * cos(azimuthRad)
        var samples: [State3D] = [State3D(t: 0, x: 0, y: 0, z: 0, vx: vx, vy: vy, vz: vz)]
        var maxY3D = 0.0

        for _ in 1...960 {
            let prevT = t, prevX = x, prevY = y, prevZ = z
            let v = max(hypot(vx, hypot(vy, vz)), 0.5)
            let vh = max(hypot(vx, vz), 0.1)
            let omegaSpin = omegaSpin0 * exp(-t / 24.0)
            let spinRatio = (radius * omegaSpin) / max(v, 1.0)
            let cl = min(0.355, (0.55 * spinRatio) / (0.18 + spinRatio))
            let lowSpeedDrag = v < 26.0 ? (26.0 - v) * 0.0014 : 0.0
            let cd = spec.baseCd + lowSpeedDrag + 0.21 * spinRatio + 0.06 * spinRatio * spinRatio
            let dragFactor = aeroConst * cd * v
            let liftMag = aeroConst * cl * v
            let ax = -dragFactor * vx + liftMag * v * sin(spinTilt) * 0.35
            let ay = -dragFactor * vy + liftMag * vh * cos(spinTilt) - g
            let az = -dragFactor * vz - liftMag * vy * (vz / vh) * cos(spinTilt)
            vx += ax * dt; vy += ay * dt; vz = max(0.5, vz + az * dt)
            t += dt; x += vx * dt; y += vy * dt; z += vz * dt
            if y > maxY3D { maxY3D = y }
            if t > 0.35 && y <= 0.0 {
                let denom = max(prevY - y, 1e-6)
                let frac = min(1.0, max(0.0, prevY / denom))
                samples.append(State3D(
                    t: prevT + frac * dt,
                    x: prevX + frac * (x - prevX),
                    y: 0.0,
                    z: prevZ + frac * (z - prevZ),
                    vx: vx, vy: vy, vz: vz
                ))
                break
            }
            samples.append(State3D(t: t, x: x, y: y, z: z, vx: vx, vy: vy, vz: vz))
        }

        let landState = samples.last!
        let carryMeters = hypot(landState.x, landState.z)
        let carryYards = max(5.0, min(320.0, carryMeters * 1.09361))
        let apexFeet = max(1.0, min(145.0, maxY3D * 3.28084))
        let hangTimeSeconds = min(6.8, max(1.2, landState.t))

        let perspectiveDepthMeters = 13.5
        let targetAnchorTime = min(dtMeasured, landState.t * 0.18)
        var mIdx = 0
        for (idx, s) in samples.enumerated() where s.t <= targetAnchorTime {
            mIdx = idx
        }
        mIdx = min(mIdx, max(0, samples.count - 3))
        let anchor = samples[mIdx]

        let y0 = Double(firstPt.y)
        let xm = Double(lastPt.x)
        let ym = Double(lastPt.y)

        let dZLand = max(landState.z - anchor.z, 5.0)
        let wLand = 1.0 + dZLand / perspectiveDepthMeters
        let distRatio = landState.z / (landState.z + perspectiveDepthMeters)

        let fairwayLift = min(0.36, max(0.10, max(0.0, y0 - 0.48) * 0.82))
        let yLandTarget = min(0.90, max(0.32, y0 - fairwayLift * distRatio))

        let normApex = min(1.30, max(0.30, maxY3D / 22.0))
        let desiredRise = 0.28 + 0.36 * normApex
        let minCeiling = min(0.10, max(0.04, ym - 0.03))
        let yApexTarget = max(
            minCeiling,
            min(ym - 0.03, min(yLandTarget - 0.08, y0 - desiredRise))
        )

        let tailIndices = Array((mIdx + 1)..<samples.count)
        var gVals: [Double] = []
        var bVals: [Double] = []
        var maxGIdx = 0
        var maxGVal = -Double.infinity

        for (localIdx, sampleIdx) in tailIndices.enumerated() {
            let s = samples[sampleIdx]
            let dY = s.y - anchor.y
            let dZ = max(0.0, s.z - anchor.z)
            let w = 1.0 + dZ / perspectiveDepthMeters
            let gVal = (dY + anchor.y * (dZ / dZLand)) / w
            let bVal = (ym - yLandTarget) * wLand * (dZ / (dZLand * w))
            gVals.append(gVal)
            bVals.append(bVal)
            if gVal > maxGVal {
                maxGVal = gVal
                maxGIdx = localIdx
            }
        }

        var ky: Double = 0.012
        if !gVals.isEmpty {
            ky = max(
                0.002,
                ((ym - yApexTarget) - bVals[maxGIdx]) / max(gVals[maxGIdx], 1e-4)
            )
            for _ in 0..<2 {
                var bestIdx = maxGIdx
                var bestRise = -Double.infinity
                for i in gVals.indices {
                    let rise = ky * gVals[i] + bVals[i]
                    if rise > bestRise {
                        bestRise = rise
                        bestIdx = i
                    }
                }
                if gVals[bestIdx] > 1e-4 {
                    ky = max(
                        0.002,
                        ((ym - yApexTarget) - bVals[bestIdx]) / gVals[bestIdx]
                    )
                }
            }
        }

        let vzmSafe = max(anchor.vz, 1.0)
        let upwardRate0 = max(
            0.08,
            ky * (anchor.vy + anchor.y * (vzmSafe / dZLand)) +
                (ym - yLandTarget) * wLand * (vzmSafe / dZLand)
        )
        let measuredRise = max(0.008, Double(firstPt.y - lastPt.y))
        let screenSlopeXY = min(
            0.45,
            max(-0.45, Double(lastPt.x - firstPt.x) / measuredRise)
        )

        var predictedPoints = input.measuredPoints
        for (localIdx, sampleIdx) in tailIndices.enumerated() {
            let isLastSample = (sampleIdx == samples.count - 1)
            if !isLastSample && (localIdx % 2 == 1) {
                continue
            }
            let s = samples[sampleIdx]
            let dZ = max(0.0, s.z - anchor.z)
            let w = 1.0 + dZ / perspectiveDepthMeters
            let perspectiveProgress = min(1.0, max(0.0, (dZ / w) / max(dZLand / wLand, 1e-4)))

            let predY = ym - (ky * gVals[localIdx] + bVals[localIdx])
            let lateralLaser = screenSlopeXY * upwardRate0 * (dZ / (vzmSafe * w))
            let lateralSpinCurve = sin(spinTilt) * 0.025 * pow(perspectiveProgress, 2.0)
            let predX = xm + lateralLaser + lateralSpinCurve

            if predX < -0.08 || predX > 1.08 || predY < -0.10 {
                break
            }
            let pt = CGPoint(x: predX, y: min(0.96, predY))
            if let prev = predictedPoints.last,
               hypot(pt.x - prev.x, pt.y - prev.y) < 0.0008 && !isLastSample {
                continue
            }
            predictedPoints.append(pt)
        }

        return (
            trajectoryPoints: predictedPoints,
            carryYards: carryYards,
            ballSpeedMS: ballSpeedMS,
            launchDeg: launchDeg,
            directionDeg: directionDeg,
            apexFeet: apexFeet,
            hangTimeSeconds: hangTimeSeconds
        )
    }
}

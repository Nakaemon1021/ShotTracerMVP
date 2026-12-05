//
//  ShotTracerMVPTests.swift
//  ShotTracerMVPTests
//
//  Created by 中江 宏仁 on 2026/02/07.
//

import Foundation
import UIKit
import Testing
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import Vision
@testable import ShotTracerMVP

@MainActor
struct ShotTracerMVPTests {

    @Test func manualTapNormalizesLiveCameraCoordinates() {
        let vm = MeasurementViewModel()
        let containerSize = CGSize(width: 400, height: 225)
        let tapPixel = CGPoint(x: 200, y: 180)

        vm.armTracking(atPixelPoint: tapPixel, in: containerSize)

        #expect(vm.aimPointNormalized == CGPoint(x: 0.5, y: 0.8))
        #expect(vm.lockedBallCenter == CGPoint(x: 0.5, y: 0.8))
        if let box = vm.debugBoundingBoxNormalized {
            #expect(abs(box.midX - 0.5) < 0.0001)
            #expect(abs(box.midY - 0.8) < 0.0001)
            #expect(box.width <= 1.0 && box.height <= 1.0)
        } else {
            Issue.record("debugBoundingBoxNormalized should be set")
        }
    }

    @Test func preferredTransformOrientationAndBufferMapping() {
        // iPhone縦撮り (90° CW): a=0, b=1, c=-1, d=0
        let portraitTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        let orientation = MeasurementViewModel.cgImageOrientation(from: portraitTransform)
        #expect(orientation == .right)

        // 正立画面で中央下部 (dx=0.5, dy=0.75 -> Vision vx=0.5, vy=0.25)
        let rawPt = MeasurementViewModel.rawBufferPoint(
            fromVisionPoint: CGPoint(x: 0.5, y: 0.25),
            orientation: orientation
        )
        #expect(abs(rawPt.x - 0.75) < 0.0001)
        #expect(abs(rawPt.y - 0.5) < 0.0001)

        // 横撮り標準 (.up)
        let landscapeOrientation = MeasurementViewModel.cgImageOrientation(from: .identity)
        #expect(landscapeOrientation == .up)
        let rawLandscapePt = MeasurementViewModel.rawBufferPoint(
            fromVisionPoint: CGPoint(x: 0.4, y: 0.3),
            orientation: landscapeOrientation
        )
        #expect(abs(rawLandscapePt.x - 0.4) < 0.0001)
        #expect(abs(rawLandscapePt.y - 0.7) < 0.0001)
    }

    @Test func retappingWhileArmedUpdatesTargetPosition() {
        let vm = MeasurementViewModel()
        let containerSize = CGSize(width: 400, height: 225)

        // 1回目のタップで .armed に遷移
        vm.armTracking(atPixelPoint: CGPoint(x: 200, y: 180), in: containerSize)
        #expect(vm.phase == .armed)
        #expect(vm.lockedBallCenter == CGPoint(x: 0.5, y: 0.8))

        // .armed 状態での再タップでターゲット位置が更新されること
        vm.armTracking(atPixelPoint: CGPoint(x: 100, y: 135), in: containerSize)
        #expect(vm.phase == .armed)
        #expect(vm.aimPointNormalized == CGPoint(x: 0.25, y: 0.6))
        #expect(vm.lockedBallCenter == CGPoint(x: 0.25, y: 0.6))
    }

    @Test func retappingDuringAutoModePreservesContinuousMode() {
        let vm = MeasurementViewModel()
        let containerSize = CGSize(width: 400, height: 225)

        vm.startAutoMode()
        #expect(vm.isContinuousAutoMode == true)

        // 自動モード中に位置訂正タップを行っても連続モードが維持されること
        vm.armTracking(atPixelPoint: CGPoint(x: 180, y: 160), in: containerSize)
        #expect(vm.phase == .armed)
        #expect(vm.isContinuousAutoMode == true)

        // 明示的リセットでは解除されること
        vm.resetTracer()
        #expect(vm.isContinuousAutoMode == false)
    }

    @Test func impactBurstGatePreventsPostBurstAndContinuousRetriggers() {
        var gate = MeasurementViewModel.ImpactBurstGate()
        let burstDuration = CMTime(value: 3, timescale: 10) // 0.30s
        func pts(_ seconds: Double) -> CMTime {
            CMTime(seconds: seconds, preferredTimescale: 600)
        }

        // 4フレーム安定させて追跡色トリガーを武装させる
        for i in 0..<4 {
            let triggered = gate.evaluate(
                at: pts(Double(i) * 0.03),
                duration: burstDuration,
                originColorDiff: 0.002,
                trackerColorDiff: 0.005,
                hasTrackerColorSample: true
            )
            #expect(triggered == false)
        }
        #expect(gate.canTriggerTrackerBurst == true)

        // 1. 追跡対象の色急変でバースト開始（t = 0.20s -> 0.50s）
        let firstTrigger = gate.evaluate(
            at: pts(0.20),
            duration: burstDuration,
            originColorDiff: 0.003,
            trackerColorDiff: 0.12,
            hasTrackerColorSample: true
        )
        #expect(firstTrigger == true)

        // 2. バースト中にボールが消えて原点色が変化（t = 0.25s）
        let duringBurst = gate.evaluate(
            at: pts(0.25),
            duration: burstDuration,
            originColorDiff: 0.035,
            trackerColorDiff: 0.10,
            hasTrackerColorSample: true
        )
        #expect(duringBurst == false)

        // 3. バースト終了直後（t = 0.52s）：原点色変化が続いても追跡色が暴れても再発火しないこと
        let afterBurstOriginHigh = gate.evaluate(
            at: pts(0.52),
            duration: burstDuration,
            originColorDiff: 0.035,
            trackerColorDiff: 0.11,
            hasTrackerColorSample: true
        )
        #expect(afterBurstOriginHigh == false)

        // 4. 連続して trackerColorDiff >= 0.08 が続いても安定復帰なしでは再発火しないこと
        let repeatedTurbulence = gate.evaluate(
            at: pts(0.56),
            duration: burstDuration,
            originColorDiff: 0.035,
            trackerColorDiff: 0.09,
            hasTrackerColorSample: true
        )
        #expect(repeatedTurbulence == false)

        // 5. 原点色が2フレーム安定復帰すれば次の本ショットで再発火できること
        _ = gate.evaluate(at: pts(0.60), duration: burstDuration, originColorDiff: 0.003, trackerColorDiff: 0.01, hasTrackerColorSample: true)
        _ = gate.evaluate(at: pts(0.64), duration: burstDuration, originColorDiff: 0.003, trackerColorDiff: 0.01, hasTrackerColorSample: true)
        let realImpact = gate.evaluate(
            at: pts(0.68),
            duration: burstDuration,
            originColorDiff: 0.025,
            trackerColorDiff: 0.02,
            hasTrackerColorSample: true
        )
        #expect(realImpact == true)
    }

    @Test func defaultClubAndSupportedClubsExcludeToyIndoor() {
        let vm = MeasurementViewModel()
        #expect(vm.selectedClub == MeasurementViewModel.autoClubOption)
        #expect(MeasurementViewModel.autoClubOption == "Auto")
        #expect(!MeasurementViewModel.supportedClubs.contains("Toy/Indoor"))
        #expect(MeasurementViewModel.supportedClubs == ["Driver", "3W", "5W", "7I", "9I", "PW", "SW"])
        #expect(MeasurementViewModel.clubMenuOptions == ["Auto", "Driver", "3W", "5W", "7I", "9I", "PW", "SW"])
    }

    @Test func autoScanCoreMLCandidateSelectionAndOrientationMapping() {
        // 縦向き (.right): 正立画面 (dx=0.50, dy=0.65) -> 正立Vision (vx=0.50, vy=0.35)
        // センサー空間では rawX=0.65, rawY=0.50 -> sensorVision (0.65, 0.50)
        let acceptedPortraitSensorBox = CGRect(x: 0.57, y: 0.42, width: 0.16, height: 0.16)
        let observations: [CameraManager.AutoScanBallObservation] = [
            // ラベル不一致（ティーなど）は除外されること
            .init(
                label: "tee",
                confidence: 0.95,
                uprightVisionBox: CGRect(x: 0.48, y: 0.33, width: 0.04, height: 0.04)
            ),
            // 枠外のゴルフボールは除外されること
            .init(
                label: "golf_ball",
                confidence: 0.92,
                uprightVisionBox: CGRect(x: 0.10, y: 0.80, width: 0.04, height: 0.04)
            ),
            // 枠内の本命ゴルフボール（表記ゆれ "golf ball" も正規化対応）
            .init(
                label: "golf ball",
                confidence: 0.78,
                uprightVisionBox: CGRect(x: 0.48, y: 0.32, width: 0.04, height: 0.06)
            )
        ]

        let selected = CameraManager.selectAutoScanGolfBallCandidate(
            from: observations,
            uprightOrientation: .right,
            acceptedSensorBox: acceptedPortraitSensorBox,
            minConfidence: 0.25
        )
        #expect(selected != nil)
        if let selected {
            #expect(abs(selected.sensorBox.midX - 0.65) < 0.0001)
            #expect(abs(selected.sensorBox.midY - 0.50) < 0.0001)
            let seed = CameraManager.trackingSeedBox(forDetectedSensorBox: selected.sensorBox)
            #expect(seed.width >= 0.036)
            #expect(abs(seed.midX - 0.65) < 0.0001)
            #expect(abs(seed.midY - 0.50) < 0.0001)
        }
    }

    @Test func perspectiveLaserTrajectoryContinuityAndShape() {
        let measured: [CGPoint] = [
            CGPoint(x: 0.500, y: 0.780),
            CGPoint(x: 0.503, y: 0.740),
            CGPoint(x: 0.506, y: 0.700)
        ]
        let result = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(
                measuredPoints: measured,
                measuredDurationSeconds: 0.06,
                club: "Driver",
                horizontalFOVDegrees: 68.0,
                zoomScale: 1.0,
                isPortraitSpace: false
            )
        )

        #expect(result.trajectoryPoints.count > 30)
        #expect(result.trajectoryPoints.first == measured.first)

        // 実測終端点（index 2）から予測初動（index 3）へのレーザー直進連続性（C1接線整合）を検証
        let pMeasuredStart = result.trajectoryPoints[0]
        let pMeasuredEnd = result.trajectoryPoints[2]
        let pFirstPred = result.trajectoryPoints[3]
        let measuredSlope = (pMeasuredEnd.x - pMeasuredStart.x) / (pMeasuredStart.y - pMeasuredEnd.y)
        let predInitialSlope = (pFirstPred.x - pMeasuredEnd.x) / (pMeasuredEnd.y - pFirstPred.y)
        #expect(pFirstPred.y < pMeasuredEnd.y)
        #expect(abs(measuredSlope - predInitialSlope) < 0.03)

        // 最高到達点（最小Y）まで伸びた後、遠方フェアウェイ（初期Yより奥＝上側）へ急降下して着弾すること
        let minY = result.trajectoryPoints.map(\.y).min() ?? 1.0
        let landingPt = result.trajectoryPoints.last!
        #expect(minY < pMeasuredEnd.y - 0.10)
        #expect(landingPt.y > minY + 0.12)
        #expect(landingPt.y < pMeasuredStart.y)
    }

    @Test func zoomCalibrationPreservesPhysicalMetrics() {
        let shot1x = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(
                measuredPoints: [
                    CGPoint(x: 0.500, y: 0.760),
                    CGPoint(x: 0.506, y: 0.680)
                ],
                measuredDurationSeconds: 0.05,
                club: "7I",
                horizontalFOVDegrees: 68.0,
                zoomScale: 1.0,
                isPortraitSpace: false
            )
        )
        let shot2x = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(
                measuredPoints: [
                    CGPoint(x: 0.500, y: 0.760),
                    CGPoint(x: 0.512, y: 0.600)
                ],
                measuredDurationSeconds: 0.05,
                club: "7I",
                horizontalFOVDegrees: 68.0,
                zoomScale: 2.0,
                isPortraitSpace: false
            )
        )

        #expect(abs(shot1x.metrics.ballSpeedMS - shot2x.metrics.ballSpeedMS) < 0.001)
        #expect(abs(shot1x.metrics.launchDeg - shot2x.metrics.launchDeg) < 0.001)
        #expect(abs(shot1x.metrics.carryYards - shot2x.metrics.carryYards) < 0.01)
        #expect(abs(shot1x.metrics.apexFeet - shot2x.metrics.apexFeet) < 0.01)
    }

    @Test func clubCalibrationProducesRealisticProgression() {
        let baseMeasured: [CGPoint] = [
            CGPoint(x: 0.50, y: 0.76),
            CGPoint(x: 0.50, y: 0.71),
            CGPoint(x: 0.50, y: 0.66)
        ]
        let driver = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(measuredPoints: baseMeasured, measuredDurationSeconds: 0.08, club: "Driver")
        )
        let iron7 = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(measuredPoints: baseMeasured, measuredDurationSeconds: 0.08, club: "7I")
        )
        let sw = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(measuredPoints: baseMeasured, measuredDurationSeconds: 0.08, club: "SW")
        )

        #expect(driver.metrics.ballSpeedMS > iron7.metrics.ballSpeedMS)
        #expect(iron7.metrics.ballSpeedMS > sw.metrics.ballSpeedMS)
        #expect(driver.metrics.carryYards > iron7.metrics.carryYards)
        #expect(iron7.metrics.carryYards > sw.metrics.carryYards)
        #expect(driver.metrics.launchDeg < iron7.metrics.launchDeg)
        #expect(iron7.metrics.launchDeg < sw.metrics.launchDeg)
    }

    @Test func estimatedMetricsFormattingAndOverlayToggleDefault() {
        let vm = MeasurementViewModel()
        #expect(vm.showMetricsOverlay == true)
        #expect(
            MeasurementViewModel.speedAndLaunchText(speedMS: 64.24, launchDeg: 12.64)
                == "SPEED 64.2 m/s  /  LAUNCH 12.6°"
        )
        #expect(MeasurementViewModel.apexText(apexFeet: 92.4) == "APEX 92 ft")
        #expect(MeasurementViewModel.carryText(carryYards: 248.6) == "CARRY 249 yds")
    }

    @Test func taperedRibbonAndHairpinDescentMatchBroadcastStyle() {
        let measured: [CGPoint] = [
            CGPoint(x: 0.500, y: 0.880),
            CGPoint(x: 0.510, y: 0.800),
            CGPoint(x: 0.520, y: 0.720)
        ]
        let sim = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(measuredPoints: measured, measuredDurationSeconds: 0.08, club: "7I")
        )
        let pts = sim.trajectoryPoints
        let apexIdx = TaperedTracerRibbon.apexIndex(in: pts)
        let climbDX = abs(pts[apexIdx].x - pts[0].x)
        let descentDX = abs(pts.last!.x - pts[apexIdx].x)

        // 頂点でのタイトなヘアピン折り返し後、落下中の水平移動量は上昇時より大幅に小さい（ほぼ垂直降下）
        #expect(climbDX > 0.03)
        #expect(descentDX < climbDX * 0.35)

        // 遠近テーパー幅：始点(1.0) -> 頂点(~0.19) -> 着弾点(~0.10) と単調減少すること
        let pixelPts = pts.map { CGPoint(x: $0.x * 1920.0, y: $0.y * 1080.0) }
        let factors = TaperedTracerRibbon.widthFactors(for: pixelPts, apexIndex: apexIdx, isSimulated: true)
        #expect(abs(factors.first! - 1.0) < 0.001)
        #expect(abs(factors[apexIdx] - 0.19) < 0.02)
        #expect(abs(factors.last! - 0.10) < 0.02)
        #expect(TaperedTracerRibbon.cgPath(points: pixelPts, widthFactors: factors, baseWidth: 40.0) != nil)
    }

    @Test func ballCoreMonitorSeparatesWagglePanAndRealImpact() {
        let n = MeasurementViewModel.BallCoreGrid.size
        func makeGrid(
            hasBall: Bool,
            ballCenter: (Int, Int) = (23, 21),
            hasClubheadInRing: Bool = false,
            panScene: Bool = false
        ) -> MeasurementViewModel.BallCoreGrid {
            var rgb = [UInt8](repeating: 0, count: n * n * 3)
            for y in 0..<n {
                for x in 0..<n {
                    let idx = (y * n + x) * 3
                    if panScene {
                        rgb[idx] = 150; rgb[idx + 1] = 175; rgb[idx + 2] = 215
                        continue
                    }
                    // 人工芝ベース色
                    rgb[idx] = 68; rgb[idx + 1] = 116; rgb[idx + 2] = 54

                    // アドレス／ワッグル時にボール横へ入るクラブヘッド
                    if hasClubheadInRing && x >= 4 && x <= 14 && y >= 15 && y <= 30 {
                        rgb[idx] = 40; rgb[idx + 1] = 42; rgb[idx + 2] = 46
                    }

                    // ボールコア（7x7）
                    if hasBall && abs(x - ballCenter.0) <= 3 && abs(y - ballCenter.1) <= 3 {
                        rgb[idx] = 232; rgb[idx + 1] = 235; rgb[idx + 2] = 228
                    }
                }
            }
            return MeasurementViewModel.BallCoreGrid(rgb: rgb)
        }

        var monitor = MeasurementViewModel.BallCoreMonitor()
        func t(_ sec: Double) -> CMTime { CMTime(seconds: sec, preferredTimescale: 600) }

        // 1. 静止状態（0.0s〜2.0s）
        for i in 0..<8 {
            let eval = monitor.evaluate(grid: makeGrid(hasBall: true), at: t(Double(i) * 0.25))
            #expect(!eval.isCoreMissingNow)
            #expect(!eval.isConfirmedDisappearance)
        }

        // 2. ワッグル＋微振動（2.1s〜6.7s：クラブヘッド接近＆±2セル揺れでも誤発火しない）
        for i in 0..<8 {
            let jittered = (23 + (i % 3 - 1), 21 + ((i + 1) % 3 - 1))
            let eval = monitor.evaluate(
                grid: makeGrid(hasBall: true, ballCenter: jittered, hasClubheadInRing: true),
                at: t(2.1 + Double(i) * 0.5)
            )
            #expect(!eval.isCoreMissingNow)
            #expect(!eval.isConfirmedDisappearance)
        }

        // 3. テイクバック直前（7.67s：ボール健在）
        let preImpactEval = monitor.evaluate(grid: makeGrid(hasBall: true), at: t(7.67))
        #expect(!preImpactEval.isCoreMissingNow)

        // 4. カメラパン（画面全体が別色に変化した場合は発火しない）
        var panMonitor = monitor
        for i in 1...7 {
            let panEval = panMonitor.evaluate(grid: makeGrid(hasBall: false, panScene: true), at: t(7.67 + Double(i) * 0.033))
            #expect(!panEval.isConfirmedDisappearance)
        }

        // 5. 実インパクト（7.70s〜：背景芝は静止のままボールコアのみ消失）
        let firstVanish = monitor.evaluate(grid: makeGrid(hasBall: false, hasClubheadInRing: true), at: t(7.70))
        #expect(firstVanish.didJustVanish)
        #expect(abs(CMTimeGetSeconds(monitor.lastIntactPts) - 7.67) < 0.001)

        var confirmed = false
        for step in 1...6 {
            let eval = monitor.evaluate(grid: makeGrid(hasBall: false), at: t(7.70 + Double(step) * 0.033))
            if eval.isConfirmedDisappearance {
                confirmed = true
            }
        }
        #expect(confirmed)
    }

    @Test func recordingGenerationRacePreservesNewerReservation() {
        let camera = CameraManager()
        let urlGen1 = URL(fileURLWithPath: "/tmp/shot_gen1.mp4")
        let urlGen2 = URL(fileURLWithPath: "/tmp/shot_gen2.mp4")

        // 1. 世代1が録画中に再タップされ、世代2が予約（pendingRecordingGeneration = 2）された状態を再現
        camera.simulateActiveAndPendingRecordingForTesting(
            activeURL: urlGen1,
            activeGeneration: 1,
            newReservationURL: urlGen2,
            newReservationGeneration: 2
        )

        // 2. 古い世代1の didStartRecordingTo 通知から stopRecordingIfNeeded(generation: 1) が呼ばれても、
        //    世代2の予約が消えないことを検証
        camera.stopRecordingIfNeeded(generation: 1)
        let afterStaleStop = camera.recordingStateSnapshotForTesting()
        #expect(afterStaleStop.pendingRecordingGeneration == 2)
        #expect(afterStaleStop.pendingRecordingURL == urlGen2)

        // 3. 世代1完了後に世代2へ引き継がれ、さらに遅れて届いた世代1の停止要求も無視されることを検証
        var state = afterStaleStop
        let next = state.consumeNextAfterFinish(finishedURL: urlGen1)
        #expect(next?.generation == 2)
        #expect(next?.fileURL == urlGen2)
        state.markRecordingStarted(url: urlGen2, generation: 2)

        let shouldStopForStaleGen1 = state.stopIfNeeded(
            generation: 1,
            isMovieOutputRecording: true,
            hasPendingCompositeForActive: false
        )
        #expect(shouldStopForStaleGen1 == false)
        #expect(state.activeRecordingGeneration == 2)

        // 4. 現在の世代2を対象とした停止では確実に停止されることを検証
        let shouldStopForCurrentGen2 = state.stopIfNeeded(
            generation: 2,
            isMovieOutputRecording: true,
            hasPendingCompositeForActive: false
        )
        #expect(shouldStopForCurrentGen2 == true)
    }

    @Test func previousShotSaveFailureDoesNotCancelCurrentArmedState() {
        let tempRecoveryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_recovery_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRecoveryDir) }

        let vm = MeasurementViewModel(recoveryDirectoryURL: tempRecoveryDir)
        let containerSize = CGSize(width: 400, height: 225)

        // 前ショット（Shot 1）をロック
        vm.armTracking(atPixelPoint: CGPoint(x: 200, y: 180), in: containerSize)
        let previousShotURL = vm.armedRecordingURL
        #expect(previousShotURL != nil)

        // 次ショット（Shot 2）をロックして .armed 状態にする
        vm.armTracking(atPixelPoint: CGPoint(x: 160, y: 170), in: containerSize)
        let currentShotURL = vm.armedRecordingURL
        #expect(vm.phase == .armed)
        #expect(currentShotURL != nil)
        #expect(previousShotURL != currentShotURL)

        // 前ショット（previousShotURL）の保存失敗通知が届いても、現在の .armed は解除されないこと
        vm.handleCameraVideoSaveFailure(
            message: "写真への保存に失敗しました（動画をアプリ内に保護しました。未保存一覧から再保存できます）",
            failedRecordingURL: previousShotURL
        )
        #expect(vm.phase == .armed)
        #expect(vm.armedRecordingURL == currentShotURL)
        #expect(vm.debugBoundingBoxNormalized != nil)
        #expect(vm.hintText.contains("写真への保存に失敗しました"))

        // 現在 armed 中の録画自体（currentShotURL）が失敗した場合は .idle に戻ること
        vm.handleCameraVideoSaveFailure(
            message: "カメラ録画を開始できませんでした",
            failedRecordingURL: currentShotURL
        )
        #expect(vm.phase == .idle)
        #expect(vm.armedRecordingURL == nil)
        #expect(vm.debugBoundingBoxNormalized == nil)
    }

    @Test func resaveRecoveredVideoDeletesOnSuccessAndRetainsOnFailure() {
        let fm = FileManager.default
        let rootDir = fm.temporaryDirectory
            .appendingPathComponent("recovered_test_\(UUID().uuidString)", isDirectory: true)
        let sourceDir = rootDir.appendingPathComponent("src", isDirectory: true)
        let recoveryDir = rootDir.appendingPathComponent("RecoveredVideos", isDirectory: true)
        defer { try? fm.removeItem(at: rootDir) }

        try? fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let rawTempVideo = sourceDir.appendingPathComponent("sample_shot.mp4")
        try? Data("dummy-mp4-payload".utf8).write(to: rawTempVideo)

        // 退避成功時は RecoveredVideos 配下の URL を返すこと
        let preservedURL = CameraManager.preserveFileIfNonEmpty(
            at: rawTempVideo,
            recoveryDirectory: recoveryDir
        )
        #expect(preservedURL != nil)
        #expect(preservedURL?.deletingLastPathComponent().standardizedFileURL == recoveryDir.standardizedFileURL)

        // 存在しないファイル等の退避失敗時は元URLではなく nil を返すこと
        let missingURL = sourceDir.appendingPathComponent("missing.mp4")
        #expect(CameraManager.preserveFileIfNonEmpty(at: missingURL, recoveryDirectory: recoveryDir) == nil)

        // 1. 再保存失敗時：退避ファイルが削除されず一覧に残ること
        let failingVM = MeasurementViewModel(
            recoveryDirectoryURL: recoveryDir,
            photoLibrarySaver: { _, completion in
                completion(false, "写真への保存権限がありません")
            }
        )
        #expect(failingVM.recoveredVideos.count == 1)
        if let item = failingVM.recoveredVideos.first {
            var callbackResult: Bool?
            failingVM.resaveRecoveredVideo(item) { saved in
                callbackResult = saved
            }
            #expect(callbackResult == false)
            #expect(fm.fileExists(atPath: item.url.path))
            #expect(failingVM.recoveredVideos.count == 1)
            #expect(failingVM.hintText.contains("保持されています"))
        } else {
            Issue.record("Expected 1 recovered video item before failed resave")
        }

        // 2. 再保存成功時：カメラロール保存後に退避ファイルが削除され一覧が空になること
        let succeedingVM = MeasurementViewModel(
            recoveryDirectoryURL: recoveryDir,
            photoLibrarySaver: { _, completion in
                completion(true, nil)
            }
        )
        #expect(succeedingVM.recoveredVideos.count == 1)
        if let item = succeedingVM.recoveredVideos.first {
            var callbackResult: Bool?
            succeedingVM.resaveRecoveredVideo(item) { saved in
                callbackResult = saved
            }
            #expect(callbackResult == true)
            #expect(!fm.fileExists(atPath: item.url.path))
            #expect(succeedingVM.recoveredVideos.isEmpty)
            #expect(succeedingVM.hintText == "退避した動画をカメラロールに再保存しました！")
        } else {
            Issue.record("Expected 1 recovered video item before successful resave")
        }
    }

    @Test func largeStep30FPSPostImpactProducesFullDescentAndMetrics() {
        // 30fps動画の7.70秒インパクトで 1〜2フレーム後に大きく上昇した実測サンプル（ステップ距離 0.27〜0.52 > 0.12）
        let vm = MeasurementViewModel()
        let startPt = CGPoint(x: 0.6438, y: 0.8600)
        let risingPt1 = CGPoint(x: 0.6414, y: 0.5909)
        let risingPt2 = CGPoint(x: 0.6414, y: 0.5544)

        vm.simulatePostImpactTrackingForTesting(
            startPoint: startPt,
            samples: [
                (point: startPt, timeSeconds: 7.691),
                (point: risingPt1, timeSeconds: 7.741),
                (point: risingPt2, timeSeconds: 7.774)
            ],
            isVideoMode: true,
            club: "7I"
        )
        defer { vm.finishTracerRevealImmediately() }

        // 早期リターンせず、上昇→頂点（APEX）→フェアウェイへの落下トレースが生成されていること
        let pts = vm.tracerPointsNormalized
        #expect(pts.count > 40)
        let apexIdx = TaperedTracerRibbon.apexIndex(in: pts)
        #expect(apexIdx > 0 && apexIdx < pts.count - 5)
        let apexY = pts[apexIdx].y
        let landingY = pts.last!.y
        #expect(apexY < risingPt2.y)
        #expect(landingY > apexY + 0.12)

        // 初速・打ち出し角・最高到達点・飛距離のすべてが算出されていること
        #expect(vm.metrics.ballSpeedMS > 20.0)
        #expect(vm.metrics.launchDeg > 5.0)
        #expect(vm.metrics.apexFeet > 15.0)
        #expect(vm.metrics.carryYards > 50.0)

        // 距離 0.52 の2点のみ（7.70秒動画の前回ルートと同座標）でも落下弾道と数値が欠落しないこと
        let vmLargeJump = MeasurementViewModel()
        let farRisingPt = CGPoint(x: 0.6144, y: 0.3386)
        vmLargeJump.simulatePostImpactTrackingForTesting(
            startPoint: startPt,
            samples: [
                (point: startPt, timeSeconds: 7.691),
                (point: farRisingPt, timeSeconds: 7.724)
            ],
            isVideoMode: true,
            club: "7I"
        )
        defer { vmLargeJump.finishTracerRevealImmediately() }

        let jumpPts = vmLargeJump.tracerPointsNormalized
        let jumpApexIdx = TaperedTracerRibbon.apexIndex(in: jumpPts)
        #expect(jumpPts.count > 40)
        #expect(jumpPts.last!.y > jumpPts[jumpApexIdx].y + 0.12)
        #expect(vmLargeJump.metrics.ballSpeedMS > 20.0)
        #expect(vmLargeJump.metrics.apexFeet > 15.0)
        #expect(vmLargeJump.metrics.carryYards > 50.0)
    }

    @Test func entitlementManagerEnforcesFreeDailyLimitAndResetsNextDay() {
        let suiteName = "test.entitlement.quota.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        var simulatedNow = cal.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 10, minute: 0))!

        let mockClient = MockStoreKitClient()
        let manager = EntitlementManager(
            freeDailyLimit: 5,
            userDefaults: defaults,
            storeClient: mockClient,
            calendar: cal,
            nowProvider: { simulatedNow },
            autoStartTasks: false
        )

        #expect(manager.isProUnlocked == false)
        #expect(manager.remainingFreeShotsToday == 5)
        #expect(manager.canStartMeasurement == true)

        // 1日5回までは計測成功・残り回数が単調減少する
        for expectedRemaining in (0...4).reversed() {
            #expect(manager.canStartMeasurement == true)
            #expect(manager.recordCompletedMeasurement() == true)
            #expect(manager.remainingFreeShotsToday == expectedRemaining)
        }

        // 6回目は無料枠上限によりブロックされる
        #expect(manager.canStartMeasurement == false)
        #expect(manager.recordCompletedMeasurement() == false)

        // MeasurementViewModel の canBeginMeasurementGate と連携してロックを阻止できること
        let vm = MeasurementViewModel()
        var didTriggerPaywall = false
        vm.canBeginMeasurementGate = {
            if manager.canStartMeasurement {
                return true
            } else {
                didTriggerPaywall = true
                return false
            }
        }
        vm.armTracking(atPixelPoint: CGPoint(x: 200, y: 180), in: CGSize(width: 400, height: 225))
        #expect(didTriggerPaywall == true)
        #expect(vm.phase == .idle)

        // 翌日に進むと無料枠が5回にリセットされること
        simulatedNow = cal.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 8, minute: 30))!
        manager.refreshDailyQuotaIfNeeded()
        #expect(manager.remainingFreeShotsToday == 5)
        #expect(manager.canStartMeasurement == true)
    }

    @Test func entitlementManagerPurchaseVerificationAndRestore() async {
        let suiteName = "test.entitlement.storekit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockClient = MockStoreKitClient()
        mockClient.productsToReturn = [
            StoreProductSummary(
                id: EntitlementManager.proProductID,
                displayName: "ShotTracer Pro",
                description: "無制限計測・4K対応",
                displayPrice: "¥1,500"
            )
        ]

        let manager = EntitlementManager(
            freeDailyLimit: 5,
            userDefaults: defaults,
            storeClient: mockClient,
            autoStartTasks: false
        )

        await manager.refreshProducts()
        #expect(manager.proProduct?.displayPrice == "¥1,500")
        #expect(manager.isProUnlocked == false)
        #expect(manager.canUse4KCapture == false)

        // 1. 署名検証失敗（unverified）トランザクションでは Pro が解除されないこと
        mockClient.nextPurchaseOutcome = .failedVerification("購入情報の署名検証に失敗しました。")
        let failedPurchase = await manager.purchasePro()
        #expect(failedPurchase == false)
        #expect(manager.isProUnlocked == false)
        #expect(manager.canUse4KCapture == false)

        // 2. 署名検証済み（verified）購入で Pro と 4K が解放され、5回を超えても無制限計測できること
        mockClient.nextPurchaseOutcome = .purchased
        mockClient.entitlementToReturn = VerifiedEntitlementState(
            hasActiveProEntitlement: true,
            hasUnverifiedEntitlement: false
        )
        let verifiedPurchase = await manager.purchasePro()
        #expect(verifiedPurchase == true)
        #expect(manager.isProUnlocked == true)
        #expect(manager.canUse4KCapture == true)
        for _ in 0..<8 {
            #expect(manager.canStartMeasurement == true)
            #expect(manager.recordCompletedMeasurement() == true)
        }

        // 3. 新規端末・再インストール想定の別インスタンスで Restore Purchases が成功すること
        let restoreSuite = "test.entitlement.restore.\(UUID().uuidString)"
        let restoreDefaults = UserDefaults(suiteName: restoreSuite)!
        defer { restoreDefaults.removePersistentDomain(forName: restoreSuite) }

        let restoredManager = EntitlementManager(
            freeDailyLimit: 5,
            userDefaults: restoreDefaults,
            storeClient: mockClient,
            autoStartTasks: false
        )
        #expect(restoredManager.isProUnlocked == false)
        let didRestore = await restoredManager.restorePurchases()
        #expect(didRestore == true)
        #expect(restoredManager.isProUnlocked == true)
        #expect(restoredManager.canUse4KCapture == true)

        // 4. 権利がない状態での復元は false を返し Pro が無効のままであること
        mockClient.entitlementToReturn = VerifiedEntitlementState(
            hasActiveProEntitlement: false,
            hasUnverifiedEntitlement: false
        )
        let emptyRestore = await restoredManager.restorePurchases()
        #expect(emptyRestore == false)
        #expect(restoredManager.isProUnlocked == false)
    }

    @Test func cameraFormatSelectionDefaultsTo1080p60AndStepsDownWhenHot() {
        let candidates: [CameraManager.FormatCandidate] = [
            .init(width: 1920, height: 1080, minFPS: 1, maxFPS: 30, isBinned: false),
            .init(width: 1920, height: 1080, minFPS: 1, maxFPS: 60, isBinned: true),
            .init(width: 3840, height: 2160, minFPS: 1, maxFPS: 60, isBinned: false)
        ]

        // B3: 標準は 4K 候補が存在しても 1080p / 60fps（binned優先）を選択する
        let standard = CameraManager.selectPreferredFormatIndex(
            candidates: candidates,
            preset: .hd1080p60,
            thermalState: .nominal
        )
        #expect(standard?.index == 1)
        #expect(standard?.targetFPS == 60.0)

        // B3: Pro で 4K 選択時（平常温度）は 3840x2160 / 60fps を選択する
        let uhd = CameraManager.selectPreferredFormatIndex(
            candidates: candidates,
            preset: .uhd4k60,
            thermalState: .nominal
        )
        #expect(uhd?.index == 2)
        #expect(uhd?.targetFPS == 60.0)

        // B4: .serious / .critical 時は 4K 設定中でも自動で 1080p / 30fps へ落として発熱を抑える
        let serious = CameraManager.selectPreferredFormatIndex(
            candidates: candidates,
            preset: .uhd4k60,
            thermalState: .serious
        )
        #expect(serious != nil)
        if let serious {
            #expect(candidates[serious.index].width == 1920)
            #expect(serious.targetFPS == 30.0)
        }
    }

    @Test func sharedCoreMLDetectorLoadsSingleModelInstance() {
        let first = GolfBallDetectorService.shared.sharedVisionModel()
        let second = GolfBallDetectorService.shared.sharedVisionModel()
        #expect(first != nil)
        #expect(first === second)

        let reqA = GolfBallDetectorService.shared.makeReusableRequest()
        let reqB = GolfBallDetectorService.shared.makeReusableRequest()
        #expect(reqA != nil)
        #expect(reqB != nil)
        #expect(reqA !== reqB)
    }

    @Test func portraitMediaContainerUsesFullScreenAndMapsAspectFillPointsAccurately() {
        let portraitScreen = CGSize(width: 402, height: 874)
        let landscapeScreen = CGSize(width: 874, height: 402)

        // 1. 縦画面ライブカメラ（thumbnail == nil）は16:9ではなく全画面サイズになること
        let livePortraitSize = MeasurementScreen.mediaContainerSize(
            screenSize: portraitScreen,
            thumbnailSize: nil
        )
        #expect(livePortraitSize == portraitScreen)

        // 2. 縦画面で縦長動画（Instagramリール等 9:16）をインポートした時も全画面サイズになること
        let portraitVideoSize = MeasurementScreen.mediaContainerSize(
            screenSize: portraitScreen,
            thumbnailSize: CGSize(width: 1080, height: 1920)
        )
        #expect(portraitVideoSize == portraitScreen)

        // 3. 横画面ライブカメラは従来通り 16:9 フィットになること
        let liveLandscapeSize = MeasurementScreen.mediaContainerSize(
            screenSize: landscapeScreen,
            thumbnailSize: nil
        )
        #expect(abs(liveLandscapeSize.width / liveLandscapeSize.height - 16.0 / 9.0) < 0.001)
        #expect(abs(liveLandscapeSize.height - 402.0) < 0.001)

        // 4. 縦全画面プレビュー（19.5:9 AspectFill）上の正規化座標が 9:16 出力動画座標へ正確に逆変換されること
        let render9x16 = CGSize(width: 1080, height: 1920)
        let mappedPortrait = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [
                CGPoint(x: 0.5, y: 0.8),
                CGPoint(x: 1.0, y: 0.2)
            ],
            previewBoundsSize: portraitScreen,
            renderSize: render9x16
        )
        // 中央 X=0.5 はクロップ後も 0.5 のまま、上下 Y は縦フィットのため不変
        #expect(abs(mappedPortrait[0].x - 0.5) < 0.0001)
        #expect(abs(mappedPortrait[0].y - 0.8) < 0.0001)
        // 画面右端 X=1.0 は 9:16 動画内では左右クロップ分だけ内側（約 0.9089）に対応する
        #expect(mappedPortrait[1].x > 0.88 && mappedPortrait[1].x < 0.93)
        #expect(abs(mappedPortrait[1].y - 0.2) < 0.0001)
    }

    @Test func importModeAndPostTracerNeverShowPointCameraAtBallHint() {
        let vm = MeasurementViewModel()
        defer { vm.stopMeasurement() }

        let liveDefaultPrompt = "ボールをタップ、またはAuto Modeを開始"

        // 初期状態でも「カメラをボールに向けてください」を含まないこと
        #expect(vm.hintText != "カメラをボールに向けてください")

        // 1. IMPORT開始直後は「動画を読み込み中...」になり、カメラ誘導文が出ないこと
        vm.beginVideoImportLoading()
        #expect(vm.isVideoMode == true)
        #expect(vm.visibleHintText == "動画を読み込み中...")
        #expect(vm.renderedHintBanner == "動画を読み込み中...")
        #expect(vm.visibleHintText != liveDefaultPrompt)

        // 万一 IMPORT 中にカメラ用アイドル文言が混入しても、動画用の案内文へ安全に補正されること
        vm.hintText = liveDefaultPrompt
        #expect(vm.visibleHintText == "動画を読み込み中...")
        #expect(vm.renderedHintBanner == "動画を読み込み中...")

        // サムネイル取得完了後＆リセット時は IMPORT 用タップ案内になること
        vm.videoThumbnail = UIImage()
        vm.resetTracer()
        #expect(vm.visibleHintText == "動画内のボールをタップして解析開始")
        #expect(vm.renderedHintBanner == "動画内のボールをタップして解析開始")
        #expect(vm.visibleHintText != liveDefaultPrompt)

        // 2. IMPORT動画の計測中（ボールタップ後 .armed / ショット検知中 .shotTracking）も
        //    「ボールをタップ、またはAuto Modeを開始」が一切表示されず適切な解析中表示になること
        vm.armTracking(
            atPixelPoint: CGPoint(x: 200, y: 600),
            in: CGSize(width: 400, height: 800),
            normalizedVideoPoint: CGPoint(x: 0.5, y: 0.75)
        )
        #expect(vm.phase == .armed)
        #expect(vm.visibleHintText == "動画を解析中... しばらくお待ちください")
        #expect(vm.renderedHintBanner == "動画を解析中... しばらくお待ちください")
        vm.hintText = liveDefaultPrompt
        #expect(vm.visibleHintText == "動画を解析中... しばらくお待ちください")
        #expect(vm.renderedHintBanner == "動画を解析中... しばらくお待ちください")

        vm.phase = .shotTracking
        vm.hintText = liveDefaultPrompt
        #expect(vm.visibleHintText == "ショット検知！弾道を解析中...")
        #expect(vm.renderedHintBanner == "ショット検知！弾道を解析中...")

        // 3. トレースライン表示後（phase == .idle && tracerPointsNormalized.count > 1）は
        //    カメラ用・タップ前の案内が一切表示されないこと
        vm.phase = .idle
        let startPt = CGPoint(x: 0.64, y: 0.86)
        vm.simulatePostImpactTrackingForTesting(
            startPoint: startPt,
            samples: [
                (point: startPt, timeSeconds: 1.00),
                (point: CGPoint(x: 0.64, y: 0.58), timeSeconds: 1.05),
                (point: CGPoint(x: 0.63, y: 0.52), timeSeconds: 1.09)
            ],
            isVideoMode: true,
            club: "Driver"
        )
        defer { vm.finishTracerRevealImmediately() }

        #expect(vm.phase == .idle)
        #expect(vm.tracerPointsNormalized.count > 1)

        vm.hintText = "カメラをボールに向けてください"
        #expect(vm.visibleHintText == nil)
        #expect(vm.renderedHintBanner == nil)

        vm.hintText = "動画内のボールをタップして解析開始"
        #expect(vm.visibleHintText == nil)
        #expect(vm.renderedHintBanner == nil)

        vm.hintText = liveDefaultPrompt
        #expect(vm.visibleHintText == nil)
        #expect(vm.renderedHintBanner == nil)

        // 合成書き出し中は「解析完了！トレーサー動画を保存中...」と表示されること
        vm.hintText = "解析完了！トレーサー動画を保存中..."
        #expect(vm.visibleHintText == "解析完了！トレーサー動画を保存中...")
        #expect(vm.renderedHintBanner == "解析完了！トレーサー動画を保存中...")

        // 保存完了メッセージは直後は表示され、自動消去後は非表示（クリーン画面）になること
        vm.hintText = "動画をカメラロールに保存しました！"
        #expect(vm.visibleHintText == "動画をカメラロールに保存しました！")
        #expect(vm.renderedHintBanner == "動画をカメラロールに保存しました！")
        vm.dismissPostShotSaveBannerImmediately()
        #expect(vm.visibleHintText == nil)
        #expect(vm.renderedHintBanner == nil)

        // エラーメッセージはトレース表示中でも消さずに表示されること
        vm.hintText = "写真への保存に失敗しました（未保存一覧から再保存できます）"
        #expect(vm.visibleHintText == "写真への保存に失敗しました（未保存一覧から再保存できます）")
        #expect(vm.renderedHintBanner == "写真への保存に失敗しました（未保存一覧から再保存できます）")

        // カメラモードへ戻した際は通常のライブカメラ初期案内へ復帰すること
        vm.returnToLiveCamera()
        #expect(vm.isVideoMode == false)
        #expect(vm.renderedHintBanner == liveDefaultPrompt)
    }

    #if DEBUG
    @Test func entitlementManagerDebugControlsResetQuotaAndToggleProSafely() async {
        let suiteName = "test.entitlement.debug.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let mockClient = MockStoreKitClient()
        mockClient.entitlementToReturn = VerifiedEntitlementState(
            hasActiveProEntitlement: false,
            hasUnverifiedEntitlement: false
        )

        let manager = EntitlementManager(
            freeDailyLimit: 5,
            userDefaults: defaults,
            storeClient: mockClient,
            autoStartTasks: false
        )

        // 5回使い切って残り0回にする
        for _ in 0..<5 {
            #expect(manager.recordCompletedMeasurement() == true)
        }
        #expect(manager.remainingFreeShotsToday == 0)
        #expect(manager.canStartMeasurement == false)

        // 1. 「無料回数をリセット」で即座に 5 / 5 回へ回復すること
        manager.debugResetDailyFreeShots()
        #expect(manager.remainingFreeShotsToday == 5)
        #expect(manager.debugRemainingFreeQuotaCount == 5)
        #expect(manager.canStartMeasurement == true)

        // 再度5回使い切った状態から「デバッグ用PRO切替」をONにする
        for _ in 0..<5 {
            #expect(manager.recordCompletedMeasurement() == true)
        }
        #expect(manager.canStartMeasurement == false)

        manager.debugSetProOverride(true)
        #expect(manager.isDebugProOverrideEnabled == true)
        #expect(manager.isProUnlocked == true)
        #expect(manager.canUse4KCapture == true)
        #expect(manager.canStartMeasurement == true)

        // StoreKit同期（実課金なし）が走ってもデバッグPRO状態が勝手に消えないこと
        await manager.refreshCurrentEntitlements()
        #expect(manager.isProUnlocked == true)
        #expect(manager.canUse4KCapture == true)

        // Release用のキャッシュキーを汚染していないこと
        #expect(defaults.bool(forKey: "entitlement.cachedProUnlocked") == false)

        // デバッグPROをOFFに戻すと通常の無料枠判定へ正しく戻ること
        manager.debugSetProOverride(false)
        #expect(manager.isDebugProOverrideEnabled == false)
        #expect(manager.isProUnlocked == false)
        #expect(manager.canUse4KCapture == false)
        #expect(manager.canStartMeasurement == false)

        // リセットすれば再度無料モードとしてテスト継続できること
        manager.debugResetDailyFreeShots()
        #expect(manager.canStartMeasurement == true)
        #expect(manager.remainingFreeShotsToday == 5)
    }
    #endif

    @Test func allClubsAndBacklit7IronProduceRealisticTrackManMetrics() {
        // 1. 全7番手の標準弾道（isSyntheticFallback: true）が TrackMan 実測レンジ内に収まること
        let fallbackPts = [
            CGPoint(x: 0.6438, y: 0.8600),
            CGPoint(x: 0.6438, y: 0.8050)
        ]
        let expectedRanges: [(club: String, carry: ClosedRange<Double>, apex: ClosedRange<Double>, speed: ClosedRange<Double>, launch: ClosedRange<Double>)] = [
            ("Driver", 205.0...238.0, 68.0...102.0, 58.0...62.0, 11.5...14.0),
            ("3W",     188.0...220.0, 68.0...100.0, 54.0...57.5, 12.5...15.0),
            ("5W",     174.0...206.0, 68.0...100.0, 51.0...54.5, 14.0...16.5),
            ("7I",     136.0...158.0, 68.0...96.0,  43.5...46.5, 17.5...20.0),
            ("9I",     116.0...138.0, 66.0...95.0,  39.0...42.5, 21.0...23.5),
            ("PW",     100.0...122.0, 64.0...92.0,  36.0...39.5, 24.0...27.0),
            ("SW",      74.0...95.0,  58.0...88.0,  31.5...35.0, 28.0...31.5)
        ]

        var prevCarry = Double.greatestFiniteMagnitude
        for item in expectedRanges {
            let res = MeasurementViewModel.simulate3DLaserTrajectory(
                .init(
                    measuredPoints: fallbackPts,
                    measuredDurationSeconds: 1.0 / 60.0,
                    club: item.club,
                    horizontalFOVDegrees: 68.0,
                    zoomScale: 1.0,
                    isPortraitSpace: false,
                    isSyntheticFallback: true
                )
            )
            #expect(item.carry.contains(res.metrics.carryYards), "Carry out of range for \(item.club): \(res.metrics.carryYards)")
            #expect(item.apex.contains(res.metrics.apexFeet), "Apex out of range for \(item.club): \(res.metrics.apexFeet)")
            #expect(item.speed.contains(res.metrics.ballSpeedMS), "Speed out of range for \(item.club): \(res.metrics.ballSpeedMS)")
            #expect(item.launch.contains(res.metrics.launchDeg), "Launch out of range for \(item.club): \(res.metrics.launchDeg)")
            #expect(abs(res.metrics.directionDeg) < 0.01)
            #expect(res.metrics.carryYards < prevCarry)
            prevCarry = res.metrics.carryYards
        }

        // 2. 逆光練習場（Bay 59）の 7I 実測座標でも 213y / 187ft / 58.8m/s / 24.5° のような過大値にならず現実的な 7I 測定値になること
        let vm7I = MeasurementViewModel()
        let startPt = CGPoint(x: 0.6438, y: 0.8600)
        vm7I.simulatePostImpactTrackingForTesting(
            startPoint: startPt,
            samples: [
                (point: startPt, timeSeconds: 7.691),
                (point: CGPoint(x: 0.6414, y: 0.5909), timeSeconds: 7.741),
                (point: CGPoint(x: 0.6414, y: 0.5544), timeSeconds: 7.774)
            ],
            isVideoMode: true,
            club: "7I"
        )
        defer { vm7I.finishTracerRevealImmediately() }

        #expect((38.0...52.0).contains(vm7I.metrics.ballSpeedMS))
        #expect((15.0...21.5).contains(vm7I.metrics.launchDeg))
        #expect((62.0...102.0).contains(vm7I.metrics.apexFeet))
        #expect((122.0...172.0).contains(vm7I.metrics.carryYards))

        // 3. 同一7Iでも緩いショットと強いショットで初速・飛距離が単調増加し、左右の打ち出し角符号も一致すること
        let soft7I = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(
                measuredPoints: [
                    CGPoint(x: 0.500, y: 0.840),
                    CGPoint(x: 0.494, y: 0.690),
                    CGPoint(x: 0.490, y: 0.600)
                ],
                measuredDurationSeconds: 0.080,
                club: "7I",
                sampleTimesSeconds: [0.0, 0.040, 0.080]
            )
        )
        let firm7I = MeasurementViewModel.simulate3DLaserTrajectory(
            .init(
                measuredPoints: [
                    CGPoint(x: 0.500, y: 0.840),
                    CGPoint(x: 0.508, y: 0.570),
                    CGPoint(x: 0.514, y: 0.455)
                ],
                measuredDurationSeconds: 0.080,
                club: "7I",
                sampleTimesSeconds: [0.0, 0.040, 0.080]
            )
        )
        #expect(firm7I.metrics.ballSpeedMS > soft7I.metrics.ballSpeedMS + 2.5)
        #expect(firm7I.metrics.carryYards > soft7I.metrics.carryYards + 10.0)
        #expect(soft7I.metrics.directionDeg < -0.2)
        #expect(firm7I.metrics.directionDeg > 0.2)
    }

    @Test func crop640ROIPreservesFieldOfViewAcrossResolutionsAndClampsEdges() {
        let smallBox = CGRect(x: 0.45, y: 0.45, width: 0.10, height: 0.10)

        // 1. 1080p / 4K の縦横4解像度で実ピクセル幅・高さと正規化画角比が期待値と一致すること
        let resolutionExpectations: [(size: CGSize, expectedSpanPx: CGFloat)] = [
            (CGSize(width: 1920, height: 1080), 640.0),
            (CGSize(width: 1080, height: 1920), 640.0),
            (CGSize(width: 3840, height: 2160), 1280.0),
            (CGSize(width: 2160, height: 3840), 1280.0)
        ]
        for item in resolutionExpectations {
            let roi = GolfBallDetectorService.crop640RegionOfInterest(
                around: smallBox,
                orientedImageSize: item.size
            )
            #expect(abs(roi.width * item.size.width - item.expectedSpanPx) < 1e-4)
            #expect(abs(roi.height * item.size.height - item.expectedSpanPx) < 1e-4)
            #expect(abs(roi.midX - 0.50) < 1e-6)
            #expect(abs(roi.midY - 0.50) < 1e-6)
        }

        // 1080p と 4K で同一の正規化画角比になること（横・縦それぞれ）
        let roi1080Landscape = GolfBallDetectorService.crop640RegionOfInterest(
            around: smallBox,
            orientedImageSize: CGSize(width: 1920, height: 1080)
        )
        let roi4KLandscape = GolfBallDetectorService.crop640RegionOfInterest(
            around: smallBox,
            orientedImageSize: CGSize(width: 3840, height: 2160)
        )
        #expect(abs(roi4KLandscape.width - roi1080Landscape.width) < 1e-9)
        #expect(abs(roi4KLandscape.height - roi1080Landscape.height) < 1e-9)

        let roi1080Portrait = GolfBallDetectorService.crop640RegionOfInterest(
            around: smallBox,
            orientedImageSize: CGSize(width: 1080, height: 1920)
        )
        let roi4KPortrait = GolfBallDetectorService.crop640RegionOfInterest(
            around: smallBox,
            orientedImageSize: CGSize(width: 2160, height: 3840)
        )
        #expect(abs(roi4KPortrait.width - roi1080Portrait.width) < 1e-9)
        #expect(abs(roi4KPortrait.height - roi1080Portrait.height) < 1e-9)

        // 全8向きでの orientedImageSize 入れ替え検証
        for orientation in [CGImagePropertyOrientation.up, .down, .upMirrored, .downMirrored] {
            let s = GolfBallDetectorService.orientedImageSize(
                pixelBufferWidth: 1920,
                pixelBufferHeight: 1080,
                orientation: orientation
            )
            #expect(s == CGSize(width: 1920, height: 1080))
        }
        for orientation in [CGImagePropertyOrientation.left, .right, .leftMirrored, .rightMirrored] {
            let s = GolfBallDetectorService.orientedImageSize(
                pixelBufferWidth: 1920,
                pixelBufferHeight: 1080,
                orientation: orientation
            )
            #expect(s == CGSize(width: 1080, height: 1920))
        }

        // 2. 画面端（四隅・枠外はみ出し）でも [0, 1] 範囲内に厳密収まり width/height を維持すること
        let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
        let cornerTargets = [
            CGRect(x: 0.0, y: 0.0, width: 0.05, height: 0.05),
            CGRect(x: 0.96, y: 0.0, width: 0.04, height: 0.04),
            CGRect(x: 0.0, y: 0.96, width: 0.04, height: 0.04),
            CGRect(x: 0.96, y: 0.96, width: 0.04, height: 0.04),
            CGRect(x: -0.05, y: 0.98, width: 0.08, height: 0.08)
        ]
        for target in cornerTargets {
            let roi = GolfBallDetectorService.crop640RegionOfInterest(
                around: target,
                orientedImageSize: CGSize(width: 1920, height: 1080)
            )
            #expect(roi.minX >= 0.0)
            #expect(roi.minY >= 0.0)
            #expect(roi.maxX <= 1.0)
            #expect(roi.maxY <= 1.0)
            #expect(fullFrame.contains(roi))
            #expect(abs(roi.width - (640.0 / 1920.0)) < 1e-6)
            #expect(abs(roi.height - (640.0 / 1080.0)) < 1e-6)
        }

        // 3. targetBox が 640px 相当を超える場合・フレーム全体 [0,1] を超える場合・異常サイズ時の安全性
        let wideTarget = CGRect(x: 0.15, y: 0.10, width: 0.75, height: 0.80)
        let wideROI = GolfBallDetectorService.crop640RegionOfInterest(
            around: wideTarget,
            orientedImageSize: CGSize(width: 1920, height: 1080)
        )
        #expect(fullFrame.contains(wideROI))
        #expect(abs(wideROI.width - 0.75) < 1e-6)
        #expect(abs(wideROI.height - 0.80) < 1e-6)

        let oversizedTarget = CGRect(x: -0.20, y: -0.30, width: 1.40, height: 1.50)
        let oversizedROI = GolfBallDetectorService.crop640RegionOfInterest(
            around: oversizedTarget,
            orientedImageSize: CGSize(width: 1920, height: 1080)
        )
        #expect(fullFrame.contains(oversizedROI))
        #expect(oversizedROI == fullFrame)

        let zeroSizeROI = GolfBallDetectorService.crop640RegionOfInterest(
            around: smallBox,
            orientedImageSize: .zero
        )
        #expect(zeroSizeROI == fullFrame)
    }

    @Test func unnormalizeBoundingBoxAndCameraSensorRectRoundTripAccurately() {
        let fullROI = CGRect(x: 0, y: 0, width: 1, height: 1)
        let sampleBox = CGRect(x: 0.25, y: 0.40, width: 0.12, height: 0.08)
        #expect(GolfBallDetectorService.unnormalizeBoundingBox(sampleBox, fromRegionOfInterest: fullROI) == sampleBox)

        // 1. フルフレーム正解矩形 -> ROI内正規化矩形 -> unnormalizeBoundingBox の往復誤差 < 1e-6
        let roundTripCases: [(size: CGSize, searchBox: CGRect, fullFrameBallBox: CGRect)] = [
            (
                CGSize(width: 1920, height: 1080),
                CGRect(x: 0.42, y: 0.30, width: 0.14, height: 0.20),
                CGRect(x: 0.48, y: 0.37, width: 0.018, height: 0.032)
            ),
            (
                CGSize(width: 1080, height: 1920),
                CGRect(x: 0.02, y: 0.03, width: 0.10, height: 0.10),
                CGRect(x: 0.05, y: 0.06, width: 0.024, height: 0.014)
            ),
            (
                CGSize(width: 3840, height: 2160),
                CGRect(x: 0.84, y: 0.78, width: 0.12, height: 0.16),
                CGRect(x: 0.91, y: 0.86, width: 0.015, height: 0.026)
            )
        ]
        for tc in roundTripCases {
            let roi = GolfBallDetectorService.crop640RegionOfInterest(
                around: tc.searchBox,
                orientedImageSize: tc.size
            )
            let roiLocalBox = CGRect(
                x: (tc.fullFrameBallBox.minX - roi.minX) / roi.width,
                y: (tc.fullFrameBallBox.minY - roi.minY) / roi.height,
                width: tc.fullFrameBallBox.width / roi.width,
                height: tc.fullFrameBallBox.height / roi.height
            )
            let restored = GolfBallDetectorService.unnormalizeBoundingBox(
                roiLocalBox,
                fromRegionOfInterest: roi
            )
            #expect(abs(restored.minX - tc.fullFrameBallBox.minX) < 1e-6)
            #expect(abs(restored.minY - tc.fullFrameBallBox.minY) < 1e-6)
            #expect(abs(restored.width - tc.fullFrameBallBox.width) < 1e-6)
            #expect(abs(restored.height - tc.fullFrameBallBox.height) < 1e-6)
        }

        // 2. 全8向きでの uprightVisionPoint 明示期待値テーブル検証 + rawBufferPoint 逆変換一致
        let rawSample = CGPoint(x: 0.20, y: 0.35)
        let pointExpectations: [(orientation: CGImagePropertyOrientation, expected: CGPoint)] = [
            (.up, CGPoint(x: 0.20, y: 0.65)),
            (.down, CGPoint(x: 0.80, y: 0.35)),
            (.right, CGPoint(x: 0.65, y: 0.80)),
            (.left, CGPoint(x: 0.35, y: 0.20)),
            (.upMirrored, CGPoint(x: 0.80, y: 0.65)),
            (.downMirrored, CGPoint(x: 0.20, y: 0.35)),
            (.leftMirrored, CGPoint(x: 0.35, y: 0.80)),
            (.rightMirrored, CGPoint(x: 0.65, y: 0.20))
        ]
        for item in pointExpectations {
            let upright = CameraManager.uprightVisionPoint(
                fromRawBufferPoint: rawSample,
                orientation: item.orientation
            )
            #expect(abs(upright.x - item.expected.x) < 1e-9)
            #expect(abs(upright.y - item.expected.y) < 1e-9)

            let rawBack = VideoAnalyzer.rawBufferPoint(
                fromVisionPoint: upright,
                orientation: item.orientation
            )
            #expect(abs(rawBack.x - rawSample.x) < 1e-9)
            #expect(abs(rawBack.y - rawSample.y) < 1e-9)
        }

        // 3. 全8向きでの sensorVisionRect <-> uprightVisionRect 明示期待値 & 往復一致検証
        let sensorRectSample = CGRect(x: 0.10, y: 0.20, width: 0.30, height: 0.15)
        // sensorRectSample corresponds to raw X in [0.10, 0.40], raw Y in [0.65, 0.80]
        let rectExpectations: [(orientation: CGImagePropertyOrientation, expected: CGRect)] = [
            (.up, CGRect(x: 0.10, y: 0.20, width: 0.30, height: 0.15)),
            (.down, CGRect(x: 0.60, y: 0.65, width: 0.30, height: 0.15)),
            (.right, CGRect(x: 0.20, y: 0.60, width: 0.15, height: 0.30)),
            (.left, CGRect(x: 0.65, y: 0.10, width: 0.15, height: 0.30)),
            (.upMirrored, CGRect(x: 0.60, y: 0.20, width: 0.30, height: 0.15)),
            (.downMirrored, CGRect(x: 0.10, y: 0.65, width: 0.30, height: 0.15)),
            (.leftMirrored, CGRect(x: 0.65, y: 0.60, width: 0.15, height: 0.30)),
            (.rightMirrored, CGRect(x: 0.20, y: 0.10, width: 0.15, height: 0.30))
        ]
        for item in rectExpectations {
            let upright = CameraManager.uprightVisionRect(
                fromSensorVisionRect: sensorRectSample,
                uprightOrientation: item.orientation
            )
            #expect(abs(upright.minX - item.expected.minX) < 1e-9)
            #expect(abs(upright.minY - item.expected.minY) < 1e-9)
            #expect(abs(upright.width - item.expected.width) < 1e-9)
            #expect(abs(upright.height - item.expected.height) < 1e-9)

            let sensorBack = CameraManager.sensorVisionRect(
                fromUprightVisionRect: upright,
                uprightOrientation: item.orientation
            )
            #expect(abs(sensorBack.minX - sensorRectSample.minX) < 1e-9)
            #expect(abs(sensorBack.minY - sensorRectSample.minY) < 1e-9)
            #expect(abs(sensorBack.width - sensorRectSample.width) < 1e-9)
            #expect(abs(sensorBack.height - sensorRectSample.height) < 1e-9)
        }
    }

    @Test func detectFlightBallResetsRegionOfInterestAfterROIAndFullFrameRuns() throws {
        guard let request = GolfBallDetectorService.shared.makeReusableRequest() else {
            Issue.record("MyObjectDetector 6 request could not be created")
            return
        }

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            1920,
            1080,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        guard let buffer = pixelBuffer else { return }

        let searchBox = CGRect(x: 0.82, y: 0.72, width: 0.16, height: 0.26)
        var roiConfig = AnalyzerConfig.Flight.default
        roiConfig.useCrop640ROI = true
        let roiResult = VideoAnalyzer.detectFlightBall(
            in: buffer,
            request: request,
            orientation: .up,
            searchBox: searchBox,
            config: roiConfig
        )
        #expect(!roiResult.diagnostics.contains(where: { $0.contains("request-failed") }))
        #expect(request.regionOfInterest == CGRect(x: 0, y: 0, width: 1, height: 1))

        var fullConfig = AnalyzerConfig.Flight.default
        fullConfig.useCrop640ROI = false
        let fullResult = VideoAnalyzer.detectFlightBall(
            in: buffer,
            request: request,
            orientation: .up,
            searchBox: searchBox,
            config: fullConfig
        )
        #expect(!fullResult.diagnostics.contains(where: { $0.contains("request-failed") }))
        #expect(request.regionOfInterest == CGRect(x: 0, y: 0, width: 1, height: 1))
    }

}

private final class MockStoreKitClient: StoreKitClientProtocol, @unchecked Sendable {
    var productsToReturn: [StoreProductSummary] = []
    var nextPurchaseOutcome: StorePurchaseOutcome = .userCancelled
    var entitlementToReturn = VerifiedEntitlementState(
        hasActiveProEntitlement: false,
        hasUnverifiedEntitlement: false
    )

    func fetchProducts(ids: [String]) async throws -> [StoreProductSummary] {
        productsToReturn.filter { ids.contains($0.id) }
    }

    func purchase(productID: String) async throws -> StorePurchaseOutcome {
        nextPurchaseOutcome
    }

    func currentProEntitlement(productID: String) async -> VerifiedEntitlementState {
        entitlementToReturn
    }

    func syncAndRestore(productID: String) async throws -> VerifiedEntitlementState {
        entitlementToReturn
    }

    func observeTransactionUpdates(
        productID: String,
        onEntitlementChanged: @escaping @Sendable (VerifiedEntitlementState) async -> Void
    ) -> Task<Void, Never> {
        Task {}
    }
}

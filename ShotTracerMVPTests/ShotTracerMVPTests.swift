//
//  ShotTracerMVPTests.swift
//  ShotTracerMVPTests
//
//  Created by 中江 宏仁 on 2026/02/07.
//

import Foundation
import Testing
import CoreGraphics
import CoreMedia
import ImageIO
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
        #expect(vm.selectedClub == "Driver")
        #expect(!MeasurementViewModel.supportedClubs.contains("Toy/Indoor"))
        #expect(MeasurementViewModel.supportedClubs == ["Driver", "3W", "5W", "7I", "9I", "PW", "SW"])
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

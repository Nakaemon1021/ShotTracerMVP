//
//  ShotTracerReviewTests.swift
//  ShotTracerMVPTests
//

import Testing
import AVFoundation
import CoreGraphics
import Foundation
@testable import ShotTracerMVP

@MainActor
struct ShotTracerReviewTests {

    // MARK: - 【2: 弾道推定の固定値・クラブ別パラメータ管理の検証】

    @Test func cameraCalibrationConfigConsolidatesStandbackAndHorizonConstants() {
        let standard = MeasurementViewModel.CameraCalibrationConfig.standard
        #expect(abs(standard.standbackMeters - 2.65) < 1e-9)
        #expect(abs(standard.horizonTangent - 0.115) < 1e-9)
    }

    @Test func clubCalibrationPreservesExactClubSpecsAndMetadata() {
        let driver = ClubCalibration.spec(for: "Driver")
        #expect(driver.baseSpeed == 60.5)
        #expect(driver.minSpeed == 46.0)
        #expect(driver.maxSpeed == 74.0)
        #expect(driver.baseLaunchDeg == 13.0)
        #expect(driver.minLaunchDeg == 8.5)
        #expect(driver.maxLaunchDeg == 17.2)
        #expect(driver.spinRPM == 2800.0)
        #expect(driver.baseCd == 0.198)

        let threeWood = ClubCalibration.spec(for: "3W")
        #expect(threeWood.baseSpeed == 56.2)
        #expect(threeWood.baseLaunchDeg == 13.8)
        #expect(threeWood.spinRPM == 3650.0)
        #expect(threeWood.baseCd == 0.200)

        let fiveWood = ClubCalibration.spec(for: "5W")
        #expect(fiveWood.baseSpeed == 53.0)
        #expect(fiveWood.baseLaunchDeg == 15.0)
        #expect(fiveWood.spinRPM == 4350.0)
        #expect(fiveWood.baseCd == 0.202)

        let sevenIron = ClubCalibration.spec(for: "7I")
        #expect(sevenIron.baseSpeed == 45.2)
        #expect(sevenIron.minSpeed == 34.5)
        #expect(sevenIron.maxSpeed == 53.6)
        #expect(sevenIron.baseLaunchDeg == 18.8)
        #expect(sevenIron.minLaunchDeg == 14.0)
        #expect(sevenIron.maxLaunchDeg == 22.2)
        #expect(sevenIron.spinRPM == 6250.0)
        #expect(sevenIron.baseCd == 0.205)

        let nineIron = ClubCalibration.spec(for: "9I")
        #expect(nineIron.baseSpeed == 41.2)
        #expect(nineIron.baseLaunchDeg == 22.4)
        #expect(nineIron.spinRPM == 7600.0)
        #expect(nineIron.baseCd == 0.207)

        let pitchingWedge = ClubCalibration.spec(for: "PW")
        #expect(pitchingWedge.baseSpeed == 38.2)
        #expect(pitchingWedge.baseLaunchDeg == 25.6)
        #expect(pitchingWedge.spinRPM == 8300.0)
        #expect(pitchingWedge.baseCd == 0.209)

        let sandWedge = ClubCalibration.spec(for: "SW")
        #expect(sandWedge.baseSpeed == 33.6)
        #expect(sandWedge.baseLaunchDeg == 29.8)
        #expect(sandWedge.spinRPM == 9100.0)
        #expect(sandWedge.baseCd == 0.212)

        // 未知クラブは標準アイアン（7I）へフォールバック
        let fallback = ClubCalibration.spec(for: "UnknownClub")
        #expect(fallback == sevenIron)

        #expect(ClubCalibration.rationales.count == MeasurementViewModel.supportedClubs.count)
        #expect(ClubCalibration.revisionHistory.count >= 2)
    }

    @Test func clubCalibrationRationalesAreMarkedUnverifiedAndFreeOfMeasuredClaims() {
        for club in MeasurementViewModel.supportedClubs {
            let rationale = ClubCalibration.rationale(for: club)
            #expect(rationale.validationStatus == .unverified, "\(club) は未検証であること")
            #expect(rationale.validatedOn == nil)
            #expect(rationale.sampleCount == 0)
            #expect(rationale.referenceSource.contains("経験的な暫定値（実測未検証）"))
            #expect(!rationale.referenceSource.contains("TrackMan"))
            #expect(!rationale.ballSpeedBasis.contains("実測比率"))
        }
        for revision in ClubCalibration.revisionHistory {
            #expect(!revision.summary.contains("実測統計"))
            #expect(!revision.summary.contains("TrackMan"))
            #expect(!revision.summary.contains("実測へ較正"))
            #expect(!revision.rationale.contains("実測統計"))
        }
    }

    // MARK: - 【3-1: videoNormalizedPoints 座標補正のテスト】

    @Test func videoNormalizedPointsPortraitAndLandscapeOrientations() {
        // 縦向き（iPhone 390x844 画面、1080x1920 縦動画、aspectFill で左右クロップ）
        let portraitView = CGSize(width: 390, height: 844)
        let portraitRender = CGSize(width: 1080, height: 1920)
        let portraitPts = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [
                CGPoint(x: 0.5, y: 0.5),
                CGPoint(x: 0.0, y: 0.0),
                CGPoint(x: 1.0, y: 1.0)
            ],
            previewBoundsSize: portraitView,
            renderSize: portraitRender
        )
        let expectedPortraitVisibleRatioX = (390.0 / 844.0) / (1080.0 / 1920.0)
        let expectedPortraitMarginX = (1.0 - expectedPortraitVisibleRatioX) * 0.5

        #expect(abs(portraitPts[0].x - 0.5) < 0.0001)
        #expect(abs(portraitPts[0].y - 0.5) < 0.0001)
        #expect(abs(portraitPts[1].x - expectedPortraitMarginX) < 0.0001)
        #expect(abs(portraitPts[1].y - 0.0) < 0.0001)
        #expect(abs(portraitPts[2].x - (1.0 - expectedPortraitMarginX)) < 0.0001)
        #expect(abs(portraitPts[2].y - 1.0) < 0.0001)

        // 横向き（iPhone 844x390 画面、1920x1080 横動画、aspectFill で上下クロップ）
        let landscapeView = CGSize(width: 844, height: 390)
        let landscapeRender = CGSize(width: 1920, height: 1080)
        let landscapePts = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [
                CGPoint(x: 0.5, y: 0.5),
                CGPoint(x: 0.0, y: 0.0),
                CGPoint(x: 1.0, y: 1.0)
            ],
            previewBoundsSize: landscapeView,
            renderSize: landscapeRender
        )
        let expectedLandscapeVisibleRatioY = (390.0 / 844.0) / (1080.0 / 1920.0)
        let expectedLandscapeMarginY = (1.0 - expectedLandscapeVisibleRatioY) * 0.5

        #expect(abs(landscapePts[0].x - 0.5) < 0.0001)
        #expect(abs(landscapePts[0].y - 0.5) < 0.0001)
        #expect(abs(landscapePts[1].x - 0.0) < 0.0001)
        #expect(abs(landscapePts[1].y - expectedLandscapeMarginY) < 0.0001)
        #expect(abs(landscapePts[2].x - 1.0) < 0.0001)
        #expect(abs(landscapePts[2].y - (1.0 - expectedLandscapeMarginY)) < 0.0001)

        // 完全16:9一致（クロップなし恒等写像）
        let exact16x9Pts = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [CGPoint(x: 0.2, y: 0.8)],
            previewBoundsSize: CGSize(width: 800, height: 450),
            renderSize: CGSize(width: 1920, height: 1080)
        )
        #expect(abs(exact16x9Pts[0].x - 0.2) < 0.0001)
        #expect(abs(exact16x9Pts[0].y - 0.8) < 0.0001)
    }

    @Test func videoNormalizedPointsAspectFillHorizontalAndVerticalCropRatios() {
        // 左右クロップ（300x600 ビューに 900x900 正方形レンダーを aspectFill 表示 → 左右25%ずつクロップ）
        let horizontalCropped = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [
                CGPoint(x: 0.0, y: 0.25),
                CGPoint(x: 0.5, y: 0.50),
                CGPoint(x: 1.0, y: 0.75)
            ],
            previewBoundsSize: CGSize(width: 300, height: 600),
            renderSize: CGSize(width: 900, height: 900)
        )
        #expect(abs(horizontalCropped[0].x - 0.25) < 0.0001)
        #expect(abs(horizontalCropped[0].y - 0.25) < 0.0001)
        #expect(abs(horizontalCropped[1].x - 0.50) < 0.0001)
        #expect(abs(horizontalCropped[1].y - 0.50) < 0.0001)
        #expect(abs(horizontalCropped[2].x - 0.75) < 0.0001)
        #expect(abs(horizontalCropped[2].y - 0.75) < 0.0001)

        // 上下クロップ（600x300 ビューに 900x900 正方形レンダーを aspectFill 表示 → 上下25%ずつクロップ）
        let verticalCropped = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [
                CGPoint(x: 0.25, y: 0.0),
                CGPoint(x: 0.50, y: 0.5),
                CGPoint(x: 0.75, y: 1.0)
            ],
            previewBoundsSize: CGSize(width: 600, height: 300),
            renderSize: CGSize(width: 900, height: 900)
        )
        #expect(abs(verticalCropped[0].x - 0.25) < 0.0001)
        #expect(abs(verticalCropped[0].y - 0.25) < 0.0001)
        #expect(abs(verticalCropped[1].x - 0.50) < 0.0001)
        #expect(abs(verticalCropped[1].y - 0.50) < 0.0001)
        #expect(abs(verticalCropped[2].x - 0.75) < 0.0001)
        #expect(abs(verticalCropped[2].y - 0.75) < 0.0001)
    }

    @Test func videoNormalizedPointsWithInvertedRenderSizeOrientation() {
        // 縦プレビュー（390x844）に対し renderSize が逆向き横（1920x1080）の場合
        let portraitPreviewVsLandscapeRender = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [
                CGPoint(x: 0.0, y: 0.0),
                CGPoint(x: 0.5, y: 0.5),
                CGPoint(x: 1.0, y: 1.0)
            ],
            previewBoundsSize: CGSize(width: 390, height: 844),
            renderSize: CGSize(width: 1920, height: 1080)
        )
        let scalePL = 844.0 / 1080.0
        let displayedWidthPL = 1920.0 * scalePL
        let cropXPL = (displayedWidthPL - 390.0) * 0.5
        let expectedLeftX = cropXPL / displayedWidthPL
        let expectedRightX = (390.0 + cropXPL) / displayedWidthPL

        #expect(abs(portraitPreviewVsLandscapeRender[0].x - expectedLeftX) < 0.0001)
        #expect(abs(portraitPreviewVsLandscapeRender[0].y - 0.0) < 0.0001)
        #expect(abs(portraitPreviewVsLandscapeRender[1].x - 0.5) < 0.0001)
        #expect(abs(portraitPreviewVsLandscapeRender[1].y - 0.5) < 0.0001)
        #expect(abs(portraitPreviewVsLandscapeRender[2].x - expectedRightX) < 0.0001)
        #expect(abs(portraitPreviewVsLandscapeRender[2].y - 1.0) < 0.0001)

        // 横プレビュー（844x390）に対し renderSize が逆向き縦（1080x1920）の場合
        let landscapePreviewVsPortraitRender = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [
                CGPoint(x: 0.0, y: 0.0),
                CGPoint(x: 0.5, y: 0.5),
                CGPoint(x: 1.0, y: 1.0)
            ],
            previewBoundsSize: CGSize(width: 844, height: 390),
            renderSize: CGSize(width: 1080, height: 1920)
        )
        #expect(abs(landscapePreviewVsPortraitRender[0].x - 0.0) < 0.0001)
        #expect(abs(landscapePreviewVsPortraitRender[0].y - expectedLeftX) < 0.0001)
        #expect(abs(landscapePreviewVsPortraitRender[1].x - 0.5) < 0.0001)
        #expect(abs(landscapePreviewVsPortraitRender[1].y - 0.5) < 0.0001)
        #expect(abs(landscapePreviewVsPortraitRender[2].x - 1.0) < 0.0001)
        #expect(abs(landscapePreviewVsPortraitRender[2].y - expectedRightX) < 0.0001)
    }

    @Test func videoNormalizedPointsHandlesOutOfBoundsAndZeroSizes() {
        // わずかな画面外は [-0.15, 1.15] のオーバースキャン範囲で保持し、極端な範囲外はクランプする
        let outOfBoundsPts = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: [
                CGPoint(x: -0.08, y: 1.08),
                CGPoint(x: -1.20, y: -2.50),
                CGPoint(x: 2.40, y: 3.10)
            ],
            previewBoundsSize: CGSize(width: 800, height: 450),
            renderSize: CGSize(width: 1920, height: 1080)
        )
        #expect(abs(outOfBoundsPts[0].x - (-0.08)) < 0.0001)
        #expect(abs(outOfBoundsPts[0].y - 1.08) < 0.0001)
        #expect(abs(outOfBoundsPts[1].x - (-0.15)) < 0.0001)
        #expect(abs(outOfBoundsPts[1].y - (-0.15)) < 0.0001)
        #expect(abs(outOfBoundsPts[2].x - 1.15) < 0.0001)
        #expect(abs(outOfBoundsPts[2].y - 1.15) < 0.0001)

        // プレビューまたはレンダーサイズが0の場合は元の点列をそのまま返す
        let input = [CGPoint(x: 0.4, y: 0.7)]
        let zeroPreview = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: input,
            previewBoundsSize: .zero,
            renderSize: CGSize(width: 1080, height: 1920)
        )
        let zeroRender = CameraManager.videoNormalizedPoints(
            fromViewNormalizedPoints: input,
            previewBoundsSize: CGSize(width: 390, height: 844),
            renderSize: .zero
        )
        #expect(zeroPreview == input)
        #expect(zeroRender == input)
    }

    // MARK: - 【4-1: HintKind 列挙型によるバナー判定テスト】

    @Test func hintKindEnumDrivesVisibleBannerWithoutChangingDisplayStrings() {
        let vm = MeasurementViewModel()
        #expect(vm.hintKind == .idleLiveDefault)
        #expect(vm.visibleHintText == "ボールをタップ、またはAuto Modeを開始")

        // ショット後の弾道表示中（idle + tracer > 1点）はアイドル案内を隠し、保存進行中・完了・エラーのみ表示
        vm.tracerPointsNormalized = [
            CGPoint(x: 0.50, y: 0.78),
            CGPoint(x: 0.51, y: 0.45),
            CGPoint(x: 0.52, y: 0.62)
        ]
        vm.phase = .idle
        vm.setHint(.idleLiveDefault)
        #expect(vm.visibleHintText == nil)

        vm.setHint(.liveSavingCompleted)
        #expect(vm.visibleHintText == "計測完了！動画を合成保存中...")

        vm.setHint(.savedToCameraRoll)
        #expect(vm.visibleHintText == "動画をカメラロールに保存しました！")
        vm.dismissPostShotSaveBannerImmediately()
        #expect(vm.visibleHintText == nil)

        vm.setHint(.sessionInterrupted("通話・他アプリの音声使用により一時停止しました"))
        #expect(vm.visibleHintText == "通話・他アプリの音声使用により一時停止しました")
    }

    // MARK: - 【4-2: 録画の割り込み（通話・Siri）の復帰テスト】

    @Test func phoneCallOrSiriInterruptionStopsArmedRecordingAndRecoversCleanly() async throws {
        let vm = MeasurementViewModel()
        vm.armTracking(
            atPixelPoint: CGPoint(x: 195, y: 600),
            in: CGSize(width: 390, height: 844)
        )
        vm.isRecording = true

        #expect(vm.phase == .armed)
        #expect(vm.armedRecordingURL != nil)
        #expect(vm.debugBoundingBoxNormalized != nil)
        #expect(vm.isSessionInterrupted == false)

        // 通話またはSiri起動による音声セッション割り込み通知（audioDeviceInUseByAnotherClient）を発火
        NotificationCenter.default.post(
            name: AVCaptureSession.wasInterruptedNotification,
            object: vm.camera.session,
            userInfo: [
                AVCaptureSessionInterruptionReasonKey:
                    AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue
            ]
        )
        try await Task.sleep(nanoseconds: 60_000_000)

        #expect(vm.isSessionInterrupted == true)
        #expect(vm.isRecording == false)
        #expect(vm.phase == .idle)
        #expect(vm.armedRecordingURL == nil)
        #expect(vm.debugBoundingBoxNormalized == nil)
        #expect(
            vm.hintKind == .sessionInterrupted("通話・他アプリの音声使用により一時停止しました")
        )
        #expect(vm.visibleHintText == "通話・他アプリの音声使用により一時停止しました")

        // 通話・Siri終了による割り込み解除通知（interruptionEndedNotification）で待機状態へ復帰
        NotificationCenter.default.post(
            name: AVCaptureSession.interruptionEndedNotification,
            object: vm.camera.session
        )
        try await Task.sleep(nanoseconds: 60_000_000)

        #expect(vm.isSessionInterrupted == false)
        #expect(vm.phase == .idle)
        #expect(vm.hintKind == .idleLiveDefault)
        #expect(vm.visibleHintText == "ボールをタップ、またはAuto Modeを開始")

        // 復帰後に再度手動ロックして計測待機へ入れることを確認
        vm.armTracking(
            atPixelPoint: CGPoint(x: 200, y: 610),
            in: CGSize(width: 390, height: 844)
        )
        #expect(vm.phase == .armed)
        #expect(vm.armedRecordingURL != nil)
        #expect(vm.visibleHintText == "準備完了（手動ロック）")
    }

    @Test func interruptionDuringContinuousAutoModeResetsAutoStateAndRecovers() async throws {
        let vm = MeasurementViewModel()
        vm.startAutoMode()
        #expect(vm.isContinuousAutoMode == true)
        #expect(vm.phase == .searching)

        // 他アプリによるカメラ使用割り込み（videoDeviceInUseByAnotherClient）
        NotificationCenter.default.post(
            name: AVCaptureSession.wasInterruptedNotification,
            object: vm.camera.session,
            userInfo: [
                AVCaptureSessionInterruptionReasonKey:
                    AVCaptureSession.InterruptionReason.videoDeviceInUseByAnotherClient.rawValue
            ]
        )
        try await Task.sleep(nanoseconds: 60_000_000)

        #expect(vm.isSessionInterrupted == true)
        #expect(vm.isContinuousAutoMode == false)
        #expect(vm.phase == .idle)
        #expect(vm.visibleHintText == "他アプリでカメラが使用中のため一時停止しました")

        // 割り込み解除後の復帰確認
        NotificationCenter.default.post(
            name: AVCaptureSession.interruptionEndedNotification,
            object: vm.camera.session
        )
        try await Task.sleep(nanoseconds: 60_000_000)

        #expect(vm.isSessionInterrupted == false)
        #expect(vm.hintKind == .idleLiveDefault)
        #expect(vm.visibleHintText == "ボールをタップ、またはAuto Modeを開始")
    }
}

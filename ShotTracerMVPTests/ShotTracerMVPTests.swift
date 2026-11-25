//
//  ShotTracerMVPTests.swift
//  ShotTracerMVPTests
//
//  Created by 中江 宏仁 on 2026/02/07.
//

import Testing
import CoreGraphics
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

}

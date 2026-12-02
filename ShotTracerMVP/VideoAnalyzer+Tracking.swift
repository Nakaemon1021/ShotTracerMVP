//
//  VideoAnalyzer+Tracking.swift
//  ShotTracerMVP
//
//  打球後の実測追跡ポイント判定および追跡ボックス拡張ヘルパー。
//

import Foundation
import Vision
import CoreGraphics
import CoreMedia

nonisolated extension VideoAnalyzer {

    struct PostImpactPointEvaluation: Equatable, Sendable {
        let acceptedPoint: TimedPoint?
        let distanceFromLast: CGFloat?
    }

    static func evaluatePostImpactTrackingPoint(
        center: CGPoint,
        presentationTime: CMTime,
        initialPoint: CGPoint,
        lastTrajectoryPoint: CGPoint?,
        confidence: VNConfidence,
        trackerColorDiff: Float,
        trackingFrameCount: Int,
        config: AnalyzerConfig.Tracking
    ) -> PostImpactPointEvaluation {
        let dxFromStart = center.x - initialPoint.x
        let filteredCenter = CGPoint(
            x: initialPoint.x + dxFromStart * CGFloat(config.filterRate),
            y: center.y
        )

        var isValidTrackingPoint = true
        if confidence < config.minConfidence { isValidTrackingPoint = false }
        if trackerColorDiff > config.maxTrackerColorDiff { isValidTrackingPoint = false }

        if let lastPt = lastTrajectoryPoint {
            let deltaX = filteredCenter.x - lastPt.x
            let deltaY = filteredCenter.y - lastPt.y
            let horizontalMove = abs(deltaX)
            let verticalMove = abs(deltaY)
            let totalMove = hypot(deltaX, deltaY)

            let directionIsAcceptable = (trackingFrameCount <= config.earlyFrameCount)
                ? (deltaY < CGFloat(config.earlyMaxDeltaY))
                : true
            let moveIsLargeEnough = totalMove > CGFloat(config.minMove)
            let moveIsNotExcessive = totalMove < CGFloat(config.maxMove)
            let horizontalMoveIsReasonable =
                horizontalMove < CGFloat(config.horizontalFree) ||
                horizontalMove < max(
                    verticalMove * CGFloat(config.horizontalVerticalRatio),
                    CGFloat(config.horizontalMin)
                )

            if !directionIsAcceptable || !moveIsLargeEnough || !moveIsNotExcessive || !horizontalMoveIsReasonable {
                isValidTrackingPoint = false
            }
        }

        guard isValidTrackingPoint else {
            return PostImpactPointEvaluation(acceptedPoint: nil, distanceFromLast: nil)
        }

        if let lastPt = lastTrajectoryPoint {
            let distance = hypot(filteredCenter.x - lastPt.x, filteredCenter.y - lastPt.y)
            if distance > CGFloat(config.minMove) {
                return PostImpactPointEvaluation(
                    acceptedPoint: TimedPoint(point: filteredCenter, presentationTime: presentationTime),
                    distanceFromLast: distance
                )
            }
            return PostImpactPointEvaluation(acceptedPoint: nil, distanceFromLast: nil)
        } else {
            return PostImpactPointEvaluation(
                acceptedPoint: TimedPoint(point: filteredCenter, presentationTime: presentationTime),
                distanceFromLast: nil
            )
        }
    }

    static func makeExpandedPostImpactObservation(
        from observation: VNDetectedObjectObservation,
        config: AnalyzerConfig.Tracking
    ) -> VNDetectedObjectObservation? {
        let originalBox = observation.boundingBox
        let expandedWidth = min(
            originalBox.width + CGFloat(config.observationExpandMargin),
            CGFloat(config.observationExpandMax)
        )
        let expandedHeight = min(
            originalBox.height + CGFloat(config.observationExpandMargin),
            CGFloat(config.observationExpandMax)
        )
        let expandedBox = CGRect(
            x: originalBox.midX - expandedWidth / 2,
            y: originalBox.midY - expandedHeight / 2,
            width: expandedWidth,
            height: expandedHeight
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return (expandedBox.width > 0 && expandedBox.height > 0)
            ? VNDetectedObjectObservation(boundingBox: expandedBox)
            : nil
    }

    static func makeExpandedBurstObservation(
        from observation: VNDetectedObjectObservation,
        config: AnalyzerConfig.Tracking
    ) -> VNDetectedObjectObservation {
        let expandedBox = observation.boundingBox
            .insetBy(
                dx: -CGFloat(config.burstInsetDx),
                dy: -CGFloat(config.burstInsetDy)
            )
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return (expandedBox.width > 0 && expandedBox.height > 0)
            ? VNDetectedObjectObservation(boundingBox: expandedBox)
            : observation
    }
}

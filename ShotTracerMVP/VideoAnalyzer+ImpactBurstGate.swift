//
//  VideoAnalyzer+ImpactBurstGate.swift
//  ShotTracerMVP
//
//  原点色差・トラッカー色差の変化からインパクト前後のバースト解析窓を制御するゲート。
//

import Foundation
import CoreMedia

nonisolated extension VideoAnalyzer {

    nonisolated struct ImpactBurstGate: Sendable {
        let config: AnalyzerConfig.Burst
        private(set) var burstUntil: CMTime = .invalid
        private(set) var canTriggerOriginBurst: Bool = true
        private(set) var canTriggerTrackerBurst: Bool = false
        private var originStableFrames: Int = 0
        private var trackerStableFrames: Int = 0

        init(config: AnalyzerConfig.Burst = .default) {
            self.config = config
        }

        func isBurstActive(at time: CMTime) -> Bool {
            burstUntil.isValid && CMTimeCompare(time, burstUntil) <= 0
        }

        mutating func resetTrackerStability() {
            canTriggerTrackerBurst = false
            trackerStableFrames = 0
        }

        mutating func evaluate(
            at presentationTime: CMTime,
            duration: CMTime,
            originColorDiff: Float,
            trackerColorDiff: Float,
            hasTrackerColorSample: Bool
        ) -> Bool {
            if isBurstActive(at: presentationTime) {
                // バースト中は両条件を非武装に保ち、バースト中に原点色が変化しても終了直後に再発火させない
                canTriggerOriginBurst = false
                canTriggerTrackerBurst = false
                originStableFrames = 0
                trackerStableFrames = 0
                return false
            }

            if originColorDiff < config.originStableColorDiff {
                originStableFrames += 1
                if originStableFrames >= config.originStableFramesRequired {
                    canTriggerOriginBurst = true
                }
            } else {
                originStableFrames = 0
            }

            if hasTrackerColorSample && trackerColorDiff < config.trackerStableColorDiff {
                trackerStableFrames += 1
                if trackerStableFrames >= config.trackerStableFramesRequired {
                    canTriggerTrackerBurst = true
                }
            } else {
                trackerStableFrames = 0
            }

            let shouldTriggerOrigin = canTriggerOriginBurst && originColorDiff >= config.originTriggerColorDiff
            let shouldTriggerTracker =
                canTriggerTrackerBurst &&
                hasTrackerColorSample &&
                trackerColorDiff >= config.trackerTriggerColorDiff

            guard shouldTriggerOrigin || shouldTriggerTracker else {
                return false
            }

            canTriggerOriginBurst = false
            canTriggerTrackerBurst = false
            originStableFrames = 0
            trackerStableFrames = 0
            burstUntil = CMTimeAdd(presentationTime, duration)
            return true
        }
    }
}

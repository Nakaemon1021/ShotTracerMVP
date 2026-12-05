//
//  ClubCalibration.swift
//  ShotTracerMVP
//

import Foundation

nonisolated struct ClubCalibrationSpec: Equatable, Sendable {
    let baseSpeed: Double       // [m/s] 標準ボール初速（MAP事前分布平均・フォールバック初速）
    let minSpeed: Double        // [m/s] 推定探索下限ボール初速
    let maxSpeed: Double        // [m/s] 推定探索上限ボール初速
    let baseLaunchDeg: Double   // [deg] 標準打ち出し角（MAP事前分布平均・フォールバック角度）
    let minLaunchDeg: Double    // [deg] 推定探索下限打ち出し角
    let maxLaunchDeg: Double    // [deg] 推定探索上限打ち出し角
    let spinRPM: Double         // [rpm] 標準バックスピン量（マグヌス揚力・スピン抗力算出用）
    let baseCd: Double          // [-]   無スピン基準抗力係数 Cd0（ディンプル球空力モデル基底値）
}

/// 較正値が実測データで検証済みかどうか。
/// - `unverified`: 経験的な暫定値。TrackMan 等の実測データとの照合は未実施。
/// - `verified`: 実測データ（検証日・サンプル数を併記）で照合済み。
nonisolated enum ClubValidationStatus: String, Equatable, Sendable {
    case unverified
    case verified
}

nonisolated struct ClubCalibrationRationale: Equatable, Sendable {
    let club: String
    let referenceSource: String
    let targetGolferProfile: String
    let ballSpeedBasis: String
    let launchAndSpinBasis: String
    let dragCoefficientBasis: String
    /// 検証状態（既定: 未検証）。検証を実施したら `verified` と下記2項目を更新する。
    var validationStatus: ClubValidationStatus = .unverified
    /// 検証日（ISO 8601 形式 `yyyy-MM-dd`）。未検証なら nil。
    var validatedOn: String? = nil
    /// 検証に使った実測ショット数。未検証なら 0。
    var sampleCount: Int = 0
}

nonisolated struct ClubCalibrationRevision: Equatable, Sendable {
    let version: String
    let date: String
    let affectedClubs: [String]
    let summary: String
    let rationale: String
}

nonisolated enum ClubCalibration {

    static let revisionHistory: [ClubCalibrationRevision] = [
        ClubCalibrationRevision(
            version: "1.0.0",
            date: "2026-02-07",
            affectedClubs: ["Driver", "3W", "5W", "7I", "9I", "PW", "SW"],
            summary: "初期MVP向けクラブ別ヒューリスティック初期値の設定",
            rationale: "2D画面上の見かけ移動速度を簡易スケーリングする初期モデル向けに暫定パラメータを定義。"
        ),
        ClubCalibrationRevision(
            version: "2.0.0",
            date: "2026-11-27",
            affectedClubs: ["Driver", "3W", "5W", "7I", "9I", "PW", "SW"],
            summary: "3Dピンホール逆投影＋MAP推定導入に伴い、一般的な練習場ユーザー層を想定した経験的な暫定値（実測未検証）へ再設定",
            rationale: "ツアープロ基準の過大な初速・低スピン値により7Iで213y等の過大推定が発生していた問題を解消するため、一般的な練習場ユーザー層（想定: Driver HS 40〜42 m/s、7I Carry 約145〜150 yd）を目安に、ボール初速・打ち出し角・バックスピン量・ディンプル球基底抗力係数(baseCd)を経験的な暫定値（実測未検証）として全面再設定。TrackMan 等の実測データとの照合は未実施。"
        )
    ]

    static let rationales: [String: ClubCalibrationRationale] = [
        "Driver": ClubCalibrationRationale(
            club: "Driver",
            referenceSource: "経験的な暫定値（実測未検証）／想定: 一般男性アマチュア（HS 40–42 m/s）、ディンプル球の一般的な空力特性",
            targetGolferProfile: "一般男性アマチュア（ドライバーキャリー約215〜225yd）",
            ballSpeedBasis: "ミート率1.44〜1.46想定で基準初速 60.5 m/s、ミスヒット〜ハードヒットをカバーする 46.0〜74.0 m/s を探索範囲に設定。",
            launchAndSpinBasis: "標準ロフト10.5°での適正打ち出し 13.0°（範囲 8.5°〜17.2°）、スピン量 2800 rpm を採用。",
            dragCoefficientBasis: "高レイノルズ数領域（Re ≈ 1.8×10^5）のディンプル球超臨界抗力係数として baseCd = 0.198 を採用。"
        ),
        "3W": ClubCalibrationRationale(
            club: "3W",
            referenceSource: "経験的な暫定値（実測未検証）／想定: 一般男性アマチュアのフェアウェイウッド",
            targetGolferProfile: "一般男性アマチュア（3Wキャリー約195〜205yd）",
            ballSpeedBasis: "基準初速 56.2 m/s（探索範囲 42.5〜68.5 m/s）。Driver比で約7%減衰する経験的な比率で設定（実測未検証）。",
            launchAndSpinBasis: "ロフト15°前後に対応し基準打ち出し角 13.8°（範囲 9.5°〜18.0°）、スピン量 3650 rpm を採用。",
            dragCoefficientBasis: "初速低下に伴うわずかな遷移領域寄与を反映し baseCd = 0.200 を採用。"
        ),
        "5W": ClubCalibrationRationale(
            club: "5W",
            referenceSource: "経験的な暫定値（実測未検証）／想定: 一般男性アマチュアのフェアウェイウッド",
            targetGolferProfile: "一般男性アマチュア（5Wキャリー約180〜192yd）",
            ballSpeedBasis: "基準初速 53.0 m/s（探索範囲 40.0〜64.5 m/s）。",
            launchAndSpinBasis: "ロフト18°前後に対応し基準打ち出し角 15.0°（範囲 11.0°〜19.4°）、スピン量 4350 rpm を採用。",
            dragCoefficientBasis: "中高速域のディンプル抗力特性に合わせ baseCd = 0.202 を採用。"
        ),
        "7I": ClubCalibrationRationale(
            club: "7I",
            referenceSource: "経験的な暫定値（実測未検証）／想定: 一般男性アマチュアの7番アイアン、練習場ボール使用",
            targetGolferProfile: "一般男性アマチュア（7Iキャリー約142〜152yd、最高到達点約78〜88ft）",
            ballSpeedBasis: "基準初速 45.2 m/s（約101 mph、探索範囲 34.5〜53.6 m/s）。2ピース練習場ボールの初速抑制も考慮。",
            launchAndSpinBasis: "ロフト30°〜34°帯の平均打ち出し角 18.8°（範囲 14.0°〜22.2°）、スピン量 6250 rpm を採用。",
            dragCoefficientBasis: "中速域＋アイアンスピン領域の基底抗力として baseCd = 0.205 を採用。"
        ),
        "9I": ClubCalibrationRationale(
            club: "9I",
            referenceSource: "経験的な暫定値（実測未検証）／想定: 一般男性アマチュアのショートアイアン",
            targetGolferProfile: "一般男性アマチュア（9Iキャリー約120〜132yd）",
            ballSpeedBasis: "基準初速 41.2 m/s（探索範囲 31.0〜48.5 m/s）。",
            launchAndSpinBasis: "ロフト40°〜42°帯の平均打ち出し角 22.4°（範囲 17.5°〜26.0°）、スピン量 7600 rpm を採用。",
            dragCoefficientBasis: "ショートアイアン速度域の基底抗力として baseCd = 0.207 を採用。"
        ),
        "PW": ClubCalibrationRationale(
            club: "PW",
            referenceSource: "経験的な暫定値（実測未検証）／想定: 一般男性アマチュアのウェッジ",
            targetGolferProfile: "一般男性アマチュア（PWキャリー約105〜116yd）",
            ballSpeedBasis: "基準初速 38.2 m/s（探索範囲 28.0〜45.5 m/s）。",
            launchAndSpinBasis: "ロフト44°〜46°帯の平均打ち出し角 25.6°（範囲 20.5°〜30.0°）、スピン量 8300 rpm を採用。",
            dragCoefficientBasis: "中低速・高スピン域の基底抗力として baseCd = 0.209 を採用。"
        ),
        "SW": ClubCalibrationRationale(
            club: "SW",
            referenceSource: "経験的な暫定値（実測未検証）／想定: 一般男性アマチュアのサンドウェッジ",
            targetGolferProfile: "一般男性アマチュア（SWフルショットキャリー約80〜90yd）",
            ballSpeedBasis: "基準初速 33.6 m/s（探索範囲 22.0〜40.0 m/s）。ハーフ〜フルショットを許容。",
            launchAndSpinBasis: "ロフト54°〜58°帯の平均打ち出し角 29.8°（範囲 24.0°〜35.0°）、スピン量 9100 rpm を採用。",
            dragCoefficientBasis: "低レイノルズ数寄りのウェッジ弾道基底抗力として baseCd = 0.212 を採用。"
        )
    ]

    static func rationale(for club: String) -> ClubCalibrationRationale {
        rationales[club] ?? rationales["7I"]!
    }

    static func spec(for club: String) -> ClubCalibrationSpec {
        switch club {
        case "Driver":
            return ClubCalibrationSpec(
                baseSpeed: 60.5,
                minSpeed: 46.0,
                maxSpeed: 74.0,
                baseLaunchDeg: 13.0,
                minLaunchDeg: 8.5,
                maxLaunchDeg: 17.2,
                spinRPM: 2800.0,
                baseCd: 0.198
            )
        case "3W":
            return ClubCalibrationSpec(
                baseSpeed: 56.2,
                minSpeed: 42.5,
                maxSpeed: 68.5,
                baseLaunchDeg: 13.8,
                minLaunchDeg: 9.5,
                maxLaunchDeg: 18.0,
                spinRPM: 3650.0,
                baseCd: 0.200
            )
        case "5W":
            return ClubCalibrationSpec(
                baseSpeed: 53.0,
                minSpeed: 40.0,
                maxSpeed: 64.5,
                baseLaunchDeg: 15.0,
                minLaunchDeg: 11.0,
                maxLaunchDeg: 19.4,
                spinRPM: 4350.0,
                baseCd: 0.202
            )
        case "7I":
            return ClubCalibrationSpec(
                baseSpeed: 45.2,
                minSpeed: 34.5,
                maxSpeed: 53.6,
                baseLaunchDeg: 18.8,
                minLaunchDeg: 14.0,
                maxLaunchDeg: 22.2,
                spinRPM: 6250.0,
                baseCd: 0.205
            )
        case "9I":
            return ClubCalibrationSpec(
                baseSpeed: 41.2,
                minSpeed: 31.0,
                maxSpeed: 48.5,
                baseLaunchDeg: 22.4,
                minLaunchDeg: 17.5,
                maxLaunchDeg: 26.0,
                spinRPM: 7600.0,
                baseCd: 0.207
            )
        case "PW":
            return ClubCalibrationSpec(
                baseSpeed: 38.2,
                minSpeed: 28.0,
                maxSpeed: 45.5,
                baseLaunchDeg: 25.6,
                minLaunchDeg: 20.5,
                maxLaunchDeg: 30.0,
                spinRPM: 8300.0,
                baseCd: 0.209
            )
        case "SW":
            return ClubCalibrationSpec(
                baseSpeed: 33.6,
                minSpeed: 22.0,
                maxSpeed: 40.0,
                baseLaunchDeg: 29.8,
                minLaunchDeg: 24.0,
                maxLaunchDeg: 35.0,
                spinRPM: 9100.0,
                baseCd: 0.212
            )
        default:
            return ClubCalibrationSpec(
                baseSpeed: 45.2,
                minSpeed: 34.5,
                maxSpeed: 53.6,
                baseLaunchDeg: 18.8,
                minLaunchDeg: 14.0,
                maxLaunchDeg: 22.2,
                spinRPM: 6250.0,
                baseCd: 0.205
            )
        }
    }
}

// MARK: - クラブ帯（ClubBand）定義・既存 ClubCalibration からの代表値導出・自動判定

/// 「自動（Auto）」選択時に観測値から切り替える3段階のクラブ帯。
nonisolated enum ClubBand: String, CaseIterable, Codable, Equatable, Sendable {
    /// ドライバー〜フェアウェイウッド上位（Driver, 3W）
    case driver
    /// フェアウェイウッド下位・長いアイアン〜ミドルアイアン（5W, 7I）
    case mid
    /// ショートアイアン〜ウェッジ（9I, PW, SW）
    case short

    /// 各帯を構成する既存の ClubCalibration 定義済みクラブ一覧。
    var memberClubs: [String] {
        switch self {
        case .driver:
            return ["Driver", "3W"]
        case .mid:
            return ["5W", "7I"]
        case .short:
            return ["9I", "PW", "SW"]
        }
    }

    /// 手動クラブ名に対応する期待クラブ帯（評価・回帰比較用）。
    static func expectedBand(forClub club: String) -> ClubBand? {
        for band in Self.allCases where band.memberClubs.contains(club) {
            return band
        }
        return nil
    }
}

/// 自動判定で広範囲事前分布（wideSpec）へフォールバックした理由。
nonisolated enum ClubBandFallbackReason: String, Codable, Equatable, Sendable {
    case insufficientObservations
    case ambiguousBoundary
}

/// 自動判定の結果（UIには表示せず、結果保持・ログ・テスト検証でのみ使用する）。
nonisolated struct ClubBandResolution: Codable, Equatable, Sendable {
    let resolvedBand: ClubBand?
    let confidence: Double
    let usedWideFallback: Bool
    let fallbackReason: ClubBandFallbackReason?
    let provisionalBallSpeedMS: Double?
    let provisionalLaunchDeg: Double?
    let observationFrameCount: Int
}

nonisolated extension ClubCalibration {
    /// クラブ未指定（自動判定）を表す選択値。
    static let autoOption = "Auto"

    /// 既存の較正値を持つ全7番手。
    static let allManualClubs: [String] = ["Driver", "3W", "5W", "7I", "9I", "PW", "SW"]

    /// 指定された既存クラブ群の `ClubCalibrationSpec` のみから代表パラメータを導出する（新規数値の創作なし）。
    /// - 探索範囲（min/max）: 構成クラブ群の最小値〜最大値の包絡
    /// - 基準値（baseSpeed, baseLaunchDeg, spinRPM, baseCd）: 構成クラブ群の算術平均
    static func derivedSpec(fromClubs clubs: [String]) -> ClubCalibrationSpec {
        let specs = clubs.map { spec(for: $0) }
        guard !specs.isEmpty else {
            return spec(for: "7I")
        }
        let count = Double(specs.count)
        return ClubCalibrationSpec(
            baseSpeed: specs.reduce(0.0) { $0 + $1.baseSpeed } / count,
            minSpeed: specs.map(\.minSpeed).min()!,
            maxSpeed: specs.map(\.maxSpeed).max()!,
            baseLaunchDeg: specs.reduce(0.0) { $0 + $1.baseLaunchDeg } / count,
            minLaunchDeg: specs.map(\.minLaunchDeg).min()!,
            maxLaunchDeg: specs.map(\.maxLaunchDeg).max()!,
            spinRPM: specs.reduce(0.0) { $0 + $1.spinRPM } / count,
            baseCd: specs.reduce(0.0) { $0 + $1.baseCd } / count
        )
    }

    /// 指定したクラブ帯の代表 `ClubCalibrationSpec`。
    static func spec(for band: ClubBand) -> ClubCalibrationSpec {
        derivedSpec(fromClubs: band.memberClubs)
    }

    /// 全クラブを覆う広い事前分布（暫定推定および曖昧・観測不足時のフォールバック用）。
    static var wideSpec: ClubCalibrationSpec {
        derivedSpec(fromClubs: allManualClubs)
    }

    /// 既存7番手（打ち出し角昇順: Driver → SW）の `ClubCalibrationSpec` を線形補間する。
    /// 広範囲の暫定推定時に、特定番手へ偏らせず全打ち出し角域で整合する空力値・初速リッジ正則化を導出するために用いる（新規数値の創作なし）。
    static func interpolatedSpec(forLaunchDeg launchDeg: Double) -> ClubCalibrationSpec {
        let orderedSpecs = allManualClubs.map { spec(for: $0) }
        guard let first = orderedSpecs.first, let last = orderedSpecs.last else {
            return spec(for: "7I")
        }
        if launchDeg <= first.baseLaunchDeg {
            return first
        }
        if launchDeg >= last.baseLaunchDeg {
            return last
        }
        for i in 0..<(orderedSpecs.count - 1) {
            let a = orderedSpecs[i]
            let b = orderedSpecs[i + 1]
            if launchDeg >= a.baseLaunchDeg && launchDeg <= b.baseLaunchDeg {
                let span = max(b.baseLaunchDeg - a.baseLaunchDeg, 1e-6)
                let t = (launchDeg - a.baseLaunchDeg) / span
                return ClubCalibrationSpec(
                    baseSpeed: a.baseSpeed + (b.baseSpeed - a.baseSpeed) * t,
                    minSpeed: a.minSpeed + (b.minSpeed - a.minSpeed) * t,
                    maxSpeed: a.maxSpeed + (b.maxSpeed - a.maxSpeed) * t,
                    baseLaunchDeg: launchDeg,
                    minLaunchDeg: a.minLaunchDeg + (b.minLaunchDeg - a.minLaunchDeg) * t,
                    maxLaunchDeg: a.maxLaunchDeg + (b.maxLaunchDeg - a.maxLaunchDeg) * t,
                    spinRPM: a.spinRPM + (b.spinRPM - a.spinRPM) * t,
                    baseCd: a.baseCd + (b.baseCd - a.baseCd) * t
                )
            }
        }
        return last
    }
}

nonisolated enum ClubBandClassifier {
    /// 観測フレーム不足時の広範囲フォールバック結果を生成する。
    static func insufficientObservationsResolution(observationFrameCount: Int) -> ClubBandResolution {
        ClubBandResolution(
            resolvedBand: nil,
            confidence: 0.0,
            usedWideFallback: true,
            fallbackReason: .insufficientObservations,
            provisionalBallSpeedMS: nil,
            provisionalLaunchDeg: nil,
            observationFrameCount: max(0, observationFrameCount)
        )
    }

    /// 暫定推定された初速・打ち出し角からクラブ帯を判定する（ヒステリシスおよび曖昧フォールバック付き）。
    static func classify(
        provisionalSpeedMS: Double,
        provisionalLaunchDeg: Double,
        observationFrameCount: Int,
        previousBand: ClubBand? = nil,
        config: AnalyzerConfig.ClubBandClassification = .default
    ) -> ClubBandResolution {
        guard observationFrameCount >= config.minObservationFrames else {
            return insufficientObservationsResolution(observationFrameCount: observationFrameCount)
        }

        // ヒステリシス符号: 前回帯から離れる側へ実効境界をシフトしてチャタリングを防ぐ
        let dmShiftSign: Double
        switch previousBand {
        case .driver: dmShiftSign = -1.0
        case .mid:    dmShiftSign = +1.0
        default:      dmShiftSign = 0.0
        }

        let msShiftSign: Double
        switch previousBand {
        case .mid:   msShiftSign = -1.0
        case .short: msShiftSign = +1.0
        default:     msShiftSign = 0.0
        }

        let dmSpeedEff = config.driverMidSpeedBoundaryMS + dmShiftSign * config.speedHysteresisMS
        let dmLaunchEff = config.driverMidLaunchBoundaryDeg - dmShiftSign * config.launchHysteresisDeg

        let msSpeedEff = config.midShortSpeedBoundaryMS + msShiftSign * config.speedHysteresisMS
        let msLaunchEff = config.midShortLaunchBoundaryDeg - msShiftSign * config.launchHysteresisDeg

        let speedScale = max(0.1, config.speedMarginScaleMS)
        let launchScale = max(0.1, config.launchMarginScaleDeg)
        let weightSum = max(1e-6, config.speedWeight + config.launchWeight)
        let wV = config.speedWeight / weightSum
        let wTh = config.launchWeight / weightSum

        let dmMv = (provisionalSpeedMS - dmSpeedEff) / speedScale
        let dmMth = (dmLaunchEff - provisionalLaunchDeg) / launchScale
        let marginDM = wV * dmMv + wTh * dmMth
        let oppositionDM = (dmMv * dmMth < 0.0) ? abs(dmMv - dmMth) : 0.0

        let msMv = (provisionalSpeedMS - msSpeedEff) / speedScale
        let msMth = (msLaunchEff - provisionalLaunchDeg) / launchScale
        let marginMS = wV * msMv + wTh * msMth
        let oppositionMS = (msMv * msMth < 0.0) ? abs(msMv - msMth) : 0.0

        let obsFactor = 0.70 + 0.30 * min(
            1.0,
            Double(observationFrameCount) / Double(max(1, config.fullConfidenceObservationFrames))
        )

        // どちらかの実効境界デッドバンド内にある場合は曖昧として広範囲へフォールバック
        if abs(marginDM) < config.ambiguousMarginThreshold || abs(marginMS) < config.ambiguousMarginThreshold {
            let nearest = min(abs(marginDM), abs(marginMS))
            let rawConf = (1.0 - exp(-1.35 * nearest)) * obsFactor
            let cappedConf = min(rawConf, max(0.0, config.minConfidenceForBandLock * 0.95))
            return ClubBandResolution(
                resolvedBand: nil,
                confidence: min(1.0, max(0.0, cappedConf)),
                usedWideFallback: true,
                fallbackReason: .ambiguousBoundary,
                provisionalBallSpeedMS: provisionalSpeedMS,
                provisionalLaunchDeg: provisionalLaunchDeg,
                observationFrameCount: observationFrameCount
            )
        }

        let candidateBand: ClubBand
        let activeMargin: Double
        let activeOpposition: Double

        if marginDM >= config.ambiguousMarginThreshold {
            candidateBand = .driver
            activeMargin = marginDM
            activeOpposition = oppositionDM
        } else if marginMS <= -config.ambiguousMarginThreshold {
            candidateBand = .short
            activeMargin = abs(marginMS)
            activeOpposition = oppositionMS
        } else {
            candidateBand = .mid
            activeMargin = min(abs(marginDM), marginMS)
            activeOpposition = max(oppositionDM, oppositionMS)
        }

        // 初速と打ち出し角が境界を挟んで大きく逆方向へ矛盾する場合は曖昧としてフォールバック
        if activeOpposition > config.maxSpeedLaunchDisagreement {
            let cappedConf = max(0.0, config.minConfidenceForBandLock * 0.80)
            return ClubBandResolution(
                resolvedBand: nil,
                confidence: min(1.0, cappedConf),
                usedWideFallback: true,
                fallbackReason: .ambiguousBoundary,
                provisionalBallSpeedMS: provisionalSpeedMS,
                provisionalLaunchDeg: provisionalLaunchDeg,
                observationFrameCount: observationFrameCount
            )
        }

        let oppositionPenalty = max(
            0.0,
            1.0 - max(0.0, activeOpposition - 1.0) / max(0.5, config.maxSpeedLaunchDisagreement)
        )
        let marginConfidence = 1.0 - exp(-1.35 * activeMargin)
        let confidence = min(1.0, max(0.0, marginConfidence * obsFactor * oppositionPenalty))

        if confidence < config.minConfidenceForBandLock {
            return ClubBandResolution(
                resolvedBand: nil,
                confidence: confidence,
                usedWideFallback: true,
                fallbackReason: .ambiguousBoundary,
                provisionalBallSpeedMS: provisionalSpeedMS,
                provisionalLaunchDeg: provisionalLaunchDeg,
                observationFrameCount: observationFrameCount
            )
        }

        return ClubBandResolution(
            resolvedBand: candidateBand,
            confidence: confidence,
            usedWideFallback: false,
            fallbackReason: nil,
            provisionalBallSpeedMS: provisionalSpeedMS,
            provisionalLaunchDeg: provisionalLaunchDeg,
            observationFrameCount: observationFrameCount
        )
    }
}

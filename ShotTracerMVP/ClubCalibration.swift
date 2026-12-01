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

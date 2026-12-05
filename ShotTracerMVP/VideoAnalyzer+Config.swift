//
//  VideoAnalyzer+Config.swift
//  ShotTracerMVP
//
//  VideoAnalyzer が使う判定閾値・探索範囲・フレーム数などの集約先。
//  各項目の `default` は、集約前に VideoAnalyzer.swift 内へ直書きされていた値と完全に同一。
//  （リファクタリングのみ。値を変える場合は別コミットで、回帰テストのベースライン更新とセットで行うこと）
//
//  単位の凡例:
//    - 「正規化」: 画面（動画）サイズを 1.0 とした比率。縦は上が小さい画面座標、Vision 座標は上が大きい座標
//    - 「色差」: RGB 各成分の差の平均 / 255（0〜1）
//    - 「フレーム」: 解析対象として処理されたフレーム数（既定は約 1/30 秒間隔）
//

import Foundation
import CoreMedia

nonisolated struct AnalyzerConfig: Sendable, Equatable, Codable {
    var sampling: Sampling = .default
    var geometry: Geometry = .default
    var burst: Burst = .default
    var ballCore: BallCore = .default
    var launch: Launch = .default
    var flight: Flight = .default
    var tracking: Tracking = .default
    var shotSamples: ShotSamples = .default
    var clubBand: ClubBandClassification = .default

    /// 現行動作と同一の既定値。
    static let `default` = AnalyzerConfig()

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.sampling = try c.decodeIfPresent(Sampling.self, forKey: .sampling) ?? d.sampling
        self.geometry = try c.decodeIfPresent(Geometry.self, forKey: .geometry) ?? d.geometry
        self.burst = try c.decodeIfPresent(Burst.self, forKey: .burst) ?? d.burst
        self.ballCore = try c.decodeIfPresent(BallCore.self, forKey: .ballCore) ?? d.ballCore
        self.launch = try c.decodeIfPresent(Launch.self, forKey: .launch) ?? d.launch
        self.flight = try c.decodeIfPresent(Flight.self, forKey: .flight) ?? d.flight
        self.tracking = try c.decodeIfPresent(Tracking.self, forKey: .tracking) ?? d.tracking
        self.shotSamples = try c.decodeIfPresent(ShotSamples.self, forKey: .shotSamples) ?? d.shotSamples
        self.clubBand = try c.decodeIfPresent(ClubBandClassification.self, forKey: .clubBand) ?? d.clubBand
    }

    /// JSON データから部分上書きデコードする（未指定項目は `default` を維持）。
    static func decodeJSON(from data: Data) throws -> AnalyzerConfig {
        try JSONDecoder().decode(AnalyzerConfig.self, from: data)
    }

    /// CMTime の JSON 表現。`{"value": 1, "timescale": 30}` 形式と秒数（Double）の両方を受け付ける。
    private nonisolated struct RationalCMTime: Codable {
        let value: CMTimeValue
        let timescale: CMTimeScale

        init(_ time: CMTime) {
            self.value = time.value
            self.timescale = time.timescale
        }

        var cmTime: CMTime {
            CMTime(value: value, timescale: timescale)
        }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let seconds = try? single.decode(Double.self) {
                let converted = CMTime(seconds: seconds, preferredTimescale: 600)
                self.value = converted.value
                self.timescale = converted.timescale
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.value = try c.decode(CMTimeValue.self, forKey: .value)
            self.timescale = try c.decode(CMTimeScale.self, forKey: .timescale)
        }
    }

    // MARK: - フレーム間引き・参照フレーム

    nonisolated struct Sampling: Sendable, Equatable, Codable {
        /// 通常時の Vision 解析間隔 [s]（1/30）
        var analysisFrameInterval = CMTime(value: 1, timescale: 30)
        /// 熱状態 .serious 時の解析間隔 [s]（1/15）
        var seriousThermalInterval = CMTime(value: 1, timescale: 15)
        /// 熱状態 .critical 時の解析間隔 [s]（1/10）
        var criticalThermalInterval = CMTime(value: 1, timescale: 10)
        /// 飛球探索用の輝度フレーム解像度 [px]
        var flightLumaWidth: Int = 112
        var flightLumaHeight: Int = 192
        /// 飛球探索の参照フレームを保持する枚数
        var rollingReferenceFrameCount: Int = 3
        /// 参照フレームを更新する間隔 [フレーム]（N フレームに 1 回）
        var referenceRefreshInterval: Int = 3
        /// Core ML 診断ログを出す最小間隔 [s]
        var coreMLDiagnosticInterval = CMTime(value: 1, timescale: 10)
        /// ボールコア消失後、解析間隔を詰める連続消失フレームの上限 [フレーム]
        var coreVanishBurstMaxMissingFrames: Int = 12
        /// ボールコア消失後、飛球探索窓を開き続ける連続消失フレームの上限 [フレーム]
        var coreSearchWindowMaxMissingFrames: Int = 10

        static let `default` = Sampling()

        init() {}

        enum CodingKeys: String, CodingKey {
            case analysisFrameInterval, seriousThermalInterval, criticalThermalInterval
            case flightLumaWidth, flightLumaHeight, rollingReferenceFrameCount
            case referenceRefreshInterval, coreMLDiagnosticInterval
            case coreVanishBurstMaxMissingFrames, coreSearchWindowMaxMissingFrames
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.analysisFrameInterval = (try c.decodeIfPresent(RationalCMTime.self, forKey: .analysisFrameInterval))?.cmTime ?? d.analysisFrameInterval
            self.seriousThermalInterval = (try c.decodeIfPresent(RationalCMTime.self, forKey: .seriousThermalInterval))?.cmTime ?? d.seriousThermalInterval
            self.criticalThermalInterval = (try c.decodeIfPresent(RationalCMTime.self, forKey: .criticalThermalInterval))?.cmTime ?? d.criticalThermalInterval
            self.flightLumaWidth = try c.decodeIfPresent(Int.self, forKey: .flightLumaWidth) ?? d.flightLumaWidth
            self.flightLumaHeight = try c.decodeIfPresent(Int.self, forKey: .flightLumaHeight) ?? d.flightLumaHeight
            self.rollingReferenceFrameCount = try c.decodeIfPresent(Int.self, forKey: .rollingReferenceFrameCount) ?? d.rollingReferenceFrameCount
            self.referenceRefreshInterval = try c.decodeIfPresent(Int.self, forKey: .referenceRefreshInterval) ?? d.referenceRefreshInterval
            self.coreMLDiagnosticInterval = (try c.decodeIfPresent(RationalCMTime.self, forKey: .coreMLDiagnosticInterval))?.cmTime ?? d.coreMLDiagnosticInterval
            self.coreVanishBurstMaxMissingFrames = try c.decodeIfPresent(Int.self, forKey: .coreVanishBurstMaxMissingFrames) ?? d.coreVanishBurstMaxMissingFrames
            self.coreSearchWindowMaxMissingFrames = try c.decodeIfPresent(Int.self, forKey: .coreSearchWindowMaxMissingFrames) ?? d.coreSearchWindowMaxMissingFrames
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(RationalCMTime(analysisFrameInterval), forKey: .analysisFrameInterval)
            try c.encode(RationalCMTime(seriousThermalInterval), forKey: .seriousThermalInterval)
            try c.encode(RationalCMTime(criticalThermalInterval), forKey: .criticalThermalInterval)
            try c.encode(flightLumaWidth, forKey: .flightLumaWidth)
            try c.encode(flightLumaHeight, forKey: .flightLumaHeight)
            try c.encode(rollingReferenceFrameCount, forKey: .rollingReferenceFrameCount)
            try c.encode(referenceRefreshInterval, forKey: .referenceRefreshInterval)
            try c.encode(RationalCMTime(coreMLDiagnosticInterval), forKey: .coreMLDiagnosticInterval)
            try c.encode(coreVanishBurstMaxMissingFrames, forKey: .coreVanishBurstMaxMissingFrames)
            try c.encode(coreSearchWindowMaxMissingFrames, forKey: .coreSearchWindowMaxMissingFrames)
        }
    }

    // MARK: - 初期ボックス・探索範囲

    nonisolated struct Geometry: Sendable, Equatable, Codable {
        /// 初期ボール追跡ボックスの幅（正規化）。縦動画 / 横動画
        var portraitBoxWidth: Double = 0.06
        var landscapeBoxWidth: Double = 0.05
        /// 横動画のボックス高さ（正規化）
        var landscapeBoxHeight: Double = 0.05
        /// ボール追跡ボックスがこの倍率を超えたら異常（初期ボックス比）
        var maxBallBoxScale: Double = 2.5
        /// ボール追跡ボックス高さの上限の下限値（正規化）
        var maxBallBoxHeightFloor: Double = 0.125
        /// ボールコア監視領域の一辺（正規化）
        var coreSpan: Double = 0.042
        /// ボールコア監視領域の縦動画補正で使うアスペクト比の下限
        var coreSpanMinAspect: Double = 0.25
        /// 飛球探索領域: 初期ボックス中心から左右に取る半幅 / 上端オフセット / 幅 / 高さ（Vision 座標・正規化）
        var flightSearchHalfWidth: Double = 0.12
        var flightSearchTopOffset: Double = 0.04
        var flightSearchWidth: Double = 0.24
        var flightSearchHeight: Double = 0.56

        static let `default` = Geometry()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.portraitBoxWidth = try c.decodeIfPresent(Double.self, forKey: .portraitBoxWidth) ?? d.portraitBoxWidth
            self.landscapeBoxWidth = try c.decodeIfPresent(Double.self, forKey: .landscapeBoxWidth) ?? d.landscapeBoxWidth
            self.landscapeBoxHeight = try c.decodeIfPresent(Double.self, forKey: .landscapeBoxHeight) ?? d.landscapeBoxHeight
            self.maxBallBoxScale = try c.decodeIfPresent(Double.self, forKey: .maxBallBoxScale) ?? d.maxBallBoxScale
            self.maxBallBoxHeightFloor = try c.decodeIfPresent(Double.self, forKey: .maxBallBoxHeightFloor) ?? d.maxBallBoxHeightFloor
            self.coreSpan = try c.decodeIfPresent(Double.self, forKey: .coreSpan) ?? d.coreSpan
            self.coreSpanMinAspect = try c.decodeIfPresent(Double.self, forKey: .coreSpanMinAspect) ?? d.coreSpanMinAspect
            self.flightSearchHalfWidth = try c.decodeIfPresent(Double.self, forKey: .flightSearchHalfWidth) ?? d.flightSearchHalfWidth
            self.flightSearchTopOffset = try c.decodeIfPresent(Double.self, forKey: .flightSearchTopOffset) ?? d.flightSearchTopOffset
            self.flightSearchWidth = try c.decodeIfPresent(Double.self, forKey: .flightSearchWidth) ?? d.flightSearchWidth
            self.flightSearchHeight = try c.decodeIfPresent(Double.self, forKey: .flightSearchHeight) ?? d.flightSearchHeight
        }
    }

    // MARK: - インパクトバースト判定（ImpactBurstGate）

    nonisolated struct Burst: Sendable, Equatable, Codable {
        /// 原点色差がこの値未満なら「安定」とみなす（色差）
        var originStableColorDiff: Float = 0.007
        /// 原点が安定と判定されるのに必要な連続フレーム数
        var originStableFramesRequired: Int = 2
        /// トラッカー色差がこの値未満なら「安定」とみなす（色差）
        var trackerStableColorDiff: Float = 0.025
        /// トラッカーが安定と判定されるのに必要な連続フレーム数
        var trackerStableFramesRequired: Int = 4
        /// 原点色差がこの値以上でバースト発火（色差）
        var originTriggerColorDiff: Float = 0.010
        /// トラッカー色差がこの値以上でバースト発火（色差）
        var trackerTriggerColorDiff: Float = 0.08
        /// バーストの継続時間 [s]（3/10）
        var impactBurstDuration = CMTime(value: 3, timescale: 10)

        static let `default` = Burst()

        init() {}

        enum CodingKeys: String, CodingKey {
            case originStableColorDiff, originStableFramesRequired
            case trackerStableColorDiff, trackerStableFramesRequired
            case originTriggerColorDiff, trackerTriggerColorDiff
            case impactBurstDuration
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.originStableColorDiff = try c.decodeIfPresent(Float.self, forKey: .originStableColorDiff) ?? d.originStableColorDiff
            self.originStableFramesRequired = try c.decodeIfPresent(Int.self, forKey: .originStableFramesRequired) ?? d.originStableFramesRequired
            self.trackerStableColorDiff = try c.decodeIfPresent(Float.self, forKey: .trackerStableColorDiff) ?? d.trackerStableColorDiff
            self.trackerStableFramesRequired = try c.decodeIfPresent(Int.self, forKey: .trackerStableFramesRequired) ?? d.trackerStableFramesRequired
            self.originTriggerColorDiff = try c.decodeIfPresent(Float.self, forKey: .originTriggerColorDiff) ?? d.originTriggerColorDiff
            self.trackerTriggerColorDiff = try c.decodeIfPresent(Float.self, forKey: .trackerTriggerColorDiff) ?? d.trackerTriggerColorDiff
            self.impactBurstDuration = (try c.decodeIfPresent(RationalCMTime.self, forKey: .impactBurstDuration))?.cmTime ?? d.impactBurstDuration
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(originStableColorDiff, forKey: .originStableColorDiff)
            try c.encode(originStableFramesRequired, forKey: .originStableFramesRequired)
            try c.encode(trackerStableColorDiff, forKey: .trackerStableColorDiff)
            try c.encode(trackerStableFramesRequired, forKey: .trackerStableFramesRequired)
            try c.encode(originTriggerColorDiff, forKey: .originTriggerColorDiff)
            try c.encode(trackerTriggerColorDiff, forKey: .trackerTriggerColorDiff)
            try c.encode(RationalCMTime(impactBurstDuration), forKey: .impactBurstDuration)
        }
    }

    // MARK: - ボールコア消失判定（BallCoreMonitor）

    nonisolated struct BallCore: Sendable, Equatable, Codable {
        /// 初期ボール対背景コントラストの初期値（0〜1）
        var initialBallContrast: Float = 0.20
        /// コア差分ベースラインの初期値（0〜1）
        var initialBaselineCoreDiff: Float = 0.008
        /// 初期コアの探索で使うコントラストの初期値（0〜1）
        var fallbackInitialContrast: Float = 0.15
        /// 検出した初期コントラストの下限（0〜1）
        var minDetectedContrast: Float = 0.08
        /// 初期コア中心の探索マージン [セル]（グリッド端からこの値だけ内側を探索）
        var centerSearchMargin: Int = 12
        /// 初期コア中心の探索で、グリッド中心から許容する最大距離 [セル]
        var centerSearchMaxDistance: Float = 11.0
        /// 初期コア探索で使う周辺リングのチェビシェフ距離 [セル]（内側 / 外側）
        var ringInnerCheb: Int = 6
        var ringOuterCheb: Int = 8
        /// 初期コア探索のスコア係数（明るさ差の重み / 中心距離ペナルティ）
        var scoreBrightWeight: Float = 0.65
        var scoreDistancePenalty: Float = 1.4
        /// 初期コントラスト算出時の明るさ差の重み
        var contrastBrightWeight: Float = 0.5
        /// コア消失しきい値のクランプ範囲（色差）
        var coreGoneMin: Float = 0.042
        var coreGoneMax: Float = 0.095
        /// コア消失しきい値 = 初期コントラスト × この係数
        var coreGoneContrastRatio: Float = 0.22
        /// コア消失しきい値 = ベースライン差分 × この係数
        var coreGoneBaselineMultiplier: Float = 3.2
        /// 初期化前に返すフォールバックのコア消失しきい値（色差）
        var fallbackCoreGoneThreshold: Float = 0.06
        /// コアテンプレートの位置ずれ許容 [セル]（カメラ微振動対策、±この値）
        var templateShiftRange: Int = 4
        /// 外周リング判定の最小チェビシェフ距離 [セル]
        var ringMinCheb: Int = 14
        /// 外周リング差分の下位トリム率（0〜1）
        var ringTrimRatio: Float = 0.60
        /// コアが健在とみなす比率（コア消失しきい値に対する比）
        var coreIntactRatio: Float = 0.78
        /// ベースライン差分の EMA 係数（保持 / 更新）
        var baselineKeep: Float = 0.85
        var baselineUpdate: Float = 0.15
        /// ベースライン差分のクランプ範囲（色差）
        var baselineMin: Float = 0.005
        var baselineMax: Float = 0.025
        /// 背景リング参照を更新できる最大リング差分（色差）
        var cleanRingMaxDiff: Float = 0.022
        /// 背景リング参照の更新間隔 [フレーム]（安定フレーム数がこの倍数のとき）
        var cleanRingRefreshInterval: Int = 8
        /// コア消失を判定し始める最小の安定フレーム数
        var minStablePresentFrames: Int = 5
        /// 背景静止とみなす最大リング差分（色差）
        var backgroundStationaryRingDiff: Float = 0.048
        /// 背景静止とみなすコア差分 / リング差分の最小比
        var backgroundStationaryCoreRatio: Float = 1.75
        /// 背景静止中に確保する一時的なリング通過の許容フレーム数
        var transientAllowanceFrames: Int = 1
        /// 連続消失がこのフレーム数以下の間は、一時的なリング通過を許容 [フレーム]
        var transientMissingFramesAllowed: Int = 2
        /// 消失確定に必要な、背景静止での連続消失フレーム数
        var confirmedDisappearanceFrames: Int = 6
        /// コアグリッド生成に必要な領域の最小一辺（正規化）
        var minGridRectSpan: Double = 0.005

        static let `default` = BallCore()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.initialBallContrast = try c.decodeIfPresent(Float.self, forKey: .initialBallContrast) ?? d.initialBallContrast
            self.initialBaselineCoreDiff = try c.decodeIfPresent(Float.self, forKey: .initialBaselineCoreDiff) ?? d.initialBaselineCoreDiff
            self.fallbackInitialContrast = try c.decodeIfPresent(Float.self, forKey: .fallbackInitialContrast) ?? d.fallbackInitialContrast
            self.minDetectedContrast = try c.decodeIfPresent(Float.self, forKey: .minDetectedContrast) ?? d.minDetectedContrast
            self.centerSearchMargin = try c.decodeIfPresent(Int.self, forKey: .centerSearchMargin) ?? d.centerSearchMargin
            self.centerSearchMaxDistance = try c.decodeIfPresent(Float.self, forKey: .centerSearchMaxDistance) ?? d.centerSearchMaxDistance
            self.ringInnerCheb = try c.decodeIfPresent(Int.self, forKey: .ringInnerCheb) ?? d.ringInnerCheb
            self.ringOuterCheb = try c.decodeIfPresent(Int.self, forKey: .ringOuterCheb) ?? d.ringOuterCheb
            self.scoreBrightWeight = try c.decodeIfPresent(Float.self, forKey: .scoreBrightWeight) ?? d.scoreBrightWeight
            self.scoreDistancePenalty = try c.decodeIfPresent(Float.self, forKey: .scoreDistancePenalty) ?? d.scoreDistancePenalty
            self.contrastBrightWeight = try c.decodeIfPresent(Float.self, forKey: .contrastBrightWeight) ?? d.contrastBrightWeight
            self.coreGoneMin = try c.decodeIfPresent(Float.self, forKey: .coreGoneMin) ?? d.coreGoneMin
            self.coreGoneMax = try c.decodeIfPresent(Float.self, forKey: .coreGoneMax) ?? d.coreGoneMax
            self.coreGoneContrastRatio = try c.decodeIfPresent(Float.self, forKey: .coreGoneContrastRatio) ?? d.coreGoneContrastRatio
            self.coreGoneBaselineMultiplier = try c.decodeIfPresent(Float.self, forKey: .coreGoneBaselineMultiplier) ?? d.coreGoneBaselineMultiplier
            self.fallbackCoreGoneThreshold = try c.decodeIfPresent(Float.self, forKey: .fallbackCoreGoneThreshold) ?? d.fallbackCoreGoneThreshold
            self.templateShiftRange = try c.decodeIfPresent(Int.self, forKey: .templateShiftRange) ?? d.templateShiftRange
            self.ringMinCheb = try c.decodeIfPresent(Int.self, forKey: .ringMinCheb) ?? d.ringMinCheb
            self.ringTrimRatio = try c.decodeIfPresent(Float.self, forKey: .ringTrimRatio) ?? d.ringTrimRatio
            self.coreIntactRatio = try c.decodeIfPresent(Float.self, forKey: .coreIntactRatio) ?? d.coreIntactRatio
            self.baselineKeep = try c.decodeIfPresent(Float.self, forKey: .baselineKeep) ?? d.baselineKeep
            self.baselineUpdate = try c.decodeIfPresent(Float.self, forKey: .baselineUpdate) ?? d.baselineUpdate
            self.baselineMin = try c.decodeIfPresent(Float.self, forKey: .baselineMin) ?? d.baselineMin
            self.baselineMax = try c.decodeIfPresent(Float.self, forKey: .baselineMax) ?? d.baselineMax
            self.cleanRingMaxDiff = try c.decodeIfPresent(Float.self, forKey: .cleanRingMaxDiff) ?? d.cleanRingMaxDiff
            self.cleanRingRefreshInterval = try c.decodeIfPresent(Int.self, forKey: .cleanRingRefreshInterval) ?? d.cleanRingRefreshInterval
            self.minStablePresentFrames = try c.decodeIfPresent(Int.self, forKey: .minStablePresentFrames) ?? d.minStablePresentFrames
            self.backgroundStationaryRingDiff = try c.decodeIfPresent(Float.self, forKey: .backgroundStationaryRingDiff) ?? d.backgroundStationaryRingDiff
            self.backgroundStationaryCoreRatio = try c.decodeIfPresent(Float.self, forKey: .backgroundStationaryCoreRatio) ?? d.backgroundStationaryCoreRatio
            self.transientAllowanceFrames = try c.decodeIfPresent(Int.self, forKey: .transientAllowanceFrames) ?? d.transientAllowanceFrames
            self.transientMissingFramesAllowed = try c.decodeIfPresent(Int.self, forKey: .transientMissingFramesAllowed) ?? d.transientMissingFramesAllowed
            self.confirmedDisappearanceFrames = try c.decodeIfPresent(Int.self, forKey: .confirmedDisappearanceFrames) ?? d.confirmedDisappearanceFrames
            self.minGridRectSpan = try c.decodeIfPresent(Double.self, forKey: .minGridRectSpan) ?? d.minGridRectSpan
        }
    }

    // MARK: - 打ち出し検出（装填中 / armed フェーズ）

    nonisolated struct Launch: Sendable, Equatable, Codable {
        /// 原点色差の変化が連続したと判定するのに必要なフレーム数
        var requiredOriginChangedFrames: Int = 3
        /// 上方向移動が連続したと判定するのに必要なフレーム数
        var requiredUpwardMoveFrames: Int = 3
        /// ボール消失（原点色差変化）が続くべき最短時間 [s]
        var requiredOriginChangeDuration: Double = 0.06
        /// 打ち出し候補が有効な最大経過時間 [s]
        var maximumLaunchCandidateAge: Double = 0.25
        /// トラッカーが開始点から離れて固着しているとみなす最短時間 [s]
        var requiredFrozenAwayDuration: Double = 0.10

        /// 原点色差の変化とみなすしきい値（色差）
        var originChangedColorDiff: Float = 0.010
        /// 強い原点色差変化とみなすしきい値（色差）
        var strongOriginChangeColorDiff: Float = 0.015
        /// ボールコア消失中にバースト判定へ与える原点色差の下限（色差）
        var coreMissingOriginDiff: Float = 0.025
        /// Vision 結果を採用する最小信頼度
        var minTrackerConfidence: Float = 0.15

        /// 打ち出し候補とみなす開始点からの上方向変位（正規化）
        var minUpwardDisplacement: Double = 0.024
        /// 縦方向優位判定: |dx| < dy × この比率
        var verticalDominanceRatio: Double = 2.5
        /// 縦方向優位判定の水平許容の下限（正規化）
        var minHorizontalAllowance: Double = 0.03
        /// 開始点付近に静止しているとみなす距離（正規化）
        var stationaryAtStartDistance: Double = 0.008
        /// 開始点から離れて固着とみなす最小距離（正規化）
        var frozenAwayMinDistance: Double = 0.025
        /// 固着とみなす 1 フレームあたり最大移動量（正規化）
        var frozenMovementEpsilon: Double = 0.001
        /// 上方向移動とみなす 1 フレームあたり最小上昇量（正規化）
        var upwardMoveFromLast: Double = 0.003
        /// 現在上昇中とみなす 1 フレームあたり最小上昇量（正規化。ログ用）
        var movingUpFromLast: Double = 0.005
        /// 上昇済みサンプルとして数える開始点からの上昇量（正規化。ログ用）
        var recentUpwardMarkDy: Double = 0.01
        /// 直近の原点色差履歴の最大保持数
        var recentOriginDiffsLimit: Int = 5
        /// 直近サンプルの最大保持数
        var recentSamplesLimit: Int = 15

        /// 異常移動: 開始点より下へこの量を超えて動いた（正規化）
        var anomalyDownwardDy: Double = 0.015
        /// 異常移動: 開始点からの水平移動がこの量を超えた（正規化）
        var anomalyHorizontalDx: Double = 0.15
        /// 異常移動: 1 フレームで下へこの量を超えて動いた（正規化）
        var anomalyJumpDy: Double = 0.02
        /// トラッカー色差がこの値を超えたら色変化（色差）
        var anomalyTrackerColorDiff: Float = 0.08

        /// 静止サンプルとみなす半径（正規化）
        var stationaryRadius: Double = 0.005
        /// 疑わしい静止とみなす連続静止サンプル数
        var suspiciousStationaryFrames: Int = 5
        /// 疑わしい静止とみなす開始点からの最小距離（正規化）
        var suspiciousMinDistance: Double = 0.005
        /// 異常候補の確定に必要な最後の上昇量（正規化）
        var anomalyMinUpwardDisplacement: Double = 0.010
        /// 救済経路の確定に必要な最後の上昇量（正規化）
        var rescueMinUpwardDisplacement: Double = 0.008
        /// 最後の位置の水平ずれの許容（正規化）
        var horizontalReasonableMax: Double = 0.06
        /// 使用可能な上昇サンプルの最小上昇量（正規化）
        var usableUpwardMinDy: Double = 0.008
        /// 使用可能な上昇サンプルの水平許容: dx < dy × この比率
        var usableUpwardHorizontalRatio: Double = 3.0
        /// 使用可能な上昇サンプルの水平許容の下限（正規化）
        var usableUpwardHorizontalMin: Double = 0.03
        /// 初期ショットサンプルの水平補正率（開始点 x からの係数）
        var filterRate: Double = 0.3

        static let `default` = Launch()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.requiredOriginChangedFrames = try c.decodeIfPresent(Int.self, forKey: .requiredOriginChangedFrames) ?? d.requiredOriginChangedFrames
            self.requiredUpwardMoveFrames = try c.decodeIfPresent(Int.self, forKey: .requiredUpwardMoveFrames) ?? d.requiredUpwardMoveFrames
            self.requiredOriginChangeDuration = try c.decodeIfPresent(Double.self, forKey: .requiredOriginChangeDuration) ?? d.requiredOriginChangeDuration
            self.maximumLaunchCandidateAge = try c.decodeIfPresent(Double.self, forKey: .maximumLaunchCandidateAge) ?? d.maximumLaunchCandidateAge
            self.requiredFrozenAwayDuration = try c.decodeIfPresent(Double.self, forKey: .requiredFrozenAwayDuration) ?? d.requiredFrozenAwayDuration
            self.originChangedColorDiff = try c.decodeIfPresent(Float.self, forKey: .originChangedColorDiff) ?? d.originChangedColorDiff
            self.strongOriginChangeColorDiff = try c.decodeIfPresent(Float.self, forKey: .strongOriginChangeColorDiff) ?? d.strongOriginChangeColorDiff
            self.coreMissingOriginDiff = try c.decodeIfPresent(Float.self, forKey: .coreMissingOriginDiff) ?? d.coreMissingOriginDiff
            self.minTrackerConfidence = try c.decodeIfPresent(Float.self, forKey: .minTrackerConfidence) ?? d.minTrackerConfidence
            self.minUpwardDisplacement = try c.decodeIfPresent(Double.self, forKey: .minUpwardDisplacement) ?? d.minUpwardDisplacement
            self.verticalDominanceRatio = try c.decodeIfPresent(Double.self, forKey: .verticalDominanceRatio) ?? d.verticalDominanceRatio
            self.minHorizontalAllowance = try c.decodeIfPresent(Double.self, forKey: .minHorizontalAllowance) ?? d.minHorizontalAllowance
            self.stationaryAtStartDistance = try c.decodeIfPresent(Double.self, forKey: .stationaryAtStartDistance) ?? d.stationaryAtStartDistance
            self.frozenAwayMinDistance = try c.decodeIfPresent(Double.self, forKey: .frozenAwayMinDistance) ?? d.frozenAwayMinDistance
            self.frozenMovementEpsilon = try c.decodeIfPresent(Double.self, forKey: .frozenMovementEpsilon) ?? d.frozenMovementEpsilon
            self.upwardMoveFromLast = try c.decodeIfPresent(Double.self, forKey: .upwardMoveFromLast) ?? d.upwardMoveFromLast
            self.movingUpFromLast = try c.decodeIfPresent(Double.self, forKey: .movingUpFromLast) ?? d.movingUpFromLast
            self.recentUpwardMarkDy = try c.decodeIfPresent(Double.self, forKey: .recentUpwardMarkDy) ?? d.recentUpwardMarkDy
            self.recentOriginDiffsLimit = try c.decodeIfPresent(Int.self, forKey: .recentOriginDiffsLimit) ?? d.recentOriginDiffsLimit
            self.recentSamplesLimit = try c.decodeIfPresent(Int.self, forKey: .recentSamplesLimit) ?? d.recentSamplesLimit
            self.anomalyDownwardDy = try c.decodeIfPresent(Double.self, forKey: .anomalyDownwardDy) ?? d.anomalyDownwardDy
            self.anomalyHorizontalDx = try c.decodeIfPresent(Double.self, forKey: .anomalyHorizontalDx) ?? d.anomalyHorizontalDx
            self.anomalyJumpDy = try c.decodeIfPresent(Double.self, forKey: .anomalyJumpDy) ?? d.anomalyJumpDy
            self.anomalyTrackerColorDiff = try c.decodeIfPresent(Float.self, forKey: .anomalyTrackerColorDiff) ?? d.anomalyTrackerColorDiff
            self.stationaryRadius = try c.decodeIfPresent(Double.self, forKey: .stationaryRadius) ?? d.stationaryRadius
            self.suspiciousStationaryFrames = try c.decodeIfPresent(Int.self, forKey: .suspiciousStationaryFrames) ?? d.suspiciousStationaryFrames
            self.suspiciousMinDistance = try c.decodeIfPresent(Double.self, forKey: .suspiciousMinDistance) ?? d.suspiciousMinDistance
            self.anomalyMinUpwardDisplacement = try c.decodeIfPresent(Double.self, forKey: .anomalyMinUpwardDisplacement) ?? d.anomalyMinUpwardDisplacement
            self.rescueMinUpwardDisplacement = try c.decodeIfPresent(Double.self, forKey: .rescueMinUpwardDisplacement) ?? d.rescueMinUpwardDisplacement
            self.horizontalReasonableMax = try c.decodeIfPresent(Double.self, forKey: .horizontalReasonableMax) ?? d.horizontalReasonableMax
            self.usableUpwardMinDy = try c.decodeIfPresent(Double.self, forKey: .usableUpwardMinDy) ?? d.usableUpwardMinDy
            self.usableUpwardHorizontalRatio = try c.decodeIfPresent(Double.self, forKey: .usableUpwardHorizontalRatio) ?? d.usableUpwardHorizontalRatio
            self.usableUpwardHorizontalMin = try c.decodeIfPresent(Double.self, forKey: .usableUpwardHorizontalMin) ?? d.usableUpwardHorizontalMin
            self.filterRate = try c.decodeIfPresent(Double.self, forKey: .filterRate) ?? d.filterRate
        }
    }

    // MARK: - 飛球候補（Core ML / 差分ブロブ）

    nonisolated struct Flight: Sendable, Equatable, Codable {
        /// Core ML でゴルフボールと認める最小信頼度
        var coreMLMinConfidence: Float = 0.25
        /// Core ML 候補を受け入れる探索ボックスの外側マージン（正規化）
        var searchBoxInset: Double = 0.02
        /// Core ML 推論時に 640x640 相当の regionOfInterest クロップを適用するか
        var useCrop640ROI: Bool = true

        /// 打ち出しコリドー（ボール消失中の飛球候補）: 最小 / 最大の上昇量、水平許容の比率と下限（正規化）
        var corridorMinDy: Double = 0.055
        var corridorMaxDy: Double = 0.46
        var corridorDxFactor: Double = 0.28
        var corridorDxMin: Double = 0.035
        /// 消失後サンプルの採用条件: 前サンプルからの最小上昇量 / 最大水平移動（正規化）
        var postVanishMinProgress: Double = 0.012
        var postVanishMaxDx: Double = 0.06

        /// 飛球候補の連続確認: 最小 / 最大の上昇量、水平許容の下限と比率（正規化）、最大経過時間 [s]
        var pendingMinProgress: Double = 0.008
        var pendingMaxProgress: Double = 0.30
        var pendingDxMin: Double = 0.04
        var pendingDxFactor: Double = 0.52
        var pendingMaxElapsed: Double = 0.15
        /// 確定した飛球ペアの水平補正率
        var confirmedFilterRate: Double = 0.35

        /// インパクト時刻を補正するための、最終健在時刻と飛球初出の許容ギャップ [s]（下限 / 上限）
        var impactGapMin: Double = 0.003
        var impactGapMax: Double = 0.14
        /// ボール消失経路: 消失確認時のインパクト時刻を巻き戻すフレーム数
        var disappearBackoffFrames: Int32 = 6
        /// 消失確認後の上昇サンプル: 最小 / 最大の上昇量、水平許容の比率と下限（正規化）
        var risingMinDy: Double = 0.05
        var risingMaxDy: Double = 0.46
        var risingDxFactor: Double = 0.32
        var risingDxMin: Double = 0.035
        /// 採用する上昇サンプルの最大数
        var usableRisingPrefix: Int = 3
        /// 合成点: 開始点から上へずらす量（正規化）/ 合成点 y の下限
        var syntheticRiseDy: Double = 0.055
        var syntheticMinY: Double = 0.05

        /// Vision が開始点より明確に上へ動いたとみなす量（Vision 座標・正規化）
        var visionMovedClearlyUpDy: Double = 0.04
        /// 消失の裏付け: Vision 信頼度の下限 / ベースライン比率
        var corroborationMinConfidence: Float = 0.68
        var corroborationConfidenceRatio: Float = 0.86
        /// 消失の裏付け: ティー付近で固着とみなす距離 / 移動量（正規化）
        var frozenNearTeeDistance: Double = 0.045
        var frozenNearTeeMovement: Double = 0.0025

        /// ブロブ検出: 連結成分の最小 / 最大ピクセル数（順光側 / 逆光の黒シルエット側）
        var blobMinPixels: Int = 3
        var blobMaxPixelsBright: Int = 140
        var blobMaxPixelsSilhouette: Int = 56
        /// ブロブ検出: 輝度が上がる側の差分しきい値（参照輝度 < darkReferenceLimit のとき / それ以外）
        var blobDarkReferenceLimit: Int = 95
        var blobPositiveThresholdDark: Int = 16
        var blobPositiveThresholdBright: Int = 22
        /// ブロブ検出: 逆光（明るい空）の黒シルエット判定: 参照輝度の下限 / 輝度低下のしきい値
        var blobSilhouetteReferenceMin: Int = 175
        var blobSilhouetteDropThreshold: Int = 22
        /// ブロブ検出: 連結成分の最大幅・高さ（明色側: 最小値と領域に対する分母 / 黒シルエット側: 固定値）
        var blobBrightMaxColsMin: Int = 6
        var blobBrightMaxColsDivisor: Int = 4
        var blobBrightMaxRowsMin: Int = 10
        var blobBrightMaxRowsDivisor: Int = 3
        var blobSilhouetteMaxCols: Int = 8
        var blobSilhouetteMaxRows: Int = 14
        /// ブロブ検出: 候補矩形のパディング比率
        var blobPaddingRatio: Double = 0.02
        /// ブロブ検出: 打ち出しコリドー（最小 / 最大の上昇量、水平許容の比率と下限）
        var blobCorridorMinDy: Double = 0.055
        var blobCorridorMaxDy: Double = 0.46
        var blobCorridorDxFactor: Double = 0.28
        var blobCorridorDxMin: Double = 0.032
        /// ブロブ検出: スコア = 輝度差ピーク × 重み + min(画素数, 上限)
        var blobScorePeakWeight: Float = 1.5
        var blobScoreCountCap: Int = 32

        static let `default` = Flight()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.coreMLMinConfidence = try c.decodeIfPresent(Float.self, forKey: .coreMLMinConfidence) ?? d.coreMLMinConfidence
            self.searchBoxInset = try c.decodeIfPresent(Double.self, forKey: .searchBoxInset) ?? d.searchBoxInset
            self.useCrop640ROI = try c.decodeIfPresent(Bool.self, forKey: .useCrop640ROI) ?? d.useCrop640ROI
            self.corridorMinDy = try c.decodeIfPresent(Double.self, forKey: .corridorMinDy) ?? d.corridorMinDy
            self.corridorMaxDy = try c.decodeIfPresent(Double.self, forKey: .corridorMaxDy) ?? d.corridorMaxDy
            self.corridorDxFactor = try c.decodeIfPresent(Double.self, forKey: .corridorDxFactor) ?? d.corridorDxFactor
            self.corridorDxMin = try c.decodeIfPresent(Double.self, forKey: .corridorDxMin) ?? d.corridorDxMin
            self.postVanishMinProgress = try c.decodeIfPresent(Double.self, forKey: .postVanishMinProgress) ?? d.postVanishMinProgress
            self.postVanishMaxDx = try c.decodeIfPresent(Double.self, forKey: .postVanishMaxDx) ?? d.postVanishMaxDx
            self.pendingMinProgress = try c.decodeIfPresent(Double.self, forKey: .pendingMinProgress) ?? d.pendingMinProgress
            self.pendingMaxProgress = try c.decodeIfPresent(Double.self, forKey: .pendingMaxProgress) ?? d.pendingMaxProgress
            self.pendingDxMin = try c.decodeIfPresent(Double.self, forKey: .pendingDxMin) ?? d.pendingDxMin
            self.pendingDxFactor = try c.decodeIfPresent(Double.self, forKey: .pendingDxFactor) ?? d.pendingDxFactor
            self.pendingMaxElapsed = try c.decodeIfPresent(Double.self, forKey: .pendingMaxElapsed) ?? d.pendingMaxElapsed
            self.confirmedFilterRate = try c.decodeIfPresent(Double.self, forKey: .confirmedFilterRate) ?? d.confirmedFilterRate
            self.impactGapMin = try c.decodeIfPresent(Double.self, forKey: .impactGapMin) ?? d.impactGapMin
            self.impactGapMax = try c.decodeIfPresent(Double.self, forKey: .impactGapMax) ?? d.impactGapMax
            self.disappearBackoffFrames = try c.decodeIfPresent(Int32.self, forKey: .disappearBackoffFrames) ?? d.disappearBackoffFrames
            self.risingMinDy = try c.decodeIfPresent(Double.self, forKey: .risingMinDy) ?? d.risingMinDy
            self.risingMaxDy = try c.decodeIfPresent(Double.self, forKey: .risingMaxDy) ?? d.risingMaxDy
            self.risingDxFactor = try c.decodeIfPresent(Double.self, forKey: .risingDxFactor) ?? d.risingDxFactor
            self.risingDxMin = try c.decodeIfPresent(Double.self, forKey: .risingDxMin) ?? d.risingDxMin
            self.usableRisingPrefix = try c.decodeIfPresent(Int.self, forKey: .usableRisingPrefix) ?? d.usableRisingPrefix
            self.syntheticRiseDy = try c.decodeIfPresent(Double.self, forKey: .syntheticRiseDy) ?? d.syntheticRiseDy
            self.syntheticMinY = try c.decodeIfPresent(Double.self, forKey: .syntheticMinY) ?? d.syntheticMinY
            self.visionMovedClearlyUpDy = try c.decodeIfPresent(Double.self, forKey: .visionMovedClearlyUpDy) ?? d.visionMovedClearlyUpDy
            self.corroborationMinConfidence = try c.decodeIfPresent(Float.self, forKey: .corroborationMinConfidence) ?? d.corroborationMinConfidence
            self.corroborationConfidenceRatio = try c.decodeIfPresent(Float.self, forKey: .corroborationConfidenceRatio) ?? d.corroborationConfidenceRatio
            self.frozenNearTeeDistance = try c.decodeIfPresent(Double.self, forKey: .frozenNearTeeDistance) ?? d.frozenNearTeeDistance
            self.frozenNearTeeMovement = try c.decodeIfPresent(Double.self, forKey: .frozenNearTeeMovement) ?? d.frozenNearTeeMovement
            self.blobMinPixels = try c.decodeIfPresent(Int.self, forKey: .blobMinPixels) ?? d.blobMinPixels
            self.blobMaxPixelsBright = try c.decodeIfPresent(Int.self, forKey: .blobMaxPixelsBright) ?? d.blobMaxPixelsBright
            self.blobMaxPixelsSilhouette = try c.decodeIfPresent(Int.self, forKey: .blobMaxPixelsSilhouette) ?? d.blobMaxPixelsSilhouette
            self.blobDarkReferenceLimit = try c.decodeIfPresent(Int.self, forKey: .blobDarkReferenceLimit) ?? d.blobDarkReferenceLimit
            self.blobPositiveThresholdDark = try c.decodeIfPresent(Int.self, forKey: .blobPositiveThresholdDark) ?? d.blobPositiveThresholdDark
            self.blobPositiveThresholdBright = try c.decodeIfPresent(Int.self, forKey: .blobPositiveThresholdBright) ?? d.blobPositiveThresholdBright
            self.blobSilhouetteReferenceMin = try c.decodeIfPresent(Int.self, forKey: .blobSilhouetteReferenceMin) ?? d.blobSilhouetteReferenceMin
            self.blobSilhouetteDropThreshold = try c.decodeIfPresent(Int.self, forKey: .blobSilhouetteDropThreshold) ?? d.blobSilhouetteDropThreshold
            self.blobBrightMaxColsMin = try c.decodeIfPresent(Int.self, forKey: .blobBrightMaxColsMin) ?? d.blobBrightMaxColsMin
            self.blobBrightMaxColsDivisor = try c.decodeIfPresent(Int.self, forKey: .blobBrightMaxColsDivisor) ?? d.blobBrightMaxColsDivisor
            self.blobBrightMaxRowsMin = try c.decodeIfPresent(Int.self, forKey: .blobBrightMaxRowsMin) ?? d.blobBrightMaxRowsMin
            self.blobBrightMaxRowsDivisor = try c.decodeIfPresent(Int.self, forKey: .blobBrightMaxRowsDivisor) ?? d.blobBrightMaxRowsDivisor
            self.blobSilhouetteMaxCols = try c.decodeIfPresent(Int.self, forKey: .blobSilhouetteMaxCols) ?? d.blobSilhouetteMaxCols
            self.blobSilhouetteMaxRows = try c.decodeIfPresent(Int.self, forKey: .blobSilhouetteMaxRows) ?? d.blobSilhouetteMaxRows
            self.blobPaddingRatio = try c.decodeIfPresent(Double.self, forKey: .blobPaddingRatio) ?? d.blobPaddingRatio
            self.blobCorridorMinDy = try c.decodeIfPresent(Double.self, forKey: .blobCorridorMinDy) ?? d.blobCorridorMinDy
            self.blobCorridorMaxDy = try c.decodeIfPresent(Double.self, forKey: .blobCorridorMaxDy) ?? d.blobCorridorMaxDy
            self.blobCorridorDxFactor = try c.decodeIfPresent(Double.self, forKey: .blobCorridorDxFactor) ?? d.blobCorridorDxFactor
            self.blobCorridorDxMin = try c.decodeIfPresent(Double.self, forKey: .blobCorridorDxMin) ?? d.blobCorridorDxMin
            self.blobScorePeakWeight = try c.decodeIfPresent(Float.self, forKey: .blobScorePeakWeight) ?? d.blobScorePeakWeight
            self.blobScoreCountCap = try c.decodeIfPresent(Int.self, forKey: .blobScoreCountCap) ?? d.blobScoreCountCap
        }
    }

    // MARK: - 打球後の実測追跡

    nonisolated struct Tracking: Sendable, Equatable, Codable {
        /// 無効点が連続したら追跡を終了するフレーム数
        var maxInvalidTrackingFrames: Int = 3
        /// 打球後に追跡する最大フレーム数
        var maxPostImpactTrackingFrames: Int = 6
        /// 打球後に必要な有効点の数
        var requiredPostImpactValidPoints: Int = 3
        /// 有効点とみなす最小信頼度
        var minConfidence: Float = 0.20
        /// 有効点とみなす最大トラッカー色差（色差）
        var maxTrackerColorDiff: Float = 0.16
        /// 打球直後の方向チェックを行うフレーム数 / 許容する下方向移動量（正規化）
        var earlyFrameCount: Int = 3
        var earlyMaxDeltaY: Double = 0.002
        /// 有効点とみなす 1 フレーム移動量の範囲（正規化）
        var minMove: Double = 0.0015
        var maxMove: Double = 0.10
        /// 水平移動の許容: 水平移動 < horizontalFree、または 水平移動 < max(垂直移動 × 比率, 下限)（正規化）
        var horizontalFree: Double = 0.05
        var horizontalVerticalRatio: Double = 6.0
        var horizontalMin: Double = 0.015
        /// 打球後の軌跡の水平補正率
        var filterRate: Double = 0.3
        /// Vision 信頼度ベースラインの初期値 / 更新に使う最小信頼度 / EMA 係数（保持, 新規）
        var initialBaselineConfidence: Float = 0.78
        var baselineUpdateMinConfidence: Float = 0.45
        var baselineEMAKeep: Float = 0.88
        var baselineEMANew: Float = 0.12
        /// 追跡ボックスの拡張量 / 拡張後の上限（正規化）
        var observationExpandMargin: Double = 0.04
        var observationExpandMax: Double = 0.14
        /// バースト中のボックス拡張（水平 / 垂直、正規化）
        var burstInsetDx: Double = 0.05
        var burstInsetDy: Double = 0.08

        static let `default` = Tracking()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.maxInvalidTrackingFrames = try c.decodeIfPresent(Int.self, forKey: .maxInvalidTrackingFrames) ?? d.maxInvalidTrackingFrames
            self.maxPostImpactTrackingFrames = try c.decodeIfPresent(Int.self, forKey: .maxPostImpactTrackingFrames) ?? d.maxPostImpactTrackingFrames
            self.requiredPostImpactValidPoints = try c.decodeIfPresent(Int.self, forKey: .requiredPostImpactValidPoints) ?? d.requiredPostImpactValidPoints
            self.minConfidence = try c.decodeIfPresent(Float.self, forKey: .minConfidence) ?? d.minConfidence
            self.maxTrackerColorDiff = try c.decodeIfPresent(Float.self, forKey: .maxTrackerColorDiff) ?? d.maxTrackerColorDiff
            self.earlyFrameCount = try c.decodeIfPresent(Int.self, forKey: .earlyFrameCount) ?? d.earlyFrameCount
            self.earlyMaxDeltaY = try c.decodeIfPresent(Double.self, forKey: .earlyMaxDeltaY) ?? d.earlyMaxDeltaY
            self.minMove = try c.decodeIfPresent(Double.self, forKey: .minMove) ?? d.minMove
            self.maxMove = try c.decodeIfPresent(Double.self, forKey: .maxMove) ?? d.maxMove
            self.horizontalFree = try c.decodeIfPresent(Double.self, forKey: .horizontalFree) ?? d.horizontalFree
            self.horizontalVerticalRatio = try c.decodeIfPresent(Double.self, forKey: .horizontalVerticalRatio) ?? d.horizontalVerticalRatio
            self.horizontalMin = try c.decodeIfPresent(Double.self, forKey: .horizontalMin) ?? d.horizontalMin
            self.filterRate = try c.decodeIfPresent(Double.self, forKey: .filterRate) ?? d.filterRate
            self.initialBaselineConfidence = try c.decodeIfPresent(Float.self, forKey: .initialBaselineConfidence) ?? d.initialBaselineConfidence
            self.baselineUpdateMinConfidence = try c.decodeIfPresent(Float.self, forKey: .baselineUpdateMinConfidence) ?? d.baselineUpdateMinConfidence
            self.baselineEMAKeep = try c.decodeIfPresent(Float.self, forKey: .baselineEMAKeep) ?? d.baselineEMAKeep
            self.baselineEMANew = try c.decodeIfPresent(Float.self, forKey: .baselineEMANew) ?? d.baselineEMANew
            self.observationExpandMargin = try c.decodeIfPresent(Double.self, forKey: .observationExpandMargin) ?? d.observationExpandMargin
            self.observationExpandMax = try c.decodeIfPresent(Double.self, forKey: .observationExpandMax) ?? d.observationExpandMax
            self.burstInsetDx = try c.decodeIfPresent(Double.self, forKey: .burstInsetDx) ?? d.burstInsetDx
            self.burstInsetDy = try c.decodeIfPresent(Double.self, forKey: .burstInsetDy) ?? d.burstInsetDy
        }
    }

    // MARK: - 初期ショットサンプル構築

    nonisolated struct ShotSamples: Sendable, Equatable, Codable {
        /// 飛球サンプルとして採用する最小上昇量（正規化）
        var minDy: Double = 0.002
        /// 水平許容: |dx| < dy × この比率
        var dxRatio: Double = 5.0
        /// 開始サンプル時刻の許容ギャップ [s]（下限 / 通常上限 / 原点健在時刻の上限）
        var startGapMin: Double = 0.001
        var startGapMax: Double = 0.12
        var originIntactGapMax: Double = 0.20

        static let `default` = ShotSamples()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.minDy = try c.decodeIfPresent(Double.self, forKey: .minDy) ?? d.minDy
            self.dxRatio = try c.decodeIfPresent(Double.self, forKey: .dxRatio) ?? d.dxRatio
            self.startGapMin = try c.decodeIfPresent(Double.self, forKey: .startGapMin) ?? d.startGapMin
            self.startGapMax = try c.decodeIfPresent(Double.self, forKey: .startGapMax) ?? d.startGapMax
            self.originIntactGapMax = try c.decodeIfPresent(Double.self, forKey: .originIntactGapMax) ?? d.originIntactGapMax
        }
    }

    // MARK: - クラブ「自動（Auto）」選択時のクラブ帯（ClubBand）判定

    nonisolated struct ClubBandClassification: Sendable, Equatable, Codable {
        /// クラブ帯判定に必要な打球後の最小有効観測フレーム数（原点除く）。
        /// 根拠: 打球後1フレームのみでは単眼2Dの仰角変化率から初速と打ち出し角を分離できないため、最低2フレーム（計3点）を要求する。
        var minObservationFrames: Int = 2
        /// 観測フレーム数による信頼度係数が飽和（1.0）に達する打球後フレーム数。
        /// 根拠: 60fps撮影で約67ms（4フレーム）の実測追尾が得られれば初期上昇曲率の観測として十分とみなす。
        var fullConfidenceObservationFrames: Int = 4

        /// 第1段階（全クラブ広範囲での暫定推定）におけるロフト-初速多様体正則化の重み係数。
        /// 根拠: 打ち出し角方向は一様事前分布（偏りゼロ）としつつ、単眼2D奥行-初速トレードオフの不定性のみを既存7番手補間曲線への微弱正則化(0.04)で解消する。
        var provisionalPriorWeight: Double = 0.04
        /// 第1段階（広範囲探索 22.0〜74.0 m/s, 8.5°〜35.0°）の粗探索グリッド分割数。
        /// 根拠: 単一番手時（14×12、幅約28 m/s・9°）と同等の刻み分解能（約2.0 m/s・1.1°）を全クラブ包絡幅でも維持する。
        var provisionalCoarseStepsV: Int = 26
        var provisionalCoarseStepsTheta: Int = 24

        /// `driver`（Driver, 3W）と `mid`（5W〜7I）の初速境界 [m/s]。
        /// 根拠: ClubCalibration の隣接番手 `3W.baseSpeed (56.2)` と `5W.baseSpeed (53.0)` の算術中間値 `(56.2 + 53.0) / 2 = 54.6`。
        var driverMidSpeedBoundaryMS: Double = 54.6
        /// `mid`（5W〜7I）と `short`（9I, PW, SW）の初速境界 [m/s]。
        /// 根拠: ClubCalibration の隣接番手 `7I.baseSpeed (45.2)` と `9I.baseSpeed (41.2)` の算術中間値 `(45.2 + 41.2) / 2 = 43.2`。
        var midShortSpeedBoundaryMS: Double = 43.2

        /// `driver`（Driver, 3W）と `mid`（5W〜7I）の打ち出し角境界 [deg]。
        /// 根拠: ClubCalibration の隣接番手 `3W.baseLaunchDeg (13.8)` と `5W.baseLaunchDeg (15.0)` の算術中間値 `(13.8 + 15.0) / 2 = 14.4`。
        var driverMidLaunchBoundaryDeg: Double = 14.4
        /// `mid`（5W〜7I）と `short`（9I, PW, SW）の打ち出し角境界 [deg]。
        /// 根拠: ClubCalibration の隣接番手 `7I.baseLaunchDeg (18.8)` と `9I.baseLaunchDeg (22.4)` の算術中間値 `(18.8 + 22.4) / 2 = 20.6`。
        var midShortLaunchBoundaryDeg: Double = 20.6

        /// 境界マージン正規化用の初速スケール [m/s]。
        /// 根拠: 境界隣接ギャップ `3W-5W (3.2 m/s)` と `7I-9I (4.0 m/s)` の平均幅 `(3.2 + 4.0) / 2 = 3.6`。
        var speedMarginScaleMS: Double = 3.6
        /// 境界マージン正規化用の打ち出し角スケール [deg]。
        /// 根拠: 境界隣接ギャップ `3W-5W (1.2°)` と `7I-9I (3.6°)` の平均幅 `(1.2 + 3.6) / 2 = 2.4`。
        var launchMarginScaleDeg: Double = 2.4

        /// 境界判定における正規化初速マージンと正規化打ち出し角マージンの合成重み。
        /// 根拠: 単眼2D逆投影では打ち出し角の識別性と初速感度が相補的であるため等重み（0.50 : 0.50）とする。
        var speedWeight: Double = 0.50
        var launchWeight: Double = 0.50

        /// 前回確定帯を維持する方向へ境界をシフトさせるヒステリシス幅（初速 [m/s] / 打ち出し角 [deg]）。
        /// 根拠: 最小隣接番手間ギャップ（3W-5W: 3.2 m/s, 1.2°）の約1/4〜1/3とし、実番手変更時は追従しつつ境界直上のチャタリングを抑制する。
        var speedHysteresisMS: Double = 0.8
        var launchHysteresisDeg: Double = 0.35

        /// 実効境界からの正規化マージン絶対値がこの閾値未満なら「境界付近で曖昧」とみなして広範囲事前分布へフォールバックする。
        /// 根拠: 隣接番手基準値での最小マージン（3W/5W で ±0.347、ヒステリシス逆側でも ±0.163）より内側のデッドバンド（0.12）。
        var ambiguousMarginThreshold: Double = 0.12
        /// 正規化初速マージンと正規化打ち出し角マージンの乖離 `|m_v - m_θ|` の許容上限。
        /// 根拠: 正常な全7番手では乖離が約1.2以下となる一方、誤追跡等で「高初速かつ高打ち出し角」のように2番手以上矛盾する場合は広範囲へフォールバックする。
        var maxSpeedLaunchDisagreement: Double = 2.5
        /// 帯確定に必要な最小信頼度（0〜1）。これ未満の場合は広範囲事前分布へフォールバックする。
        /// 根拠: デッドバンド直外の最小有効マージン（約0.15〜0.18）に対応する信頼度下限。
        var minConfidenceForBandLock: Double = 0.15

        static let `default` = ClubBandClassification()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.minObservationFrames = try c.decodeIfPresent(Int.self, forKey: .minObservationFrames) ?? d.minObservationFrames
            self.fullConfidenceObservationFrames = try c.decodeIfPresent(Int.self, forKey: .fullConfidenceObservationFrames) ?? d.fullConfidenceObservationFrames
            self.provisionalPriorWeight = try c.decodeIfPresent(Double.self, forKey: .provisionalPriorWeight) ?? d.provisionalPriorWeight
            self.provisionalCoarseStepsV = try c.decodeIfPresent(Int.self, forKey: .provisionalCoarseStepsV) ?? d.provisionalCoarseStepsV
            self.provisionalCoarseStepsTheta = try c.decodeIfPresent(Int.self, forKey: .provisionalCoarseStepsTheta) ?? d.provisionalCoarseStepsTheta
            self.driverMidSpeedBoundaryMS = try c.decodeIfPresent(Double.self, forKey: .driverMidSpeedBoundaryMS) ?? d.driverMidSpeedBoundaryMS
            self.midShortSpeedBoundaryMS = try c.decodeIfPresent(Double.self, forKey: .midShortSpeedBoundaryMS) ?? d.midShortSpeedBoundaryMS
            self.driverMidLaunchBoundaryDeg = try c.decodeIfPresent(Double.self, forKey: .driverMidLaunchBoundaryDeg) ?? d.driverMidLaunchBoundaryDeg
            self.midShortLaunchBoundaryDeg = try c.decodeIfPresent(Double.self, forKey: .midShortLaunchBoundaryDeg) ?? d.midShortLaunchBoundaryDeg
            self.speedMarginScaleMS = try c.decodeIfPresent(Double.self, forKey: .speedMarginScaleMS) ?? d.speedMarginScaleMS
            self.launchMarginScaleDeg = try c.decodeIfPresent(Double.self, forKey: .launchMarginScaleDeg) ?? d.launchMarginScaleDeg
            self.speedWeight = try c.decodeIfPresent(Double.self, forKey: .speedWeight) ?? d.speedWeight
            self.launchWeight = try c.decodeIfPresent(Double.self, forKey: .launchWeight) ?? d.launchWeight
            self.speedHysteresisMS = try c.decodeIfPresent(Double.self, forKey: .speedHysteresisMS) ?? d.speedHysteresisMS
            self.launchHysteresisDeg = try c.decodeIfPresent(Double.self, forKey: .launchHysteresisDeg) ?? d.launchHysteresisDeg
            self.ambiguousMarginThreshold = try c.decodeIfPresent(Double.self, forKey: .ambiguousMarginThreshold) ?? d.ambiguousMarginThreshold
            self.maxSpeedLaunchDisagreement = try c.decodeIfPresent(Double.self, forKey: .maxSpeedLaunchDisagreement) ?? d.maxSpeedLaunchDisagreement
            self.minConfidenceForBandLock = try c.decodeIfPresent(Double.self, forKey: .minConfidenceForBandLock) ?? d.minConfidenceForBandLock
        }
    }
}

//
//  MeasurementViewModel.swift
//  ShotTracerMVP
//
//  以前のUI（MeasurementScreen.swift）互換 of 最小構成版
//

import Foundation
import AVFoundation
import Vision
import CoreML
import CoreGraphics
import ImageIO
import Combine
import SwiftUI
import UIKit
import Photos

class MeasurementViewModel: ObservableObject {
    nonisolated static let autoClubOption: String = ClubCalibration.autoOption
    static let supportedClubs: [String] = ["Driver", "3W", "5W", "7I", "9I", "PW", "SW"]
    static var clubMenuOptions: [String] { [autoClubOption] + supportedClubs }

    nonisolated struct TracerRevealSchedule: Equatable {
        let startReferenceTime: TimeInterval
        let totalDuration: Double
        let climbDuration: Double
        let startRatio: CGFloat
        let apexRatio: CGFloat

        func isCompleted(at referenceTime: TimeInterval) -> Bool {
            referenceTime - startReferenceTime >= totalDuration
        }

        func progress(at referenceTime: TimeInterval) -> CGFloat {
            let elapsed = referenceTime - startReferenceTime
            if elapsed <= 0 {
                return startRatio
            }
            if elapsed >= totalDuration {
                return 1.0
            }
            if elapsed <= climbDuration {
                // インパクト直後の鋭いレーザー急上昇（一気に最高到達点へ駆け上がる）
                let u = min(1.0, max(0.0, elapsed / max(climbDuration, 0.01)))
                let eased = 1.0 - pow(1.0 - u, 2.8)
                let p = startRatio + (apexRatio - startRatio) * CGFloat(eased)
                return min(1.0, max(startRatio, p))
            } else {
                // 頂点ヘアピンから重力に従ってゆっくりフェアウェイへ落下する滞空フェーズ
                let descentDuration = max(0.3, totalDuration - climbDuration)
                let u = min(1.0, max(0.0, (elapsed - climbDuration) / descentDuration))
                let eased = 0.38 * u + 0.62 * u * u
                let p = apexRatio + (1.0 - apexRatio) * CGFloat(eased)
                return min(1.0, max(startRatio, p))
            }
        }
    }

    nonisolated struct PermissionPrompt: Identifiable, Equatable {
        let id = UUID()
        let kind: CameraManager.MediaPermissionKind
        let message: String
    }

    /// 後方ダウンザライン（DTL）3Dピンホール逆投影で使用するカメラ幾何校正定数（単位・根拠を1か所に集約）。
    nonisolated struct CameraCalibrationConfig: Equatable, Sendable {
        /// カメラ光学中心からティー/マット上のボール初期位置までの標準水平後方距離 D0 [m]（単位: メートル）。
        /// 根拠: 一般的なゴルフ練習場打席の奥行き（約2.5〜3.0 m）および手持ち・三脚での後方DTL撮影時に
        /// スイング軌道と干渉せず全身＋ボールを画角内に収める標準設置距離の中央値として 2.65 m を採用。
        let standbackMeters: Double

        /// カメラ光軸の下向き俯角 α に対する見かけの地平線オフセット正接値 tan(α) [-]（単位: 無次元、tan(6.56°) ≈ 0.115）。
        /// 根拠: カメラ高さ約 1.35 m（胸〜三脚高）から前方 2.65 m 下方の地上ボールを見下ろし、画面下部（正規化Y ≈ 0.72）に
        /// ボールをフレーミングした際の光軸俯角（約 6.56°）を補正する透視逆投影項 Δη = (y + tan(α)·z) / (D0 + z)。
        let horizonTangent: Double

        nonisolated static let standard = CameraCalibrationConfig(
            standbackMeters: 2.65,
            horizonTangent: 0.115
        )
    }

    /// ヒントバナーの表示種別を表す列挙型（文字列部分一致を排除し、状態ごとに型安全に管理）。
    nonisolated enum HintKind: Equatable, Sendable {
        case empty
        // アイドル時の操作ガイド（弾道表示後のクリーン画面では非表示）
        case idleLiveAimCamera
        case idleLiveDefault
        case idleVideoTapToAnalyze
        case idleVideoTapBall
        // 解析・計測進行中
        case videoImporting
        case videoAnalyzing
        case videoShotDetectedAnalyzing
        case liveManualArmed
        case liveManualReadyToHit
        case liveAutoPositionAdjusted
        case liveAutoPositionAdjustedAndRecording
        case liveAutoPlaceBallInFrame
        case liveAutoLockedAndRecording
        case liveRecordingPreparing
        case liveWaitingForNextBall
        case liveSearchingNextBall
        case liveShotSimulating
        // 保存・書き出し進行中
        case videoSavingTracer
        case liveSavingManual
        case liveSavingCompleted
        case liveSavingCompletedEllipsis
        case liveSavingPredictedTail
        case customSavingProgress(String)
        // 保存完了
        case savedToCameraRoll
        case recoveredVideoResaved
        // 警告・エラー・割り込み（ユーザー対処が必要）
        case permissionRequired(String)
        case sessionInterrupted(String)
        case videoNotDetectedRetry
        case videoLoadError
        case videoCompositionFailed
        case saveProcessError
        case recoveredFileMissing
        case liveBallLost
        case alertOrError(String)
        // その他の任意文言
        case other(String)

        var displayText: String {
            switch self {
            case .empty:
                return ""
            case .idleLiveAimCamera:
                return "カメラをボールに向けてください"
            case .idleLiveDefault:
                return "ボールをタップ、またはAuto Modeを開始"
            case .idleVideoTapToAnalyze:
                return "動画内のボールをタップして解析開始"
            case .idleVideoTapBall:
                return "動画内のボールをタップしてください"
            case .videoImporting:
                return "動画を読み込み中..."
            case .videoAnalyzing:
                return "動画を解析中... しばらくお待ちください"
            case .videoShotDetectedAnalyzing:
                return "ショット検知！弾道を解析中..."
            case .liveManualArmed:
                return "準備完了（手動ロック）"
            case .liveManualReadyToHit:
                return "準備完了（手動ロック）：いつでも打てます"
            case .liveAutoPositionAdjusted:
                return "位置を補正しました（連続モード継続）"
            case .liveAutoPositionAdjustedAndRecording:
                return "位置を補正＆録画開始！いつでも打てます"
            case .liveAutoPlaceBallInFrame:
                return "点線の枠内にボールを置いてください"
            case .liveAutoLockedAndRecording:
                return "ロック＆録画開始！いつでも打てます"
            case .liveRecordingPreparing:
                return "録画を準備中...少々お待ちください"
            case .liveWaitingForNextBall:
                return "前のショットを保存中です。次のボールをお待ちください"
            case .liveSearchingNextBall:
                return "次のボールを探しています"
            case .liveShotSimulating:
                return "ショット検知！弾道をシミュレーション中..."
            case .videoSavingTracer:
                return "解析完了！トレーサー動画を保存中..."
            case .liveSavingManual:
                return "計測完了（手動）：弾道を合成保存中..."
            case .liveSavingCompleted:
                return "計測完了！動画を合成保存中..."
            case .liveSavingCompletedEllipsis:
                return "計測完了！動画を合成保存します..."
            case .liveSavingPredictedTail:
                return "計測完了（途切れ）：先を予測保存します"
            case .customSavingProgress(let text):
                return text
            case .savedToCameraRoll:
                return "動画をカメラロールに保存しました！"
            case .recoveredVideoResaved:
                return "退避した動画をカメラロールに再保存しました！"
            case .permissionRequired(let text),
                 .sessionInterrupted(let text),
                 .alertOrError(let text),
                 .other(let text):
                return text
            case .videoNotDetectedRetry:
                return "検出できませんでした。もう一度タップしてください。"
            case .videoLoadError:
                return "動画の読み込みエラーが発生しました"
            case .videoCompositionFailed:
                return "動画の合成に失敗しました"
            case .saveProcessError:
                return "保存処理エラー"
            case .recoveredFileMissing:
                return "対象の動画ファイルが見つかりません"
            case .liveBallLost:
                return "ボールを見失いました"
            }
        }

        var isIdleGuidance: Bool {
            switch self {
            case .idleLiveAimCamera,
                 .idleLiveDefault,
                 .idleVideoTapToAnalyze,
                 .idleVideoTapBall:
                return true
            default:
                return false
            }
        }

        var isSavingProgress: Bool {
            switch self {
            case .videoSavingTracer,
                 .liveSavingManual,
                 .liveSavingCompleted,
                 .liveSavingCompletedEllipsis,
                 .liveSavingPredictedTail,
                 .customSavingProgress:
                return true
            default:
                return false
            }
        }

        var isActionableAlertOrError: Bool {
            switch self {
            case .permissionRequired,
                 .sessionInterrupted,
                 .videoNotDetectedRetry,
                 .videoLoadError,
                 .videoCompositionFailed,
                 .saveProcessError,
                 .recoveredFileMissing,
                 .liveBallLost,
                 .alertOrError:
                return true
            default:
                return false
            }
        }

        /// 外部（既存テスト等）から `hintText` に直接文字列が代入された場合の互換分類。
        static func classifyExternalText(_ rawText: String) -> HintKind {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .empty }

            switch trimmed {
            case HintKind.idleLiveAimCamera.displayText:
                return .idleLiveAimCamera
            case HintKind.idleLiveDefault.displayText:
                return .idleLiveDefault
            case HintKind.idleVideoTapToAnalyze.displayText:
                return .idleVideoTapToAnalyze
            case HintKind.idleVideoTapBall.displayText:
                return .idleVideoTapBall
            case HintKind.videoImporting.displayText:
                return .videoImporting
            case HintKind.videoAnalyzing.displayText:
                return .videoAnalyzing
            case HintKind.videoShotDetectedAnalyzing.displayText:
                return .videoShotDetectedAnalyzing
            case HintKind.liveManualArmed.displayText:
                return .liveManualArmed
            case HintKind.liveManualReadyToHit.displayText:
                return .liveManualReadyToHit
            case HintKind.liveAutoPositionAdjusted.displayText:
                return .liveAutoPositionAdjusted
            case HintKind.liveAutoPositionAdjustedAndRecording.displayText:
                return .liveAutoPositionAdjustedAndRecording
            case HintKind.liveAutoPlaceBallInFrame.displayText:
                return .liveAutoPlaceBallInFrame
            case HintKind.liveAutoLockedAndRecording.displayText:
                return .liveAutoLockedAndRecording
            case HintKind.liveRecordingPreparing.displayText:
                return .liveRecordingPreparing
            case HintKind.liveWaitingForNextBall.displayText:
                return .liveWaitingForNextBall
            case HintKind.liveSearchingNextBall.displayText:
                return .liveSearchingNextBall
            case HintKind.liveShotSimulating.displayText:
                return .liveShotSimulating
            case HintKind.videoSavingTracer.displayText:
                return .videoSavingTracer
            case HintKind.liveSavingManual.displayText:
                return .liveSavingManual
            case HintKind.liveSavingCompleted.displayText:
                return .liveSavingCompleted
            case HintKind.liveSavingCompletedEllipsis.displayText:
                return .liveSavingCompletedEllipsis
            case HintKind.liveSavingPredictedTail.displayText:
                return .liveSavingPredictedTail
            case HintKind.savedToCameraRoll.displayText:
                return .savedToCameraRoll
            case HintKind.recoveredVideoResaved.displayText:
                return .recoveredVideoResaved
            case HintKind.videoNotDetectedRetry.displayText:
                return .videoNotDetectedRetry
            case HintKind.videoLoadError.displayText:
                return .videoLoadError
            case HintKind.videoCompositionFailed.displayText:
                return .videoCompositionFailed
            case HintKind.saveProcessError.displayText:
                return .saveProcessError
            case HintKind.recoveredFileMissing.displayText:
                return .recoveredFileMissing
            case HintKind.liveBallLost.displayText:
                return .liveBallLost
            default:
                if trimmed.contains("許可") {
                    return .permissionRequired(trimmed)
                }
                if trimmed.contains("割り込み") || trimmed.contains("一時停止") {
                    return .sessionInterrupted(trimmed)
                }
                if trimmed.contains("保存中") || trimmed.contains("保存します") {
                    return .customSavingProgress(trimmed)
                }
                let alertKeywords = [
                    "失敗", "エラー", "権限", "未保存", "保持",
                    "再保存", "見つかりません", "できません", "読み込めません",
                    "もう一度", "見失い"
                ]
                if alertKeywords.contains(where: { trimmed.contains($0) }) {
                    return .alertOrError(trimmed)
                }
                return .other(trimmed)
            }
        }
    }

    private static let captureQualityPresetKey = "camera.captureQualityPreset"
    private static let savedToCameraRollMessage = HintKind.savedToCameraRoll.displayText

    private var isSyncingHintFromKind = false
    private(set) var hintKind: HintKind = .idleLiveDefault

    @Published private(set) var renderedHintBanner: String? = "ボールをタップ、またはAuto Modeを開始"
    @Published var hintText: String = "ボールをタップ、またはAuto Modeを開始" {
        didSet {
            if !isSyncingHintFromKind {
                hintKind = HintKind.classifyExternalText(hintText)
            }
            postShotBannerDismissTask?.cancel()
            postShotBannerDismissTask = nil
            if isPostShotSaveBannerDismissed {
                isPostShotSaveBannerDismissed = false
            }
            syncRenderedHintBanner()
        }
    }

    func setHint(_ kind: HintKind) {
        isSyncingHintFromKind = true
        hintKind = kind
        hintText = kind.displayText
        isSyncingHintFromKind = false
    }

    @Published private(set) var isPostShotSaveBannerDismissed: Bool = false {
        didSet { syncRenderedHintBanner() }
    }
    @Published private(set) var isExportingVideo: Bool = false {
        didSet { syncRenderedHintBanner() }
    }
    @Published var phase: TrackingPhase = .idle {
        didSet { syncRenderedHintBanner() }
    }
    @Published var metrics = ShotMetrics()
    @Published var tracerPointsNormalized: [CGPoint] = [] {
        didSet { syncRenderedHintBanner() }
    }
    @Published var isTapEnabled: Bool = true
    @Published var aimPointNormalized: CGPoint? = nil
    @Published var selectedClub: String = ClubCalibration.autoOption {
        didSet {
            if selectedClub != oldValue, selectedClub != Self.autoClubOption {
                lastResolvedClubBand = nil
            }
        }
    }
    private(set) var lastResolvedClubBand: ClubBand? = nil
    private(set) var lastClubBandResolution: ClubBandResolution? = nil
    @Published var showMetricsOverlay: Bool = true
    @Published private(set) var tracerRevealSchedule: TracerRevealSchedule? = nil
    @Published private(set) var recoveredVideos: [CameraManager.RecoveredVideoItem] = []
    @Published private(set) var resavingVideoPaths: Set<String> = []
    @Published var activePermissionPrompt: PermissionPrompt? = nil
    @Published private(set) var isCameraPermissionDenied: Bool = false
    @Published private(set) var isMicrophonePermissionDenied: Bool = false
    @Published private(set) var isPhotoAddPermissionDenied: Bool = false
    @Published private(set) var captureQualityPreset: CameraManager.CaptureQualityPreset = .hd1080p60
    @Published private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var isSessionInterrupted: Bool = false

    var canBeginMeasurementGate: (() -> Bool)?
    var onShotCompleted: (() -> Void)?

    var thermalWarningMessage: String? {
        switch thermalState {
        case .serious:
            return "本体温度の上昇を検知したため、発熱抑制モード（省電力FPS）で動作中です"
        case .critical:
            return "本体が高温です。安全のためフレームレートと検出頻度を制限しています"
        default:
            return nil
        }
    }

    var tracerRevealProgress: CGFloat {
        guard let schedule = tracerRevealSchedule else { return 1.0 }
        return schedule.progress(at: Date().timeIntervalSinceReferenceDate)
    }

    var visibleHintText: String? {
        computeVisibleHintText()
    }

    private func syncRenderedHintBanner() {
        let nextBanner = computeVisibleHintText()
        if renderedHintBanner != nextBanner {
            renderedHintBanner = nextBanner
        }
    }

    private func computeVisibleHintText() -> String? {
        let hasDisplayedTracer = tracerPointsNormalized.count > 1

        if isVideoMode {
            switch phase {
            case .armed, .searching, .waitingForNextBall:
                return HintKind.videoAnalyzing.displayText
            case .shotTracking:
                return HintKind.videoShotDetectedAnalyzing.displayText
            case .idle:
                if hasDisplayedTracer {
                    if isExportingVideo || hintKind.isSavingProgress {
                        return HintKind.videoSavingTracer.displayText
                    }
                    if hintKind == .savedToCameraRoll {
                        return isPostShotSaveBannerDismissed ? nil : HintKind.savedToCameraRoll.displayText
                    }
                    if hintKind.isActionableAlertOrError {
                        return hintKind.displayText
                    }
                    return nil
                } else {
                    if hintKind.isActionableAlertOrError {
                        return hintKind.displayText
                    }
                    return videoThumbnail == nil
                        ? HintKind.videoImporting.displayText
                        : HintKind.idleVideoTapToAnalyze.displayText
                }
            }
        }

        if hintKind == .empty {
            return nil
        }

        if phase == .idle && hasDisplayedTracer {
            if hintKind.isIdleGuidance {
                return nil
            }
            if hintKind == .savedToCameraRoll {
                return isPostShotSaveBannerDismissed ? nil : HintKind.savedToCameraRoll.displayText
            }
            if hintKind.isSavingProgress || hintKind.isActionableAlertOrError {
                return hintKind.displayText
            }
            return nil
        }

        return hintKind.displayText
    }

    func schedulePostShotSaveBannerAutoDismiss(afterSeconds seconds: Double = 2.2) {
        postShotBannerDismissTask?.cancel()
        let nanos = UInt64(max(0.05, seconds) * 1_000_000_000)
        postShotBannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            if self.phase == .idle && self.hintKind == .savedToCameraRoll {
                self.isPostShotSaveBannerDismissed = true
            }
            self.postShotBannerDismissTask = nil
        }
    }

    func dismissPostShotSaveBannerImmediately() {
        postShotBannerDismissTask?.cancel()
        postShotBannerDismissTask = nil
        if hintKind == .savedToCameraRoll {
            isPostShotSaveBannerDismissed = true
        }
    }

    @Published var isRecording: Bool = false
    @Published var videoThumbnail: UIImage? = nil {
        didSet { syncRenderedHintBanner() }
    }
    @Published var debugBoundingBoxNormalized: CGRect? = nil
    @Published var currentZoomScale: CGFloat = 1.0

    private(set) var lockedBallCenter: CGPoint? = nil
    private(set) var armedRecordingURL: URL? = nil
    private(set) var isContinuousAutoMode = false
    private var isWaitingToSearchForNextBall = false
    private let autoSearchPoint = CGPoint(x: 0.5, y: 0.65)
    private var videoShotTime: Double = 0.0
    private var simulatedHangTime: Double = 5.5 // 物理シミュレーションによる実際の滞空時間を保持
    private var tracerRevealCompletionTask: Task<Void, Never>? = nil
    private var postShotBannerDismissTask: Task<Void, Never>? = nil
    private var thumbnailGenerationTask: Task<Void, Never>? = nil
    private let recoveryDirectoryURL: URL?
    private let photoLibrarySaver: (URL, @escaping (Bool, String?) -> Void) -> Void

    typealias ImpactBurstGate = VideoAnalyzer.ImpactBurstGate
    typealias BallCoreGrid = VideoAnalyzer.BallCoreGrid
    typealias BallCoreEvaluation = VideoAnalyzer.BallCoreEvaluation
    typealias BallCoreMonitor = VideoAnalyzer.BallCoreMonitor
    private typealias TimedTrackedPoint = VideoAnalyzer.TimedPoint

    private var liveTrackedSamples: [TimedTrackedPoint] = []
    private var activeVideoNominalFPS: Double = 60.0

    // ツアー中継風スカーレットレッド・レーザー弾道スタイル
    let tracerColor: Color = Color(red: 0.95, green: 0.11, blue: 0.08)
    let tracerOpacity: Double = 0.94
    let tracerWidth: CGFloat = 15.0
    let tracerGlowWidth: CGFloat = 18.0
    let tracerGlowOpacity: Double = 0.24
    let tracerGlowBlur: CGFloat = 4.5

    enum TrackingPhase: String {
        case idle = "IDLE"
        case searching = "SCANNING"
        case armed = "READY"
        case shotTracking = "TRACKING"
        case waitingForNextBall = "NEXT BALL"
    }

    nonisolated struct ShotMetrics: Equatable {
        var carryYards: Double = 0
        var launchDeg: Double = 0
        var directionDeg: Double = 0
        var ballSpeedMS: Double = 0
        var apexFeet: Double = 0
        var resolvedClubBand: ClubBand? = nil
        var clubBandConfidence: Double? = nil
    }

    nonisolated static func speedAndLaunchText(
        speedMS: Double,
        launchDeg: Double
    ) -> String {
        String(format: "SPEED %.1f m/s  /  LAUNCH %.1f°", speedMS, launchDeg)
    }

    nonisolated static func apexText(apexFeet: Double) -> String {
        String(format: "APEX %.0f ft", apexFeet)
    }

    nonisolated static func carryText(carryYards: Double) -> String {
        String(format: "CARRY %.0f yds", carryYards)
    }

    nonisolated struct BallisticSimulationInput {
        let measuredPoints: [CGPoint]
        let measuredDurationSeconds: Double
        let club: String
        var horizontalFOVDegrees: Double = 68.0
        var zoomScale: CGFloat = 1.0
        var isPortraitSpace: Bool = false
        var sampleTimesSeconds: [Double]? = nil
        var isSyntheticFallback: Bool = false
        var previousClubBand: ClubBand? = nil
        var clubBandConfig: AnalyzerConfig.ClubBandClassification = .default
    }

    nonisolated struct BallisticSimulationResult {
        let trajectoryPoints: [CGPoint]
        let metrics: ShotMetrics
        let hangTimeSeconds: Double
        var clubBandResolution: ClubBandResolution? = nil
    }

    let camera = CameraManager()
    @Published private(set) var isVideoMode: Bool = false {
        didSet { syncRenderedHintBanner() }
    }
    private var currentVideoURL: URL?
    private var activeExportVideoURLs: Set<URL> = []
    private var videoAnalysisTask: Task<Void, Never>?

    init(
        recoveryDirectoryURL: URL? = nil,
        photoLibrarySaver: ((URL, @escaping (Bool, String?) -> Void) -> Void)? = nil
    ) {
        self.recoveryDirectoryURL = recoveryDirectoryURL
        self.photoLibrarySaver = photoLibrarySaver ?? Self.defaultSaveVideoToPhotos
        if let rawPreset = UserDefaults.standard.string(forKey: Self.captureQualityPresetKey),
           let savedPreset = CameraManager.CaptureQualityPreset(rawValue: rawPreset) {
            self.captureQualityPreset = savedPreset
        } else {
            self.captureQualityPreset = .hd1080p60
        }
        camera.setCaptureQualityPreset(captureQualityPreset)
        setupCallbacks()
        refreshRecoveredVideos()
        refreshPermissionStatuses()
        syncRenderedHintBanner()
    }

    deinit {
        tracerRevealCompletionTask?.cancel()
        postShotBannerDismissTask?.cancel()
        thumbnailGenerationTask?.cancel()
        videoAnalysisTask?.cancel()
        removeCurrentImportedVideo()
    }

    func refreshPermissionStatuses() {
        let camStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let photoStatus = PHPhotoLibrary.authorizationStatus(for: .addOnly)

        isCameraPermissionDenied = (camStatus == .denied || camStatus == .restricted)
        isMicrophonePermissionDenied = (micStatus == .denied || micStatus == .restricted)
        isPhotoAddPermissionDenied = (photoStatus == .denied || photoStatus == .restricted)

        if let current = activePermissionPrompt {
            switch current.kind {
            case .camera where !isCameraPermissionDenied:
                activePermissionPrompt = nil
            case .microphone where !isMicrophonePermissionDenied:
                activePermissionPrompt = nil
            case .photoLibraryAdd where !isPhotoAddPermissionDenied:
                activePermissionPrompt = nil
            default:
                break
            }
        }
    }

    func dismissPermissionPrompt() {
        activePermissionPrompt = nil
    }

    func openSystemSettings() {
        guard let settingsURL = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(settingsURL)
    }

    @discardableResult
    func setCaptureQualityPreset(
        _ preset: CameraManager.CaptureQualityPreset,
        isProUnlocked: Bool
    ) -> Bool {
        if preset == .uhd4k60 && !isProUnlocked {
            captureQualityPreset = .hd1080p60
            UserDefaults.standard.set(CameraManager.CaptureQualityPreset.hd1080p60.rawValue, forKey: Self.captureQualityPresetKey)
            camera.setCaptureQualityPreset(.hd1080p60)
            return false
        }
        captureQualityPreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: Self.captureQualityPresetKey)
        camera.setCaptureQualityPreset(preset)
        return true
    }

    func syncCaptureQuality(isProUnlocked: Bool) {
        if !isProUnlocked && captureQualityPreset == .uhd4k60 {
            captureQualityPreset = .hd1080p60
            UserDefaults.standard.set(CameraManager.CaptureQualityPreset.hd1080p60.rawValue, forKey: Self.captureQualityPresetKey)
        }
        camera.setCaptureQualityPreset(captureQualityPreset)
    }

    func handleScenePhaseChange(_ newPhase: ScenePhase, isScreenVisible: Bool) {
        switch newPhase {
        case .active:
            refreshRecoveredVideos()
            refreshPermissionStatuses()
            guard isScreenVisible, !isVideoMode else { return }
            let camStatus = AVCaptureDevice.authorizationStatus(for: .video)
            if camStatus == .authorized {
                camera.resumeFromForegroundIfNeeded()
                if phase == .idle, case .permissionRequired = hintKind {
                    setHint(.idleLiveDefault)
                }
            }
        case .inactive:
            finishTracerRevealImmediately()
        case .background:
            finishTracerRevealImmediately()
            if isVideoMode {
                if phase == .shotTracking {
                    forceEndAndSave()
                } else if phase == .armed {
                    videoAnalysisTask?.cancel()
                    videoAnalysisTask = nil
                    phase = .idle
                    debugBoundingBoxNormalized = nil
                    setHint(.idleVideoTapToAnalyze)
                }
            } else {
                armedRecordingURL = nil
                isRecording = false
                debugBoundingBoxNormalized = nil
                if phase == .searching || phase == .armed || phase == .waitingForNextBall {
                    phase = .idle
                }
                camera.pauseForBackground()
            }
        @unknown default:
            break
        }
    }

    func refreshRecoveredVideos() {
        recoveredVideos = CameraManager.listRecoveredVideos(in: recoveryDirectoryURL)
    }

    func resaveRecoveredVideo(
        _ item: CameraManager.RecoveredVideoItem,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard !resavingVideoPaths.contains(item.id) else {
            completion?(false)
            return
        }
        guard FileManager.default.fileExists(atPath: item.url.path),
              CameraManager.fileSize(at: item.url) > 0 else {
            refreshRecoveredVideos()
            setHint(.recoveredFileMissing)
            completion?(false)
            return
        }

        resavingVideoPaths.insert(item.id)
        saveToPhotos(url: item.url) { [weak self] saved, failureMessage in
            let handleResult = {
                guard let self else {
                    completion?(saved)
                    return
                }
                self.resavingVideoPaths.remove(item.id)
                if saved {
                    try? FileManager.default.removeItem(at: item.url)
                    self.refreshRecoveredVideos()
                    self.setHint(.recoveredVideoResaved)
                    completion?(true)
                } else {
                    self.refreshRecoveredVideos()
                    let base = failureMessage ?? "再保存に失敗しました"
                    self.setHint(.alertOrError("\(base)（動画はアプリ内に保持されています）"))
                    completion?(false)
                }
            }
            if Thread.isMainThread {
                handleResult()
            } else {
                DispatchQueue.main.async(execute: handleResult)
            }
        }
    }

    func finishTracerRevealImmediately() {
        tracerRevealCompletionTask?.cancel()
        tracerRevealCompletionTask = nil
        if tracerRevealSchedule != nil {
            tracerRevealSchedule = nil
        }
    }

    func completeTracerRevealIfNeeded(at referenceTime: TimeInterval) {
        guard let schedule = tracerRevealSchedule,
              schedule.isCompleted(at: referenceTime) else {
            return
        }
        finishTracerRevealImmediately()
    }

    nonisolated static func simulate3DLaserTrajectory(
        _ input: BallisticSimulationInput
    ) -> BallisticSimulationResult {
        let isAutoClub = (input.club == Self.autoClubOption)

        guard let firstPt = input.measuredPoints.first else {
            let emptyResolution = isAutoClub
                ? ClubBandClassifier.insufficientObservationsResolution(observationFrameCount: 0)
                : nil
            return BallisticSimulationResult(
                trajectoryPoints: [],
                metrics: ShotMetrics(
                    resolvedClubBand: emptyResolution?.resolvedBand,
                    clubBandConfidence: emptyResolution?.confidence
                ),
                hangTimeSeconds: 0.0,
                clubBandResolution: emptyResolution
            )
        }

        guard input.measuredPoints.count >= 2,
              let lastPt = input.measuredPoints.last else {
            let fallback = [
                firstPt,
                CGPoint(x: firstPt.x, y: max(0.0, firstPt.y - 0.02))
            ]
            let emptyResolution = isAutoClub
                ? ClubBandClassifier.insufficientObservationsResolution(observationFrameCount: 0)
                : nil
            return BallisticSimulationResult(
                trajectoryPoints: fallback,
                metrics: ShotMetrics(
                    resolvedClubBand: emptyResolution?.resolvedBand,
                    clubBandConfidence: emptyResolution?.confidence
                ),
                hangTimeSeconds: 1.0,
                clubBandResolution: emptyResolution
            )
        }

        let dtMeasured = max(1.0 / 240.0, min(0.50, input.measuredDurationSeconds))

        // 1. カメラ実画角（FOV）＆ズーム倍率に基づく光学正接スケール算出（ズーム不変性を完全保証）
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

        // 2. 後方ダウンザライン3Dピンホール逆投影 ＋ ベイズ番手事前分布（MAP推定）による初速・打ち出し角・方向角の物理推定
        let sampleCount = input.measuredPoints.count
        var postImpactTimes: [Double] = []
        postImpactTimes.reserveCapacity(sampleCount - 1)
        if let rawTimes = input.sampleTimesSeconds,
           rawTimes.count == sampleCount,
           let t0 = rawTimes.first {
            var validMonotonic = true
            var prev = 0.0
            var parsed: [Double] = []
            parsed.reserveCapacity(sampleCount - 1)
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

        let spec: ClubCalibrationSpec
        let omegaSpin0: Double
        let clubBandResolution: ClubBandResolution?
        let ballSpeedMS: Double
        let launchDeg: Double
        let azimuthRad: Double

        if input.isSyntheticFallback {
            if isAutoClub {
                let resolution = ClubBandClassifier.insufficientObservationsResolution(observationFrameCount: 0)
                clubBandResolution = resolution
                spec = ClubCalibration.wideSpec
            } else {
                clubBandResolution = nil
                spec = ClubCalibration.spec(for: input.club)
            }
            omegaSpin0 = spec.spinRPM * 2.0 * .pi / 60.0
            ballSpeedMS = spec.baseSpeed
            launchDeg = spec.baseLaunchDeg
            azimuthRad = 0.0
        } else {
            let cameraCalibration = CameraCalibrationConfig.standard

            var obsTimes: [Double] = []
            var obsDXi: [Double] = []
            var obsDEta: [Double] = []
            obsTimes.reserveCapacity(sampleCount - 1)
            obsDXi.reserveCapacity(sampleCount - 1)
            obsDEta.reserveCapacity(sampleCount - 1)

            for idx in 1..<sampleCount {
                let pt = input.measuredPoints[idx]
                let tk = max(1.0 / 240.0, min(0.50, postImpactTimes[idx - 1]))
                let dXi = Double(pt.x - firstPt.x) * 2.0 * tanHalfX
                let dEta = max(0.002, Double(firstPt.y - pt.y) * 2.0 * tanHalfY)
                obsTimes.append(tk)
                obsDXi.append(dXi)
                obsDEta.append(dEta)
            }

            let obsWeight = obsTimes.count >= 2 ? 1.65 : 1.05
            let huberDelta = 2.2

            func solveMAPSpeedAndLaunch(
                using candidateSpec: ClubCalibrationSpec,
                useManifoldProvisionalPrior: Bool = false,
                priorWeightScale: Double? = nil,
                coarseStepsV: Int = 14,
                coarseStepsTheta: Int = 12
            ) -> (ballSpeedMS: Double, launchDeg: Double) {
                let fixedOmegaSpin0 = candidateSpec.spinRPM * 2.0 * .pi / 60.0
                let fixedSigmaV = max(3.5, (candidateSpec.maxSpeed - candidateSpec.minSpeed) * 0.28)
                let fixedSigmaTheta = max(1.8, (candidateSpec.maxLaunchDeg - candidateSpec.minLaunchDeg) * 0.30)

                func evaluateMAPCost(vCand: Double, thetaCandDeg: Double) -> Double {
                    let aeroSpec = useManifoldProvisionalPrior
                        ? ClubCalibration.interpolatedSpec(forLaunchDeg: thetaCandDeg)
                        : candidateSpec
                    let candidateOmegaSpin0 = useManifoldProvisionalPrior
                        ? (aeroSpec.spinRPM * 2.0 * .pi / 60.0)
                        : fixedOmegaSpin0

                    let thRad = thetaCandDeg * .pi / 180.0
                    let vy0 = vCand * sin(thRad)
                    let vz0 = vCand * cos(thRad)
                    let s0 = (radius * candidateOmegaSpin0) / max(vCand, 1.0)
                    let cl0 = min(0.355, (0.55 * s0) / (0.18 + s0))
                    let cd0 = aeroSpec.baseCd + 0.21 * s0 + 0.06 * s0 * s0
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
                    if useManifoldProvisionalPrior {
                        let manifoldSigmaV = max(3.5, (aeroSpec.maxSpeed - aeroSpec.minSpeed) * 0.28)
                        let dv = (vCand - aeroSpec.baseSpeed) / manifoldSigmaV
                        let priorLoss = 0.5 * (dv * dv)
                        return obsWeight * meanObsLoss + (priorWeightScale ?? 0.0) * priorLoss
                    }
                    let dv = (vCand - candidateSpec.baseSpeed) / fixedSigmaV
                    let dth = (thetaCandDeg - candidateSpec.baseLaunchDeg) / fixedSigmaTheta
                    let priorLoss = 0.5 * (dv * dv + dth * dth)
                    if let priorWeightScale {
                        return obsWeight * meanObsLoss + priorWeightScale * priorLoss
                    }
                    return obsWeight * meanObsLoss + priorLoss
                }

                let stepV = (candidateSpec.maxSpeed - candidateSpec.minSpeed) / Double(coarseStepsV)
                let stepTheta = (candidateSpec.maxLaunchDeg - candidateSpec.minLaunchDeg) / Double(coarseStepsTheta)

                var bestV = candidateSpec.baseSpeed
                var bestTheta = candidateSpec.baseLaunchDeg
                var bestCost = evaluateMAPCost(vCand: bestV, thetaCandDeg: bestTheta)

                for iv in 0...coarseStepsV {
                    let vCand = candidateSpec.minSpeed + Double(iv) * stepV
                    for it in 0...coarseStepsTheta {
                        let thCand = candidateSpec.minLaunchDeg + Double(it) * stepTheta
                        let c = evaluateMAPCost(vCand: vCand, thetaCandDeg: thCand)
                        if c < bestCost {
                            bestCost = c
                            bestV = vCand
                            bestTheta = thCand
                        }
                    }
                }

                let fineMinV = max(candidateSpec.minSpeed, bestV - stepV)
                let fineMaxV = min(candidateSpec.maxSpeed, bestV + stepV)
                let fineMinTheta = max(candidateSpec.minLaunchDeg, bestTheta - stepTheta)
                let fineMaxTheta = min(candidateSpec.maxLaunchDeg, bestTheta + stepTheta)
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

                return (
                    ballSpeedMS: min(candidateSpec.maxSpeed, max(candidateSpec.minSpeed, bestV)),
                    launchDeg: min(candidateSpec.maxLaunchDeg, max(candidateSpec.minLaunchDeg, bestTheta))
                )
            }

            if isAutoClub {
                let bandConfig = input.clubBandConfig
                if obsTimes.count < bandConfig.minObservationFrames {
                    let resolution = ClubBandClassifier.insufficientObservationsResolution(
                        observationFrameCount: obsTimes.count
                    )
                    clubBandResolution = resolution
                    spec = ClubCalibration.wideSpec
                } else {
                    let wide = ClubCalibration.wideSpec
                    let provisional = solveMAPSpeedAndLaunch(
                        using: wide,
                        useManifoldProvisionalPrior: true,
                        priorWeightScale: bandConfig.provisionalPriorWeight,
                        coarseStepsV: max(4, bandConfig.provisionalCoarseStepsV),
                        coarseStepsTheta: max(4, bandConfig.provisionalCoarseStepsTheta)
                    )
                    let resolution = ClubBandClassifier.classify(
                        provisionalSpeedMS: provisional.ballSpeedMS,
                        provisionalLaunchDeg: provisional.launchDeg,
                        observationFrameCount: obsTimes.count,
                        previousBand: input.previousClubBand,
                        config: bandConfig
                    )
                    clubBandResolution = resolution
                    if let band = resolution.resolvedBand {
                        spec = ClubCalibration.spec(for: band)
                    } else {
                        spec = wide
                    }
                }
            } else {
                clubBandResolution = nil
                spec = ClubCalibration.spec(for: input.club)
            }

            omegaSpin0 = spec.spinRPM * 2.0 * .pi / 60.0
            let fitted = solveMAPSpeedAndLaunch(using: spec)
            ballSpeedMS = fitted.ballSpeedMS
            launchDeg = fitted.launchDeg

            // 水平打ち出し方向角（3Dピンホール逆投影：Δξ_k = tan(ψ) * z_k / (D0 + z_k)）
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

        let launchRad = launchDeg * .pi / 180.0
        let directionDeg = azimuthRad * 180.0 / .pi
        let spinTilt = min(
            12.0 * .pi / 180.0,
            max(-12.0 * .pi / 180.0, azimuthRad * 0.45)
        )

        // 3. 公認ディンプルゴルフボール3D空力シミュレーション（重力 + スピン依存抗力 + マグヌス揚力）
        struct State3D {
            let t: Double
            let x: Double
            let y: Double
            let z: Double
            let vx: Double
            let vy: Double
            let vz: Double
        }

        let dt = 1.0 / 120.0
        var t = 0.0
        var x = 0.0
        var y = 0.0
        var z = 0.0
        var vx = ballSpeedMS * cos(launchRad) * sin(azimuthRad)
        var vy = ballSpeedMS * sin(launchRad)
        var vz = ballSpeedMS * cos(launchRad) * cos(azimuthRad)

        var samples: [State3D] = [
            State3D(t: 0.0, x: 0.0, y: 0.0, z: 0.0, vx: vx, vy: vy, vz: vz)
        ]
        var maxY3D = 0.0

        for _ in 1...960 {
            let prevT = t
            let prevX = x
            let prevY = y
            let prevZ = z

            let v = max(hypot(vx, hypot(vy, vz)), 0.5)
            let vh = max(hypot(vx, vz), 0.1)
            let omegaSpin = omegaSpin0 * exp(-t / 24.0)
            let spinRatio = (radius * omegaSpin) / max(v, 1.0)

            let cl = min(0.355, (0.55 * spinRatio) / (0.18 + spinRatio))
            let lowSpeedDrag = v < 26.0 ? (26.0 - v) * 0.0014 : 0.0
            let cd = spec.baseCd + lowSpeedDrag + 0.21 * spinRatio + 0.06 * spinRatio * spinRatio

            let dragFactor = aeroConst * cd * v
            let axDrag = -dragFactor * vx
            let ayDrag = -dragFactor * vy
            let azDrag = -dragFactor * vz

            let liftMag = aeroConst * cl * v
            let ayLift = liftMag * vh * cos(spinTilt)
            let azLift = -liftMag * vy * (vz / vh) * cos(spinTilt)
            let axLift = liftMag * v * sin(spinTilt) * 0.35

            let ax = axDrag + axLift
            let ay = ayDrag + ayLift - g
            let az = azDrag + azLift

            vx += ax * dt
            vy += ay * dt
            vz = max(0.5, vz + az * dt)

            t += dt
            x += vx * dt
            y += vy * dt
            z += vz * dt

            if y > maxY3D {
                maxY3D = y
            }

            if t > 0.35 && y <= 0.0 {
                let denom = max(prevY - y, 1e-6)
                let frac = min(1.0, max(0.0, prevY / denom))
                let landT = prevT + frac * dt
                let landX = prevX + frac * (x - prevX)
                let landZ = prevZ + frac * (z - prevZ)
                samples.append(
                    State3D(t: landT, x: landX, y: 0.0, z: landZ, vx: vx, vy: vy, vz: vz)
                )
                break
            }

            samples.append(
                State3D(t: t, x: x, y: y, z: z, vx: vx, vy: vy, vz: vz)
            )
        }

        let landState = samples.last!
        let carryMeters = hypot(landState.x, landState.z)
        let carryYards = max(5.0, min(320.0, carryMeters * 1.09361))
        let apexFeet = max(1.0, min(145.0, maxY3D * 3.28084))
        let hangTimeSeconds = min(6.8, max(1.2, landState.t))

        // 4. 3Dピンホール透視投影によるレーザー弾道 2D 正規化スクリーン射影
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
        gVals.reserveCapacity(tailIndices.count)
        bVals.reserveCapacity(tailIndices.count)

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
            // 透視投影後のスクリーン頂点が正確に yApexTarget と一致するよう2回微調整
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
        predictedPoints.reserveCapacity(input.measuredPoints.count + tailIndices.count / 2 + 2)

        for (localIdx, sampleIdx) in tailIndices.enumerated() {
            let isLastSample = (sampleIdx == samples.count - 1)
            // 120Hz 積分結果を 60Hz 間隔でサンプリング（着弾終端点は必ず含める）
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

        let resultMetrics = ShotMetrics(
            carryYards: carryYards,
            launchDeg: launchDeg,
            directionDeg: directionDeg,
            ballSpeedMS: ballSpeedMS,
            apexFeet: apexFeet,
            resolvedClubBand: clubBandResolution?.resolvedBand,
            clubBandConfidence: clubBandResolution?.confidence
        )

        return BallisticSimulationResult(
            trajectoryPoints: predictedPoints,
            metrics: resultMetrics,
            hangTimeSeconds: hangTimeSeconds,
            clubBandResolution: clubBandResolution
        )
    }

    func resetTracer() {
        finishTracerRevealImmediately()
        videoAnalysisTask?.cancel()
        videoAnalysisTask = nil
        tracerPointsNormalized.removeAll()
        liveTrackedSamples.removeAll()
        camera.pointsToDraw.removeAll()
        activeVideoNominalFPS = 60.0

        metrics = ShotMetrics()
        phase = .idle

        setHint(isVideoMode ? .idleVideoTapToAnalyze : .idleLiveDefault)

        aimPointNormalized = nil
        debugBoundingBoxNormalized = nil
        lockedBallCenter = nil
        armedRecordingURL = nil
        videoShotTime = 0.0
        isContinuousAutoMode = false
        isWaitingToSearchForNextBall = false

        camera.stopTracking()

        if !isVideoMode {
            videoThumbnail = nil
        }
    }

    func armTracking(
        atPixelPoint point: CGPoint,
        in containerSize: CGSize = .zero,
        normalizedVideoPoint: CGPoint? = nil
    ) {
        if let gate = canBeginMeasurementGate, !gate() {
            return
        }
        finishTracerRevealImmediately()
        isWaitingToSearchForNextBall = false
        tracerPointsNormalized.removeAll()
        liveTrackedSamples.removeAll()
        camera.pointsToDraw.removeAll()
        metrics = ShotMetrics()

        if isVideoMode {
            isContinuousAutoMode = false
            armedRecordingURL = nil
            videoAnalysisTask?.cancel()
            videoAnalysisTask = nil

            let resolvedNormPoint: CGPoint
            if let normalizedVideoPoint {
                resolvedNormPoint = normalizedVideoPoint
            } else if let existingAim = self.aimPointNormalized {
                resolvedNormPoint = existingAim
            } else if containerSize.width > 0 && containerSize.height > 0 {
                resolvedNormPoint = CGPoint(
                    x: min(max(point.x / containerSize.width, 0.0), 1.0),
                    y: min(max(point.y / containerSize.height, 0.0), 1.0)
                )
            } else {
                resolvedNormPoint = CGPoint(
                    x: min(max(point.x, 0.0), 1.0),
                    y: min(max(point.y, 0.0), 1.0)
                )
            }

            self.aimPointNormalized = resolvedNormPoint
            self.lockedBallCenter = resolvedNormPoint
            let boxWidth: CGFloat = 0.05
            let boxHeight: CGFloat = 0.05
            self.debugBoundingBoxNormalized = CGRect(
                x: resolvedNormPoint.x - boxWidth / 2,
                y: resolvedNormPoint.y - boxHeight / 2,
                width: boxWidth,
                height: boxHeight
            )
            self.phase = .armed
            self.setHint(.videoAnalyzing)
            if let url = self.currentVideoURL {
                self.runVideoAnalysisLoop(at: url)
            }
        } else {
            let effectiveSize: CGSize
            if containerSize.width > 0 && containerSize.height > 0 {
                effectiveSize = containerSize
            } else if let bounds = camera.previewLayer?.bounds,
                      bounds.width > 0 && bounds.height > 0 {
                effectiveSize = bounds.size
            } else {
                effectiveSize = .zero
            }

            let normalizedPoint: CGPoint
            if effectiveSize.width > 0 && effectiveSize.height > 0 {
                normalizedPoint = CGPoint(
                    x: min(max(point.x / effectiveSize.width, 0.0), 1.0),
                    y: min(max(point.y / effectiveSize.height, 0.0), 1.0)
                )
            } else {
                normalizedPoint = CGPoint(
                    x: min(max(point.x, 0.0), 1.0),
                    y: min(max(point.y, 0.0), 1.0)
                )
            }

            let aspect = (effectiveSize.width > 0 && effectiveSize.height > 0)
                ? (effectiveSize.width / effectiveSize.height)
                : (16.0 / 9.0)
            let boxWidth: CGFloat = 0.05
            let boxHeight: CGFloat = boxWidth * aspect

            self.aimPointNormalized = normalizedPoint
            self.lockedBallCenter = normalizedPoint
            self.debugBoundingBoxNormalized = CGRect(
                x: normalizedPoint.x - boxWidth / 2,
                y: normalizedPoint.y - boxHeight / 2,
                width: boxWidth,
                height: boxHeight
            )
            self.phase = .armed
            self.setHint(
                self.isContinuousAutoMode
                    ? .liveAutoPositionAdjusted
                    : .liveManualArmed
            )
            let plannedURL = camera.armTracking(atPixelPoint: point)
            self.armedRecordingURL = plannedURL ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("armed_\(UUID().uuidString).mp4")
        }
    }

    func startAutoMode() {
        if let gate = canBeginMeasurementGate, !gate() {
            return
        }
        if isVideoMode {
            thumbnailGenerationTask?.cancel()
            thumbnailGenerationTask = nil
            videoAnalysisTask?.cancel()
            videoAnalysisTask = nil
            removeCurrentImportedVideo()
            isVideoMode = false
            videoThumbnail = nil
            camera.start()
        }
        self.resetTracer()
        isContinuousAutoMode = true
        self.phase = .searching
        self.setHint(.liveAutoPlaceBallInFrame)
        camera.startAutoDetection(atNormalizedViewPoint: autoSearchPoint)
    }

    func returnToLiveCamera() {
        thumbnailGenerationTask?.cancel()
        thumbnailGenerationTask = nil
        videoAnalysisTask?.cancel()
        videoAnalysisTask = nil
        removeCurrentImportedVideo()
        isVideoMode = false
        videoThumbnail = nil
        resetTracer()
        isTapEnabled = true
        camera.start()
    }

    private func waitForNextBall() {
        guard isContinuousAutoMode, !isVideoMode else {
            return
        }

        // 保存完了までの余韻中も現在のショット弾道アニメーションを画面上に残し、次の探索開始時にクリアする
        liveTrackedSamples.removeAll()
        aimPointNormalized = nil
        lockedBallCenter = nil
        armedRecordingURL = nil
        debugBoundingBoxNormalized = nil
        isWaitingToSearchForNextBall = true
        phase = .waitingForNextBall
        setHint(.liveWaitingForNextBall)
    }

    private func searchForNextBallWhenReady() {
        guard isWaitingToSearchForNextBall,
              isContinuousAutoMode,
              !isVideoMode else {
            return
        }

        finishTracerRevealImmediately()
        tracerPointsNormalized.removeAll()
        camera.pointsToDraw.removeAll()
        metrics = ShotMetrics()

        isWaitingToSearchForNextBall = false
        armedRecordingURL = nil
        phase = .searching
        setHint(.liveSearchingNextBall)
        camera.startAutoDetection(atNormalizedViewPoint: autoSearchPoint)
    }

    func setZoom(scale: CGFloat) {
        self.currentZoomScale = scale
        camera.setZoom(scale: scale)
    }

    func stopMeasurement() {
        finishTracerRevealImmediately()
        postShotBannerDismissTask?.cancel()
        postShotBannerDismissTask = nil
        thumbnailGenerationTask?.cancel()
        thumbnailGenerationTask = nil
        videoAnalysisTask?.cancel()
        videoAnalysisTask = nil
        armedRecordingURL = nil
        camera.stopTracking()
        camera.stop()
    }

    func forceEndAndSave(isManual: Bool = true) {
        guard phase == .shotTracking else { return }
        isContinuousAutoMode = false
        isWaitingToSearchForNextBall = false
        armedRecordingURL = nil
        self.runBallisticSimulation()
        self.onShotCompleted?()
        let savedPoints = self.tracerPointsNormalized
        self.phase = .idle
        if isVideoMode {
            if let rawURL = currentVideoURL {
                self.setHint(.videoSavingTracer)
                exportImportedVideo(rawURL: rawURL)
            } else {
                self.setHint(.empty)
            }
        } else {
            self.setHint(isManual ? .liveSavingManual : .liveSavingCompleted)
            self.camera.stopRecordingWithMetrics(
                points: savedPoints,
                carry: self.metrics.carryYards,
                speed: self.metrics.ballSpeedMS,
                launch: self.metrics.launchDeg,
                apex: self.metrics.apexFeet,
                hangTime: self.simulatedHangTime,
                includeMetricsOverlay: self.showMetricsOverlay
            )
        }
    }

    func beginVideoImportLoading() {
        thumbnailGenerationTask?.cancel()
        thumbnailGenerationTask = nil
        videoAnalysisTask?.cancel()
        videoAnalysisTask = nil
        finishTracerRevealImmediately()
        removeCurrentImportedVideo()
        self.isContinuousAutoMode = false
        self.isWaitingToSearchForNextBall = false
        self.isVideoMode = true
        self.isRecording = false
        self.armedRecordingURL = nil
        self.videoThumbnail = nil
        self.tracerPointsNormalized.removeAll()
        self.liveTrackedSamples.removeAll()
        self.camera.pointsToDraw.removeAll()
        self.metrics = ShotMetrics()
        self.aimPointNormalized = nil
        self.debugBoundingBoxNormalized = nil
        self.lockedBallCenter = nil
        self.phase = .idle
        self.isTapEnabled = false
        self.camera.stopTracking()
        self.camera.stop()
        self.setHint(.videoImporting)
    }

    func prepareVideoAnalysis(at url: URL) {
        thumbnailGenerationTask?.cancel()
        thumbnailGenerationTask = nil
        videoAnalysisTask?.cancel()
        videoAnalysisTask = nil
        if currentVideoURL != url {
            removeCurrentImportedVideo()
        }
        self.currentVideoURL = url
        self.isContinuousAutoMode = false
        self.isWaitingToSearchForNextBall = false
        self.isVideoMode = true
        self.isRecording = false
        self.camera.stopTracking()
        self.camera.stop()
        self.resetTracer()
        self.videoThumbnail = nil
        self.isTapEnabled = false
        self.setHint(.videoImporting)

        thumbnailGenerationTask = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            // B6: 4K動画のフル解像度サムネイル展開によるメモリ急増を防ぐ
            generator.maximumSize = CGSize(width: 1920, height: 1920)

            let candidateTimes = [
                CMTime(seconds: 0.1, preferredTimescale: 600),
                .zero
            ]
            var loadedCGImage: CGImage?
            for candidateTime in candidateTimes {
                if Task.isCancelled { return }
                if let (cgImg, _) = try? await generator.image(at: candidateTime) {
                    loadedCGImage = cgImg
                    break
                }
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.currentVideoURL == url else { return }
                self.thumbnailGenerationTask = nil
                if let cgImage = loadedCGImage {
                    self.videoThumbnail = UIImage(cgImage: cgImage)
                    self.setHint(.idleVideoTapToAnalyze)
                    self.isTapEnabled = true
                } else {
                    self.handleVideoImportFailure("動画のサムネイルを取得できませんでした。別の動画を選択してください。")
                }
            }
        }
    }

    func handleVideoImportFailure(_ message: String) {
        thumbnailGenerationTask?.cancel()
        thumbnailGenerationTask = nil
        isTapEnabled = (videoThumbnail != nil)
        setHint(.alertOrError(message))
    }

    private func removeCurrentImportedVideo() {
        guard let urlToRemove = currentVideoURL else { return }
        self.currentVideoURL = nil

        // エクスポート処理中の動画はエクスポート完了時に削除する
        guard !activeExportVideoURLs.contains(urlToRemove) else { return }

        do {
            try FileManager.default.removeItem(at: urlToRemove)
        } catch CocoaError.fileNoSuchFile {
            // 一時領域はOSが先に削除する場合がある。
        } catch {
            AppLogger.error("Imported video cleanup failed: \(error)", category: .export)
        }
    }

    nonisolated static func cgImageOrientation(
        from transform: CGAffineTransform
    ) -> CGImagePropertyOrientation {
        VideoAnalyzer.cgImageOrientation(from: transform)
    }

    nonisolated static func rawBufferPoint(
        fromVisionPoint visionPoint: CGPoint,
        orientation: CGImagePropertyOrientation
    ) -> CGPoint {
        VideoAnalyzer.rawBufferPoint(fromVisionPoint: visionPoint, orientation: orientation)
    }

    // =====================================================================
    // ★ 映像解析メインループ（VideoAnalyzer へ委譲）
    // =====================================================================
    private func runVideoAnalysisLoop(at url: URL) {
        let initialPoint = self.firstRealPointCoordinate()
        let selectedClubSnapshot = self.selectedClub

        videoAnalysisTask?.cancel()
        videoAnalysisTask = Task { [weak self] in
            guard let self else { return }

            let input = VideoAnalyzer.Input(
                videoURL: url,
                startPointNormalized: initialPoint,
                club: selectedClubSnapshot,
                interFrameYieldNanoseconds: 5_000_000
            )

            let handlers = VideoAnalyzer.ProgressHandlers(
                onMetadataLoaded: { [weak self] nominalFPS, _ in
                    guard let viewModel = self else { return }
                    await MainActor.run {
                        viewModel.activeVideoNominalFPS = nominalFPS
                    }
                },
                shouldContinue: { [weak self] in
                    guard let viewModel = self else { return false }
                    return await MainActor.run {
                        viewModel.isVideoMode && (viewModel.phase == .armed || viewModel.phase == .shotTracking)
                    }
                },
                onDebugBoundingBox: { [weak self] rect in
                    guard let viewModel = self else { return }
                    await MainActor.run {
                        guard viewModel.isVideoMode else { return }
                        viewModel.debugBoundingBoxNormalized = rect
                    }
                },
                onShotDetected: { [weak self] initialTrajectory, shotTimeSeconds in
                    guard let viewModel = self else { return }
                    await MainActor.run {
                        guard viewModel.isVideoMode, viewModel.phase == .armed else { return }
                        viewModel.phase = .shotTracking
                        viewModel.setHint(.videoShotDetectedAnalyzing)
                        viewModel.tracerPointsNormalized = initialTrajectory.map(\.point)
                        viewModel.liveTrackedSamples = initialTrajectory
                        viewModel.videoShotTime = shotTimeSeconds
                    }
                },
                onTrajectoryPointAppended: { [weak self] sample in
                    guard let viewModel = self else { return }
                    await MainActor.run {
                        guard viewModel.isVideoMode, viewModel.phase == .shotTracking else { return }
                        viewModel.tracerPointsNormalized.append(sample.point)
                        viewModel.liveTrackedSamples.append(sample)
                    }
                }
            )

            do {
                let output = try await VideoAnalyzer().analyze(input, handlers: handlers)
                guard !Task.isCancelled else { return }

                await MainActor.run {
                    guard self.isVideoMode else { return }
                    if output.isShotDetected {
                        if self.phase == .armed {
                            self.phase = .shotTracking
                            self.tracerPointsNormalized = output.trajectory.map(\.point)
                            self.liveTrackedSamples = output.trajectory
                            self.videoShotTime = output.shotTimeSeconds
                        }
                        if self.phase == .shotTracking {
                            self.forceEndAndSave(isManual: false)
                        }
                    } else if self.phase == .armed {
                        self.setHint(.videoNotDetectedRetry)
                        self.phase = .idle
                        self.debugBoundingBoxNormalized = nil
                    } else if self.phase == .shotTracking {
                        self.forceEndAndSave(isManual: false)
                    }
                }
            } catch is VideoAnalyzer.AnalysisError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.setHint(.videoLoadError)
                    self.phase = .idle
                }
            }
        }
    }

    private func setupCallbacks() {
        camera.onDebugBoundingBox = { [weak self] viewNormBox in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                self.debugBoundingBoxNormalized = viewNormBox
                if self.phase == .armed, self.lockedBallCenter == nil, let box = viewNormBox {
                    self.lockedBallCenter = CGPoint(x: box.midX, y: box.midY)
                }
            }
        }
        camera.onAutoLockComplete = { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                self.isWaitingToSearchForNextBall = false
                self.phase = .armed
                self.setHint(.liveAutoLockedAndRecording)
                if let box = self.debugBoundingBoxNormalized {
                    self.lockedBallCenter = CGPoint(x: box.midX, y: box.midY)
                }
            }
        }
        camera.onRecordingPreparing = { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                self.isRecording = false
                if self.phase == .armed {
                    self.setHint(.liveRecordingPreparing)
                }
            }
        }
        camera.onRecordingReady = { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                if self.phase == .armed {
                    self.setHint(
                        self.isContinuousAutoMode
                            ? .liveAutoPositionAdjustedAndRecording
                            : .liveManualReadyToHit
                    )
                }
            }
        }
        camera.onRecordingStateChanged = { [weak self] isRec in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRecording = isRec
                if !isRec {
                    self.searchForNextBallWhenReady()
                }
            }
        }
        camera.onArmedRecordingAssigned = { [weak self] recordingURL in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                self.armedRecordingURL = recordingURL
            }
        }
        camera.onVideoSaved = { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                self.setHint(.savedToCameraRoll)
                self.schedulePostShotSaveBannerAutoDismiss()
            }
        }
        camera.onVideoSaveFailed = { [weak self] message, failedRecordingURL in
            DispatchQueue.main.async {
                self?.handleCameraVideoSaveFailure(
                    message: message,
                    failedRecordingURL: failedRecordingURL
                )
            }
        }
        camera.onCameraUnavailable = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, !self.isVideoMode else { return }
                self.setHint(HintKind.classifyExternalText(message))
                self.phase = .idle
            }
        }
        camera.onPermissionDenied = { [weak self] kind, message in
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshPermissionStatuses()
                self.activePermissionPrompt = PermissionPrompt(kind: kind, message: message)
            }
        }
        camera.onThermalStateChanged = { [weak self] state in
            DispatchQueue.main.async {
                self?.thermalState = state
            }
        }
        camera.onSessionInterruptionChanged = { [weak self] interrupted, message in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSessionInterrupted = interrupted
                guard !self.isVideoMode else { return }
                if interrupted {
                    self.isRecording = false
                    self.isContinuousAutoMode = false
                    self.isWaitingToSearchForNextBall = false
                    self.armedRecordingURL = nil
                    self.debugBoundingBoxNormalized = nil
                    if self.phase != .idle {
                        self.phase = .idle
                    }
                    self.setHint(
                        .sessionInterrupted(
                            message ?? "システムの割り込みによりカメラを一時停止しました"
                        )
                    )
                } else if self.phase == .idle && self.tracerPointsNormalized.count <= 1 {
                    self.setHint(.idleLiveDefault)
                }
            }
        }
        camera.onTrackedPoint = { [weak self] point, presentationTime in
            guard let self else { return }

            DispatchQueue.main.async {
                guard !self.isVideoMode else {
                    AppLogger.debug("⚠️ CameraManager.onTrackedPoint ignored in video mode")
                    return
                }
                guard self.phase == .shotTracking else { return }

                var filteredPoint = point
                if let startPt = self.lockedBallCenter {
                    let dx = point.x - startPt.x
                    let filterRate: CGFloat = 0.3
                    filteredPoint = CGPoint(x: startPt.x + dx * filterRate, y: point.y)
                }

                if self.tracerPointsNormalized.isEmpty,
                   let startPt = self.lockedBallCenter {
                    self.tracerPointsNormalized.append(startPt)
                    self.liveTrackedSamples.append(
                        TimedTrackedPoint(point: startPt, presentationTime: presentationTime)
                    )
                }

                self.tracerPointsNormalized.append(filteredPoint)
                self.liveTrackedSamples.append(
                    TimedTrackedPoint(point: filteredPoint, presentationTime: presentationTime)
                )
                self.camera.pointsToDraw = self.tracerPointsNormalized
            }
        }
        camera.onShotBegan = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                guard !self.isVideoMode else {
                    AppLogger.debug("⚠️ CameraManager.onShotBegan ignored in video mode")
                    return
                }
                AppLogger.debug("🚨 SHOT ROUTE: CameraManager.onShotBegan")
                self.finishTracerRevealImmediately()
                self.phase = .shotTracking
                self.setHint(.liveShotSimulating)
            }
        }

        camera.onShotEnded = { [weak self] in
            guard let self else { return }

            DispatchQueue.main.async {
                guard !self.isVideoMode else {
                    AppLogger.debug("⚠️ CameraManager.onShotEnded ignored in video mode")
                    return
                }

                self.armedRecordingURL = nil
                self.runBallisticSimulation()
                self.onShotCompleted?()
                let savedPoints = self.tracerPointsNormalized
                let shouldContinue = self.isContinuousAutoMode
                if shouldContinue {
                    self.waitForNextBall()
                } else {
                    self.phase = .idle
                    self.setHint(.liveSavingCompletedEllipsis)
                }

                self.camera.stopRecordingWithMetrics(
                    points: savedPoints,
                    carry: self.metrics.carryYards,
                    speed: self.metrics.ballSpeedMS,
                    launch: self.metrics.launchDeg,
                    apex: self.metrics.apexFeet,
                    hangTime: self.simulatedHangTime,
                    includeMetricsOverlay: self.showMetricsOverlay
                )
            }
        }

        camera.onTrackingLost = { [weak self] in
            guard let self else { return }

            DispatchQueue.main.async {
                guard !self.isVideoMode else {
                    AppLogger.debug("⚠️ CameraManager.onTrackingLost ignored in video mode")
                    return
                }

                if self.phase == .shotTracking {
                    self.armedRecordingURL = nil
                    self.runBallisticSimulation()
                    self.onShotCompleted?()
                    let savedPoints = self.tracerPointsNormalized
                    let shouldContinue = self.isContinuousAutoMode
                    if shouldContinue {
                        self.waitForNextBall()
                    } else {
                        self.phase = .idle
                        self.setHint(.liveSavingPredictedTail)
                    }

                    self.camera.stopRecordingWithMetrics(
                        points: savedPoints,
                        carry: self.metrics.carryYards,
                        speed: self.metrics.ballSpeedMS,
                        launch: self.metrics.launchDeg,
                        apex: self.metrics.apexFeet,
                        hangTime: self.simulatedHangTime,
                        includeMetricsOverlay: self.showMetricsOverlay
                    )
                } else if self.phase == .searching {
                    if self.isContinuousAutoMode {
                        self.setHint(.liveSearchingNextBall)
                    } else {
                        self.phase = .idle
                        self.setHint(.liveBallLost)
                    }
                    self.debugBoundingBoxNormalized = nil
                }
            }
        }
    }

    func runBallisticSimulation() {
        guard let startPt = lockedBallCenter ?? tracerPointsNormalized.first else {
            return
        }

        let rawPoints = tracerPointsNormalized
        let rawSamples = liveTrackedSamples
        let hasPresentationTimes =
            rawSamples.count == rawPoints.count &&
            rawSamples.count >= 2

        // 有効な実測点だけを抽出する（30fps動画のインパクト直後の大ジャンプ上昇ステップも許容）
        var measuredPoints: [CGPoint] = []
        var measuredPresentationTimes: [CMTime] = []
        var usedSyntheticFallback = hasPresentationTimes && rawSamples.contains(where: \.isSynthetic)

        for (index, point) in rawPoints.enumerated() {
            let clampedPoint = CGPoint(
                x: min(max(point.x, 0.0), 1.0),
                y: min(max(point.y, 0.0), 1.0)
            )

            if let last = measuredPoints.last {
                let distance = hypot(clampedPoint.x - last.x, clampedPoint.y - last.y)
                let dyUp = last.y - clampedPoint.y
                let dxAbs = abs(clampedPoint.x - last.x)
                let isValidRisingLaunchStep =
                    dyUp > 0.0015 &&
                    dxAbs <= max(0.09, dyUp * 0.65)
                let maxAllowedStep: CGFloat = isValidRisingLaunchStep
                    ? 0.68
                    : (isVideoMode ? 0.25 : 0.14)

                if distance >= 0.0015 && distance <= maxAllowedStep {
                    measuredPoints.append(clampedPoint)
                    if hasPresentationTimes {
                        measuredPresentationTimes.append(rawSamples[index].presentationTime)
                    }
                }
            } else {
                measuredPoints.append(clampedPoint)
                if hasPresentationTimes {
                    measuredPresentationTimes.append(rawSamples[index].presentationTime)
                }
            }
        }

        // ショット確定後に実測点が1点しか残らなかった場合でも、クラブ別フォールバック初速で3D弾道と数値を生成する
        if measuredPoints.count < 2 {
            let origin = measuredPoints.first ?? CGPoint(
                x: min(max(startPt.x, 0.0), 1.0),
                y: min(max(startPt.y, 0.0), 1.0)
            )
            let syntheticSecond = CGPoint(x: origin.x, y: max(0.05, origin.y - 0.055))
            measuredPoints = [origin, syntheticSecond]
            measuredPresentationTimes.removeAll()
            usedSyntheticFallback = true
        }

        let fallbackFPS = Double(max(isVideoMode ? activeVideoNominalFPS : 60.0, 1.0))
        let fallbackMeasuredTime = Double(max(1, measuredPoints.count - 1)) / fallbackFPS

        let measuredTime: Double
        let sampleTimesSeconds: [Double]?
        if measuredPresentationTimes.count == measuredPoints.count,
           let firstTime = measuredPresentationTimes.first,
           let lastTime = measuredPresentationTimes.last {
            let duration = CMTimeGetSeconds(CMTimeSubtract(lastTime, firstTime))
            if duration > 0 {
                measuredTime = duration
                let t0 = CMTimeGetSeconds(firstTime)
                sampleTimesSeconds = measuredPresentationTimes.map {
                    max(0.0, CMTimeGetSeconds($0) - t0)
                }
            } else {
                measuredTime = fallbackMeasuredTime
                sampleTimesSeconds = nil
            }
        } else {
            measuredTime = fallbackMeasuredTime
            sampleTimesSeconds = nil
        }

        let isPortraitSpace: Bool
        if isVideoMode, let thumbSize = videoThumbnail?.size {
            isPortraitSpace = thumbSize.height > thumbSize.width
        } else if !isVideoMode,
                  let bounds = camera.previewLayer?.bounds,
                  bounds.width > 0 && bounds.height > 0 {
            isPortraitSpace = bounds.height > bounds.width
        } else {
            isPortraitSpace = false
        }

        let isAutoSelected = (selectedClub == Self.autoClubOption)
        let simInput = BallisticSimulationInput(
            measuredPoints: measuredPoints,
            measuredDurationSeconds: measuredTime,
            club: selectedClub,
            horizontalFOVDegrees: camera.currentHorizontalFOVDegrees,
            zoomScale: isVideoMode ? 1.0 : currentZoomScale,
            isPortraitSpace: isPortraitSpace,
            sampleTimesSeconds: sampleTimesSeconds,
            isSyntheticFallback: usedSyntheticFallback,
            previousClubBand: isAutoSelected ? lastResolvedClubBand : nil
        )

        let simResult = Self.simulate3DLaserTrajectory(simInput)
        lastClubBandResolution = simResult.clubBandResolution
        if isAutoSelected, let resolution = simResult.clubBandResolution {
            lastResolvedClubBand = resolution.resolvedBand
            let bandLabel = resolution.resolvedBand?.rawValue ?? "wide_fallback"
            let provisionalLabel: String
            if let pv = resolution.provisionalBallSpeedMS,
               let pt = resolution.provisionalLaunchDeg {
                provisionalLabel = String(format: "(%.1f m/s, %.1f°)", pv, pt)
            } else {
                provisionalLabel = "n/a"
            }
            let fallbackLabel = resolution.fallbackReason?.rawValue ?? "none"
            AppLogger.info(
                "[AutoClubBand] band=\(bandLabel) confidence=\(String(format: "%.2f", resolution.confidence)) provisional=\(provisionalLabel) obsFrames=\(resolution.observationFrameCount) fallback=\(fallbackLabel)",
                category: .vision
            )
        }
        metrics = simResult.metrics
        simulatedHangTime = simResult.hangTimeSeconds
        tracerPointsNormalized = simResult.trajectoryPoints
        camera.pointsToDraw = simResult.trajectoryPoints
        startLiveTracerRevealAnimation(
            measuredCount: measuredPoints.count,
            allPoints: simResult.trajectoryPoints,
            hangTime: simResult.hangTimeSeconds
        )
    }

    func simulatePostImpactTrackingForTesting(
        startPoint: CGPoint,
        samples: [(point: CGPoint, timeSeconds: Double)],
        isVideoMode: Bool,
        club: String
    ) {
        self.isVideoMode = isVideoMode
        self.selectedClub = club
        self.lockedBallCenter = startPoint
        self.tracerPointsNormalized = samples.map(\.point)
        self.liveTrackedSamples = samples.map {
            TimedTrackedPoint(
                point: $0.point,
                presentationTime: CMTime(seconds: $0.timeSeconds, preferredTimescale: 600)
            )
        }
        runBallisticSimulation()
    }

    func handleCameraVideoSaveFailure(
        message: String,
        failedRecordingURL: URL?
    ) {
        setHint(.alertOrError(message))
        refreshRecoveredVideos()
        if !isVideoMode,
           phase == .armed,
           let failedRecordingURL,
           failedRecordingURL == armedRecordingURL {
            armedRecordingURL = nil
            phase = .idle
            debugBoundingBoxNormalized = nil
        }
    }

    private func startLiveTracerRevealAnimation(
        measuredCount: Int,
        allPoints: [CGPoint],
        hangTime: Double
    ) {
        tracerRevealCompletionTask?.cancel()
        tracerRevealCompletionTask = nil
        guard allPoints.count >= 3 else {
            tracerRevealSchedule = nil
            return
        }

        let cum = TaperedTracerRibbon.cumulativeLengths(for: allPoints)
        let totalLen = max(cum.last ?? 1.0, 0.0001)
        let measuredIdx = min(max(0, measuredCount - 1), allPoints.count - 1)
        let apexIdx = TaperedTracerRibbon.apexIndex(in: allPoints)

        let startRatio = min(0.28, max(0.03, cum[measuredIdx] / totalLen))
        let apexRatio = max(startRatio + 0.08, min(0.94, cum[apexIdx] / totalLen))
        let totalDuration = min(4.8, max(2.6, hangTime * 0.88))
        let climbDuration = totalDuration * 0.34

        let schedule = TracerRevealSchedule(
            startReferenceTime: Date().timeIntervalSinceReferenceDate,
            totalDuration: totalDuration,
            climbDuration: climbDuration,
            startRatio: startRatio,
            apexRatio: apexRatio
        )
        tracerRevealSchedule = schedule

        let sleepNanos = UInt64((totalDuration + 0.02) * 1_000_000_000)
        tracerRevealCompletionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: sleepNanos)
            guard !Task.isCancelled, let self else { return }
            if self.tracerRevealSchedule == schedule {
                self.tracerRevealSchedule = nil
            }
            self.tracerRevealCompletionTask = nil
        }
    }

    private func firstRealPointCoordinate() -> CGPoint {
        self.lockedBallCenter ?? self.aimPointNormalized ?? CGPoint(x: 0.5, y: 0.72)
    }
}

// MARK: - インポート動画専用のエクスポート処理
extension MeasurementViewModel {
    private func exportImportedVideo(rawURL: URL) {
        let compDataPoints = self.tracerPointsNormalized
        let carry = self.metrics.carryYards
        let speed = self.metrics.ballSpeedMS
        let launch = self.metrics.launchDeg
        let apex = self.metrics.apexFeet
        let includeMetricsOverlay = self.showMetricsOverlay
        let adjustedShotTime = max(0.0, self.videoShotTime - 0.03)
        let targetHangTime = max(2.6, min(5.4, self.simulatedHangTime * 0.90))
        activeExportVideoURLs.insert(rawURL)
        isExportingVideo = true

        Task { [weak self] in
            let finalizeExportStateOnMain: () -> Void = { [weak self] in
                guard let self else {
                    try? FileManager.default.removeItem(at: rawURL)
                    return
                }
                self.activeExportVideoURLs.remove(rawURL)
                self.isExportingVideo = !self.activeExportVideoURLs.isEmpty
                if self.currentVideoURL != rawURL {
                    try? FileManager.default.removeItem(at: rawURL)
                }
            }
            let finishExportCleanup: () -> Void = {
                DispatchQueue.main.async {
                    finalizeExportStateOnMain()
                }
            }

            guard let self else {
                try? FileManager.default.removeItem(at: rawURL)
                return
            }

            let asset = AVURLAsset(url: rawURL)
            do {
                guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                    DispatchQueue.main.async {
                        finalizeExportStateOnMain()
                        self.setHint(.videoCompositionFailed)
                    }
                    return
                }
                let size = try await videoTrack.load(.naturalSize)
                let transform = try await videoTrack.load(.preferredTransform)
                let timeRange = try await videoTrack.load(.timeRange)
                let transformedRect = CGRect(origin: .zero, size: size).applying(transform)
                let renderSize = CGSize(
                    width: abs(transformedRect.width),
                    height: abs(transformedRect.height)
                )
                let normalizedTransform = transform.concatenating(
                    CGAffineTransform(
                        translationX: -transformedRect.minX,
                        y: -transformedRect.minY
                    )
                )
                let composition = AVMutableComposition()
                guard let compVideoTrack = composition.addMutableTrack(
                    withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                    DispatchQueue.main.async {
                        finalizeExportStateOnMain()
                        self.setHint(.videoCompositionFailed)
                    }
                    return
                }
                try compVideoTrack.insertTimeRange(timeRange, of: videoTrack, at: .zero)
                if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first,
                   let compAudioTrack = composition.addMutableTrack(
                       withMediaType: .audio,
                       preferredTrackID: kCMPersistentTrackID_Invalid
                   ) {
                    try compAudioTrack.insertTimeRange(timeRange, of: audioTrack, at: .zero)
                }

                let parentLayer = CALayer()
                parentLayer.frame = CGRect(origin: .zero, size: renderSize)
                let videoLayer = CALayer()
                videoLayer.frame = parentLayer.bounds
                let overlayLayer = CALayer()
                overlayLayer.frame = parentLayer.bounds
                parentLayer.addSublayer(videoLayer)
                parentLayer.addSublayer(overlayLayer)

                let apexIndex = TaperedTracerRibbon.apexIndex(in: compDataPoints)
                let assetDurationSeconds = max(0.5, CMTimeGetSeconds(timeRange.duration))
                let remainingAfterShot = max(0.6, assetDurationSeconds - adjustedShotTime)
                let endHoldBuffer = min(0.65, max(0.20, remainingAfterShot * 0.22))
                let availableFlightWindow = max(0.55, remainingAfterShot - endHoldBuffer)
                let animDuration = min(targetHangTime, availableFlightWindow)
                var climbDuration = animDuration * 0.36
                var dropBubbleFraction = 0.78

                if compDataPoints.count > 1 {
                    let ribbonBuild = TaperedTracerRibbon.buildCoreAnimationLayers(
                        normalizedPoints: compDataPoints,
                        renderSize: renderSize,
                        beginTime: adjustedShotTime,
                        totalDuration: animDuration
                    )
                    climbDuration = ribbonBuild.climbDuration
                    dropBubbleFraction = ribbonBuild.dropBubbleTimeFraction
                    overlayLayer.addSublayer(ribbonBuild.layer)
                }

                let apexPointNorm = compDataPoints.indices.contains(apexIndex)
                    ? compDataPoints[apexIndex]
                    : CGPoint(x: 0.5, y: 0.4)
                let lastPointNorm = compDataPoints.last ?? CGPoint(x: 0.6, y: 0.6)
                let apexX = apexPointNorm.x * renderSize.width
                let apexY = (1.0 - apexPointNorm.y) * renderSize.height
                let carryX = lastPointNorm.x * renderSize.width
                let carryY = (1.0 - lastPointNorm.y) * renderSize.height
                let isTooClose = hypot(apexX - carryX, apexY - carryY) < (renderSize.width * 0.15)
                let clampCenter = { (center: CGPoint, size: CGSize) -> CGPoint in
                    let minX = size.width / 2.0 + 16.0
                    let maxX = max(minX, renderSize.width - size.width / 2.0 - 16.0)
                    let minY = size.height / 2.0 + 16.0
                    let maxY = max(minY, renderSize.height - size.height / 2.0 - 16.0)
                    return CGPoint(
                        x: min(max(center.x, minX), maxX),
                        y: min(max(center.y, minY), maxY)
                    )
                }

                if includeMetricsOverlay && carry > 0 {
                    let bubble = self.createStyledBubbleLayer(
                        text: Self.apexText(apexFeet: apex),
                        gradientColors: [
                            UIColor(red: 0.16, green: 0.38, blue: 0.64, alpha: 0.90).cgColor,
                            UIColor(red: 0.08, green: 0.20, blue: 0.38, alpha: 0.95).cgColor
                        ],
                        renderSize: renderSize
                    )
                    let finalX = isTooClose ? (apexX - bubble.bounds.width - 20) : (apexX - bubble.bounds.width - 15)
                    let finalY = isTooClose ? (apexY + 50) : (apexY + 20)
                    bubble.position = clampCenter(
                        CGPoint(x: finalX + bubble.bounds.width / 2, y: finalY + bubble.bounds.height / 2),
                        bubble.bounds.size
                    )
                    self.addAnimationToLayer(bubble, beginTime: adjustedShotTime + climbDuration)
                    overlayLayer.addSublayer(bubble)

                    let speedBubble = self.createStyledBubbleLayer(
                        text: Self.speedAndLaunchText(speedMS: speed, launchDeg: launch),
                        gradientColors: [
                            UIColor(red: 0.10, green: 0.25, blue: 0.45, alpha: 0.85).cgColor,
                            UIColor(red: 0.05, green: 0.12, blue: 0.25, alpha: 0.90).cgColor
                        ],
                        renderSize: renderSize
                    )
                    let firstPt = compDataPoints.first ?? CGPoint(x: 0.5, y: 0.8)
                    speedBubble.position = clampCenter(
                        CGPoint(
                            x: firstPt.x * renderSize.width + 15 + speedBubble.bounds.width / 2,
                            y: (1.0 - firstPt.y) * renderSize.height - 30 + speedBubble.bounds.height / 2
                        ),
                        speedBubble.bounds.size
                    )
                    self.addAnimationToLayer(speedBubble, beginTime: adjustedShotTime + 0.08)
                    overlayLayer.addSublayer(speedBubble)

                    let carryBubble = self.createStyledBubbleLayer(
                        text: Self.carryText(carryYards: carry),
                        gradientColors: [
                            UIColor(red: 0.12, green: 0.42, blue: 0.22, alpha: 0.90).cgColor,
                            UIColor(red: 0.05, green: 0.22, blue: 0.10, alpha: 0.95).cgColor
                        ],
                        renderSize: renderSize
                    )
                    let carryFinalX = isTooClose ? (carryX + 15) : (carryX - carryBubble.bounds.width * 0.5)
                    let carryFinalY = isTooClose ? (carryY - carryBubble.bounds.height * 0.5) : (carryY + 30)
                    carryBubble.position = clampCenter(
                        CGPoint(
                            x: carryFinalX + carryBubble.bounds.width / 2,
                            y: carryFinalY + carryBubble.bounds.height / 2
                        ),
                        carryBubble.bounds.size
                    )
                    self.addAnimationToLayer(carryBubble, beginTime: adjustedShotTime + (animDuration * dropBubbleFraction))
                    overlayLayer.addSublayer(carryBubble)
                }

                var layerConfig = AVVideoCompositionLayerInstruction.Configuration(assetTrack: compVideoTrack)
                layerConfig.setTransform(normalizedTransform, at: .zero)
                let layerInstruction = AVVideoCompositionLayerInstruction(configuration: layerConfig)

                let instructionConfig = AVVideoCompositionInstruction.Configuration(
                    backgroundColor: nil,
                    enablePostProcessing: true,
                    layerInstructions: [layerInstruction],
                    requiredSourceSampleDataTrackIDs: [],
                    timeRange: timeRange
                )
                let instruction = AVVideoCompositionInstruction(configuration: instructionConfig)

                var videoCompConfig = try await AVVideoComposition.Configuration(for: composition)
                videoCompConfig.renderSize = renderSize
                videoCompConfig.frameDuration = CMTime(value: 1, timescale: 60)
                videoCompConfig.instructions = [instruction]
                videoCompConfig.animationTool = AVVideoCompositionCoreAnimationTool(
                    postProcessingAsVideoLayer: videoLayer,
                    in: parentLayer
                )
                let videoComp = AVVideoComposition(configuration: videoCompConfig)

                let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(
                    UUID().uuidString + "_import_composite.mp4"
                )
                guard let export = AVAssetExportSession(
                    asset: composition,
                    presetName: AVAssetExportPresetHighestQuality
                ) else {
                    DispatchQueue.main.async {
                        finalizeExportStateOnMain()
                        self.setHint(.videoCompositionFailed)
                    }
                    return
                }
                export.videoComposition = videoComp
                do {
                    try await export.export(to: outURL, as: .mp4)
                    self.saveToPhotos(url: outURL) { [weak self] saved, failureMessage in
                        if saved {
                            try? FileManager.default.removeItem(at: outURL)
                            DispatchQueue.main.async {
                                guard let self else {
                                    try? FileManager.default.removeItem(at: rawURL)
                                    return
                                }
                                finalizeExportStateOnMain()
                                self.setHint(.savedToCameraRoll)
                                self.schedulePostShotSaveBannerAutoDismiss()
                            }
                        } else {
                            let preserved = CameraManager.preserveFileIfNonEmpty(
                                at: outURL,
                                recoveryDirectory: self?.recoveryDirectoryURL
                            )
                            DispatchQueue.main.async {
                                guard let self else {
                                    try? FileManager.default.removeItem(at: rawURL)
                                    return
                                }
                                finalizeExportStateOnMain()
                                self.refreshRecoveredVideos()
                                let base = failureMessage ?? "保存に失敗しました"
                                if preserved != nil {
                                    self.setHint(.alertOrError("\(base)（未保存一覧から再保存できます）"))
                                } else {
                                    self.setHint(.alertOrError(base))
                                }
                            }
                        }
                    }
                } catch {
                    try? FileManager.default.removeItem(at: outURL)
                    DispatchQueue.main.async {
                        finalizeExportStateOnMain()
                        self.setHint(.videoCompositionFailed)
                    }
                }
            } catch {
                finishExportCleanup()
                DispatchQueue.main.async {
                    self.setHint(.saveProcessError)
                }
            }
        }
    }

    private func createStyledBubbleLayer(
        text: String,
        gradientColors: [CGColor],
        renderSize: CGSize
    ) -> CALayer {
        let fontSize = min(renderSize.width, renderSize.height) * 0.026
        let systemFont = UIFont.systemFont(ofSize: fontSize, weight: .bold)
        let roundedFont: UIFont = {
            if let descriptor = systemFont.fontDescriptor.withDesign(.rounded) {
                return UIFont(descriptor: descriptor, size: fontSize)
            } else {
                return systemFont
            }
        }()
        let attributes: [NSAttributedString.Key: Any] = [.font: roundedFont]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let bubbleWidth = textSize.width + 24
        let bubbleHeight = textSize.height + 16
        let container = CALayer()
        container.bounds = CGRect(x: 0, y: 0, width: bubbleWidth, height: bubbleHeight)
        let bg = CAGradientLayer()
        bg.frame = container.bounds
        bg.colors = gradientColors
        bg.cornerRadius = 8
        bg.startPoint = CGPoint(x: 0, y: 0)
        bg.endPoint = CGPoint(x: 1, y: 1)
        container.addSublayer(bg)
        let textLayer = CATextLayer()
        textLayer.string = text
        textLayer.font = roundedFont
        textLayer.fontSize = fontSize
        textLayer.foregroundColor = UIColor.white.cgColor
        textLayer.alignmentMode = .center
        textLayer.contentsScale = 2.0
        textLayer.frame = CGRect(
            x: 0,
            y: (bubbleHeight - textSize.height) / 2.0,
            width: bubbleWidth,
            height: textSize.height
        )
        container.addSublayer(textLayer)
        return container
    }

    private func addAnimationToLayer(_ layer: CALayer, beginTime: Double) {
        layer.opacity = 0.0
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 0.0
        anim.toValue = 1.0
        anim.duration = 0.15
        anim.beginTime = AVCoreAnimationBeginTimeAtZero + beginTime
        anim.isRemovedOnCompletion = false
        anim.fillMode = .both
        layer.add(anim, forKey: "show")
    }

    private nonisolated static func defaultSaveVideoToPhotos(
        url: URL,
        completion: @escaping (Bool, String?) -> Void
    ) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion(false, "写真への保存権限がありません")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { saved, _ in
                if saved {
                    completion(true, nil)
                } else {
                    completion(false, "保存に失敗しました")
                }
            }
        }
    }

    private func saveToPhotos(
        url: URL,
        completion: ((Bool, String?) -> Void)? = nil
    ) {
        photoLibrarySaver(url) { [weak self] saved, failureMessage in
            if !saved {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.refreshPermissionStatuses()
                    if self.isPhotoAddPermissionDenied || (failureMessage?.contains("権限") == true) {
                        self.activePermissionPrompt = PermissionPrompt(
                            kind: .photoLibraryAdd,
                            message: "写真ライブラリへの保存が許可されていません。「設定を開く」から写真の追加を許可してください（動画はアプリ内に退避されています）。"
                        )
                    }
                }
            }
            completion?(saved, failureMessage)
        }
    }
}
